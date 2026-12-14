$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding
$root = Join-Path $env:ProgramData 'LanDock'
$marker = Join-Path $root 'managed.txt'
$stateFile = Join-Path $root 'state.json'
$account = 'landock_sftp'
$share = Join-Path $root 'share'
$files = Join-Path $share 'files'
$sshdir = Join-Path $env:ProgramData 'ssh'
$config = Join-Path $sshdir 'sshd_config'
$rule = 'LanDock-SFTP-Private'
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
function Require-Admin { if (!$admin) { throw 'Запустите LanDock от имени администратора.' } }
function Assert-Directory([string]$path) {
    if (!(Test-Path -LiteralPath $path -PathType Container)) { throw "Каталог отсутствует: $path" }
    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Ссылки и точки повторной обработки не поддерживаются: $path" }
}
function Assert-Managed {
    Require-Admin
    Assert-Directory $root
    if (!(Test-Path -LiteralPath $marker -PathType Leaf) -or (Get-Content -LiteralPath $marker -Raw).Trim() -ne 'LanDock-v1') { throw 'Сервер не принадлежит LanDock.' }
}
function Set-LockedAcl([string]$path, [string]$sid = '', [string]$rights = 'ReadAndExecute') {
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    $admins = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $acl.SetOwner($admins)
    foreach ($identity in @('S-1-5-18','S-1-5-32-544')) {
        $s = New-Object Security.Principal.SecurityIdentifier($identity)
        $a = New-Object Security.AccessControl.FileSystemAccessRule($s,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($a)
    }
    if ($sid) {
        $s = New-Object Security.Principal.SecurityIdentifier($sid)
        $a = New-Object Security.AccessControl.FileSystemAccessRule($s,$rights,'ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($a)
    }
    # The administrator at the desktop can also browse the shared files with a filtered UAC token.
    $ownerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $ownerRights = if ($path -eq $files) { 'Modify' } else { 'ReadAndExecute' }
    $inherit = if ($path -eq $files) { 'ContainerInherit,ObjectInherit' } else { 'None' }
    $a = New-Object Security.AccessControl.FileSystemAccessRule($ownerSid,$ownerRights,$inherit,'None','Allow')
    $acl.AddAccessRule($a)
    Set-Acl -LiteralPath $path -AclObject $acl
}
function Get-PrivateIPs {
    $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object {$_.NetworkCategory -eq 'Private'})
    $indexes = @($profiles | ForEach-Object {$_.InterfaceIndex})
    @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
        $_.InterfaceIndex -in $indexes -and $_.AddressState -eq 'Preferred' -and
        $_.IPAddress -match '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'
    } | Select-Object @{n='ip';e={$_.IPAddress}}, @{n='name';e={$_.InterfaceAlias}})
}
function Get-State {
    if (Test-Path -LiteralPath $stateFile -PathType Leaf) { Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json }
}
function Assert-State {
    Assert-Managed
    $s = Get-State
    if (!$s) { throw 'Сначала настройте сервер.' }
    if (!(Test-Path -LiteralPath $config -PathType Leaf) -or (Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash -ne $s.hash) { throw 'Конфигурация OpenSSH изменена вне LanDock. Запуск заблокирован.' }
    $s
}
function Assert-Password([string]$password) {
    if ($password.Length -lt 12 -or $password.Length -gt 127) { throw 'Длина пароля: 12–127 символов.' }
}
function Assert-Settings($p) {
    $port = 0
    if (![int]::TryParse([string]$p.port,[ref]$port) -or $port -lt 1024 -or $port -gt 65535) { throw 'Порт должен быть от 1024 до 65535.' }
    if ([string]$p.ip -notin @(Get-PrivateIPs | ForEach-Object {$_.ip})) { throw 'Выберите IPv4 действующей частной локальной сети.' }
    if ($p.mode -notin @('read','write')) { throw 'Неверный режим доступа.' }
}
# Only accept the registered service executable at supported system/MSI locations.
function Get-ServerBinary {
    $service = Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction Stop
    if (!$service) { throw 'Служба OpenSSH отсутствует.' }
    $actual = [Environment]::ExpandEnvironmentVariables(([string]$service.PathName).Trim().Trim('"'))
    $allowed = @((Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe'))
    foreach ($dir in (@($env:ProgramFiles, $env:ProgramW6432) | Where-Object {$_} | Select-Object -Unique)) {
        $allowed += Join-Path $dir 'OpenSSH\sshd.exe'
        $allowed += Join-Path $dir 'OpenSSH-Win64\sshd.exe'
    }
    if ($actual -notin $allowed -or !(Test-Path -LiteralPath $actual -PathType Leaf)) {
        throw 'Путь службы OpenSSH не поддерживается. Используйте компонент Windows или официальный MSI Win32-OpenSSH.'
    }
    Assert-Directory (Split-Path -Parent $actual)
    if ((Get-Item -LiteralPath $actual -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Ссылка вместо sshd.exe не поддерживается.' }
    $actual
}
function Set-PrivateFirewall($p, [string]$binary) {
    Assert-Managed
    Assert-Settings $p
    # The MSI may recreate the built-in broad port-22 rule.
    Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
    if (Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue) { Remove-NetFirewallRule -Name $rule }
    New-NetFirewallRule -Name $rule -DisplayName 'LanDock SFTP (private LAN)' -Direction Inbound -Action Allow -Protocol TCP -LocalAddress ([string]$p.ip) -LocalPort ([int]$p.port) -RemoteAddress LocalSubnet -Profile Private -Program $binary | Out-Null
}
function Get-ServerEvents([int]$minutes = 1440) {
    $since = (Get-Date).AddMinutes(-$minutes)
    $events = @()
    foreach ($channel in @('OpenSSH/Admin','OpenSSH/Operational')) {
        $events += @(Get-WinEvent -FilterHashtable @{LogName=$channel;StartTime=$since} -MaxEvents 40 -ErrorAction SilentlyContinue)
    }
    $events += @(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Service Control Manager';StartTime=$since} -MaxEvents 150 -ErrorAction SilentlyContinue | Where-Object {$_.Message -match 'OpenSSH|sshd'})
    @($events | Sort-Object TimeCreated -Descending | Select-Object -First 40 @{n='time';e={$_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')}}, @{n='message';e={"[$($_.LogName) / $($_.Id)] $($_.Message)"}})
}
function Get-Status {
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    $s = $null
    $managed = (Test-Path -LiteralPath $marker -PathType Leaf)
    if ($managed) { $s = Get-State }
    $fingerprint = ''
    $binary = ''
    $version = ''
    if ($admin -and $managed -and $svc) {
        try { $binary = Get-ServerBinary; $version = (Get-Item -LiteralPath $binary).VersionInfo.FileVersion } catch { $version = 'Не определена' }
    }
    $pub = Join-Path $sshdir 'ssh_host_ed25519_key.pub'
    if ($binary -and (Test-Path -LiteralPath $pub)) {
        $keygen = Join-Path (Split-Path -Parent $binary) 'ssh-keygen.exe'
        if (Test-Path -LiteralPath $keygen) { $fingerprint = (& $keygen -lf $pub 2>$null | Out-String).Trim() }
    }
    $auto = $false
    if ($svc) { $auto = ((Get-CimInstance Win32_Service -Filter "Name='sshd'").StartMode -eq 'Auto') }
    @{
        admin = $admin; installed = [bool]$svc; managed = [bool]$managed;
        configured = [bool]$s; running = [bool]($svc -and $svc.Status -eq 'Running');
        auto = $auto; settings = $s; addresses = @(Get-PrivateIPs);
        account = $account; folder = $files; fingerprint = $fingerprint; serverBinary = $binary; serverVersion = $version
    }
}
function Write-Config($p) {
    Assert-Managed
    Assert-Settings $p
    if ((Get-Service sshd).Status -ne 'Stopped') { throw 'Остановите сервер перед изменением настроек.' }
    Assert-Directory $share
    Assert-Directory $files
    $u = Get-LocalUser -Name $account
    $sid = $u.SID.Value
    # The chroot itself is never writable by the SFTP account.
    Set-LockedAcl $share $sid 'ReadAndExecute'
    $rights = if ($p.mode -eq 'read') { 'ReadAndExecute' } else { 'Modify' }
    Set-LockedAcl $files $sid $rights
    $jail = $share.Replace('\','/')
    if ($jail.Contains('"')) { throw 'Некорректный путь.' }
    $read = if ($p.mode -eq 'read') { ' -R' } else { '' }
    $lines = @(
        "Port $([int]$p.port)",
        "ListenAddress $($p.ip)",
        'AddressFamily inet',
        'PasswordAuthentication yes',
        'PubkeyAuthentication no',
        'PermitEmptyPasswords no',
        "AllowUsers $account",
        'AllowTcpForwarding no',
        'AllowAgentForwarding no',
        'GatewayPorts no',
        'X11Forwarding no',
        'PermitTTY no',
        'MaxAuthTries 3',
        'LoginGraceTime 30',
        'LogLevel VERBOSE',
        'Subsystem sftp internal-sftp',
        ('ChrootDirectory "' + $jail + '"'),
        "ForceCommand internal-sftp -d /files -P symlink,hardlink$read"
    )
    $candidate = Join-Path $sshdir 'landock-candidate.conf'
    [IO.File]::WriteAllLines($candidate,[string[]]$lines,(New-Object Text.UTF8Encoding($false)))
    $binary = Get-ServerBinary
    $validation = & $binary -t -f $candidate 2>&1
    if ($LASTEXITCODE -ne 0) { throw "OpenSSH отклонил конфигурацию: $($validation | Out-String)" }
    # Only LanDock-managed config and firewall rule may be changed.
    if ((Test-Path -LiteralPath $config) -and !(Test-Path (Join-Path $root 'original-sshd_config'))) {
        Copy-Item -LiteralPath $config -Destination (Join-Path $root 'original-sshd_config')
    }
    Copy-Item -LiteralPath $candidate -Destination $config -Force
    Remove-Item -LiteralPath $candidate -Force
    Set-PrivateFirewall $p $binary
    $data = @{ip=[string]$p.ip;port=[int]$p.port;mode=[string]$p.mode;hash=(Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash}
    [IO.File]::WriteAllText($stateFile,($data | ConvertTo-Json -Compress),(New-Object Text.UTF8Encoding($false)))
}
try {
    $req = $global:LanDockRequest | ConvertFrom-Json
    Remove-Variable -Name LanDockRequest -Scope Global -ErrorAction SilentlyContinue
    $p = $req.payload
    $result = $null
    switch ($req.action) {
        'status' { $result = Get-Status }
        'setup' {
            Require-Admin
            Assert-Settings $p
            Assert-Password ([string]$p.password)
            if (!(Test-Path -LiteralPath $marker)) {
                if (Get-Service sshd -ErrorAction SilentlyContinue) { throw 'OpenSSH уже установлен. LanDock не изменяет существующий сервер.' }
                if (Test-Path -LiteralPath $config) { throw 'Найдена существующая конфигурация OpenSSH. Настройка отменена.' }
                if (Get-LocalUser -Name $account -ErrorAction SilentlyContinue) { throw 'Имя служебной учетной записи уже используется.' }
                if (Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue) { throw 'Имя правила брандмауэра уже используется.' }
                if (Test-Path -LiteralPath $root) { throw 'Каталог LanDock уже существует без метки. Настройка отменена.' }
                New-Item -ItemType Directory -Path $root | Out-Null
                Set-LockedAcl $root
                [IO.File]::WriteAllText($marker,'LanDock-v1')
            }
            Assert-Managed
            if (Get-State) { throw 'Сервер уже настроен. Используйте настройки или смену пароля.' }
            if (!(Get-Service sshd -ErrorAction SilentlyContinue)) {
                Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
            }
            $svc = Get-Service sshd -ErrorAction Stop
            if ($svc.Status -ne 'Stopped') { Stop-Service sshd -Force; (Get-Service sshd).WaitForStatus('Stopped',[TimeSpan]::FromSeconds(20)) }
            Set-Service sshd -StartupType Manual
            # Windows creates a broad default port 22 rule; replace only the rule from this fresh install.
            Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
            if (!(Test-Path -LiteralPath $sshdir)) { New-Item -ItemType Directory -Path $sshdir | Out-Null }
            $keygen = Join-Path (Split-Path -Parent (Get-ServerBinary)) 'ssh-keygen.exe'
            $keyout = & $keygen -A 2>&1
            if ($LASTEXITCODE -ne 0) { throw "Не удалось создать ключи OpenSSH: $($keyout | Out-String)" }
            $secure = ConvertTo-SecureString ([string]$p.password) -AsPlainText -Force
            $userMark = Join-Path $root 'user.txt'
            $u = Get-LocalUser -Name $account -ErrorAction SilentlyContinue
            if (!$u) {
                $u = New-LocalUser -Name $account -Password $secure -Description 'LanDock dedicated SFTP account' -UserMayNotChangePassword
                [IO.File]::WriteAllText($userMark,$u.SID.Value)
            } else {
                if (!(Test-Path -LiteralPath $userMark) -or (Get-Content -LiteralPath $userMark -Raw).Trim() -ne $u.SID.Value) { throw 'Не удалось подтвердить принадлежность учетной записи LanDock.' }
                Set-LocalUser -Name $account -Password $secure
            }
            if (!(Test-Path -LiteralPath $share)) { New-Item -ItemType Directory -Path $share | Out-Null }
            if (!(Test-Path -LiteralPath $files)) { New-Item -ItemType Directory -Path $files | Out-Null }
            Write-Config $p
            $result = Get-Status
        }
        'save' { $null = Assert-State; Write-Config $p; $result = Get-Status }
        'start' {
            $s = Assert-State
            Assert-Settings $s
            $binary = Get-ServerBinary
            $validation = & $binary -t 2>&1
            if ($LASTEXITCODE -ne 0) { throw "Ошибка конфигурации: $($validation | Out-String)" }
            Set-PrivateFirewall $s $binary
            try {
                Start-Service sshd
                (Get-Service sshd).WaitForStatus('Running',[TimeSpan]::FromSeconds(20))
            } catch {
                $details = @(Get-ServerEvents 10 | Select-Object -First 3 | ForEach-Object {$_.message}) -join "`n"
                throw "Не удалось запустить OpenSSH ($binary). $($_.Exception.Message)`n$details"
            }
            $result = Get-Status
        }
        'stop' {
            Assert-Managed
            Stop-Service sshd -Force
            (Get-Service sshd).WaitForStatus('Stopped',[TimeSpan]::FromSeconds(20))
            $result = Get-Status
        }
        'password' {
            $null = Assert-State
            Assert-Password ([string]$p.password)
            $secure = ConvertTo-SecureString ([string]$p.password) -AsPlainText -Force
            Set-LocalUser -Name $account -Password $secure
            $result = Get-Status
        }
        'autostart' {
            $s = Assert-State
            if ($p.enabled -isnot [bool]) { throw 'Неверный параметр.' }
            if ($p.enabled) { Assert-Settings $s; Set-PrivateFirewall $s (Get-ServerBinary); Set-Service sshd -StartupType Automatic } else { Set-Service sshd -StartupType Manual }
            $result = Get-Status
        }
        'logs' {
            $null = Assert-State
            $result = @(Get-ServerEvents)
        }
        'open_folder' {
            $null = Assert-State
            Assert-Directory $files
            Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"' + $files + '"')
            $result = $true
        }
        default { throw 'Неизвестная операция.' }
    }
    @{ok=$true;data=$result} | ConvertTo-Json -Depth 8 -Compress
} catch {
    @{ok=$false;error=$_.Exception.Message} | ConvertTo-Json -Compress
}
