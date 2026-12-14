$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding
$root = Join-Path $env:LOCALAPPDATA 'LanDockEngine'
$stateFile = Join-Path $root 'state.json'
$passwordFile = Join-Path $root 'password.hash'
$configFile = Join-Path $root 'sftpgo.json'
$pidFile = Join-Path $root 'process.json'
$logFile = Join-Path $root 'sftpgo.log'
$oldRoot = Join-Path $env:ProgramData 'LanDock'
$oldFiles = Join-Path $oldRoot 'share\files'
$defaultFiles = Join-Path $env:USERPROFILE 'LanDockFiles'
$account = 'landock_sftp'
$rule = 'LanDock-SFTPGo-Private'
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
function Require-Admin { if (!$admin) { throw 'Для настройки брандмауэра запустите LanDock от имени администратора.' } }
function Assert-Directory([string]$path) {
    if (!(Test-Path -LiteralPath $path -PathType Container)) { throw "Каталог отсутствует: $path" }
    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Ссылки не поддерживаются: $path" }
}
function Init-Root {
    if (!(Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root | Out-Null }
    Assert-Directory $root
    # Only the local desktop account, Administrators and SYSTEM can read the state and host keys.
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl.SetOwner($sid)
    foreach ($identity in (@($sid.Value,'S-1-5-18','S-1-5-32-544') | Select-Object -Unique)) {
        $s = New-Object Security.Principal.SecurityIdentifier($identity)
        $a = New-Object Security.AccessControl.FileSystemAccessRule($s,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($a)
    }
    Set-Acl -LiteralPath $root -AclObject $acl
}
function Write-Json([string]$path,$data) {
    [IO.File]::WriteAllText($path,($data | ConvertTo-Json -Depth 8 -Compress),(New-Object Text.UTF8Encoding($false)))
}
function Get-State {
    if (Test-Path -LiteralPath $stateFile -PathType Leaf) { Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json }
}
function Get-PrivateIPs {
    $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object {$_.NetworkCategory -eq 'Private'})
    $indexes = @($profiles | ForEach-Object {$_.InterfaceIndex})
    @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
        $_.InterfaceIndex -in $indexes -and $_.AddressState -eq 'Preferred' -and
        $_.IPAddress -match '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'
    } | Select-Object @{n='ip';e={$_.IPAddress}}, @{n='name';e={$_.InterfaceAlias}})
}
function Assert-Settings($p) {
    $port = 0
    if (![int]::TryParse([string]$p.port,[ref]$port) -or $port -lt 1024 -or $port -gt 65535) { throw 'Порт должен быть от 1024 до 65535.' }
    if ([string]$p.ip -notin @(Get-PrivateIPs | ForEach-Object {$_.ip})) { throw 'Выберите IPv4 действующей частной локальной сети.' }
    if ($p.mode -notin @('read','write')) { throw 'Неверный режим доступа.' }
}
function Get-EngineProcess {
    if (!(Test-Path -LiteralPath $pidFile -PathType Leaf)) { return }
    try {
        $info = Get-Content -LiteralPath $pidFile -Raw | ConvertFrom-Json
        $proc = Get-Process -Id ([int]$info.pid) -ErrorAction Stop
        if ($proc.Path -eq $engine -and $proc.StartTime.ToUniversalTime().Ticks.ToString() -eq $info.ticks) { return $proc }
    } catch {}
}
function Get-Folder($s) {
    if ($s -and [string]$s.folder -in @($oldFiles,$defaultFiles)) { return [string]$s.folder }
    if (Test-Path -LiteralPath $oldFiles -PathType Container) { return $oldFiles }
    $defaultFiles
}
function Get-Fingerprint {
    if (Test-Path -LiteralPath $logFile) {
        $entry = Get-Content -LiteralPath $logFile -Tail 1000 -ErrorAction SilentlyContinue | Where-Object {$_ -match 'Host key .*fingerprint.*SHA256:'} | Select-Object -Last 1
        if ($entry -match 'SHA256:[A-Za-z0-9+/=]+') { return $Matches[0] }
    }
    ''
}
function Get-Status {
    $s = Get-State
    $proc = Get-EngineProcess
    $configured = [bool]($s -and (Test-Path -LiteralPath $passwordFile -PathType Leaf))
    $settings = $s
    if (!$settings) {
        # Default to the previous LAN address when present, but use a separate port from stuck sshd.
        $oldState = Join-Path $oldRoot 'state.json'
        $old = $null
        if (Test-Path -LiteralPath $oldState) { try { $old = Get-Content -LiteralPath $oldState -Raw | ConvertFrom-Json } catch {} }
        $settings = @{ip=[string]$old.ip;port=2223;mode=if ($old.mode -eq 'read') {'read'} else {'write'}}
    }
    @{
        admin=$admin; installed=(Test-Path -LiteralPath $engine -PathType Leaf); managed=$true;
        configured=$configured; running=[bool]$proc; auto=$false; settings=$settings;
        addresses=@(Get-PrivateIPs); account=$account; folder=(Get-Folder $s);
        fingerprint=(Get-Fingerprint); serverVersion='SFTPGo 2.8.0'
    }
}
function Assert-State {
    $s = Get-State
    if (!$s -or !(Test-Path -LiteralPath $passwordFile -PathType Leaf)) { throw 'Сначала настройте сервер и новый пароль.' }
    Assert-Settings $s
    $s
}
function Set-Firewall($p) {
    Require-Admin
    if (Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue) { Remove-NetFirewallRule -Name $rule }
    New-NetFirewallRule -Name $rule -DisplayName 'LanDock SFTPGo (private LAN)' -Direction Inbound -Action Allow -Protocol TCP -LocalAddress ([string]$p.ip) -LocalPort ([int]$p.port) -RemoteAddress LocalSubnet -Profile Private -Program $engine | Out-Null
}
function Disable-OldLanDock {
    # Do not interfere with unrelated sshd services. Only the previous LanDock-managed instance.
    $marker = Join-Path $oldRoot 'managed.txt'
    $oldConf = Join-Path $env:ProgramData 'ssh\sshd_config'
    $oldState = Join-Path $oldRoot 'state.json'
    if ((Test-Path -LiteralPath $marker) -and (Get-Content -LiteralPath $marker -Raw).Trim() -eq 'LanDock-v1' -and (Test-Path -LiteralPath $oldState) -and (Test-Path -LiteralPath $oldConf)) {
        $old = Get-Content -LiteralPath $oldState -Raw | ConvertFrom-Json
        if ((Get-FileHash -LiteralPath $oldConf).Hash -eq $old.hash) {
            Get-NetFirewallRule -Name 'LanDock-SFTP-Private' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
            Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
            $svc = Get-Service sshd -ErrorAction SilentlyContinue
            if ($svc) { Set-Service sshd -StartupType Disabled }
            # A START_PENDING service cannot be reliably stopped. No force-kill; use another port.
        }
    }
}
function Set-PasswordHash([string]$hash) {
    if ($hash -notmatch '^\$2a\$\d{2}\$[./A-Za-z0-9]{53}$') { throw 'Некорректный хеш пароля.' }
    [IO.File]::WriteAllText($passwordFile,$hash,(New-Object Text.UTF8Encoding($false)))
}
function Start-Engine($s) {
    if (Get-EngineProcess) { return }
    if (!(Test-Path -LiteralPath $engine -PathType Leaf)) { throw 'Не найден встроенный SFTPGo. Переустановите LanDock.' }
    $folder = Get-Folder $s
    Assert-Directory $folder
    # Explicit address, one SFTP listener, no web/FTP/WebDAV or SSH commands.
    $cfg = @{sftpd=@{bindings=@(@{address=[string]$s.ip;port=[int]$s.port});host_keys=@((Join-Path $root 'id_ed25519'));password_authentication=$true;enabled_ssh_commands=@()};common=@{defender=@{enabled=$true;driver='memory'}}}
    Write-Json $configFile $cfg
    $permissions = if ($s.mode -eq 'read') {'list,download'} else {'list,download,upload,overwrite,delete,rename,create_dirs'}
    Get-ChildItem Env: | Where-Object {$_.Name -like 'SFTPGO_*'} | ForEach-Object { Remove-Item -LiteralPath ("Env:" + $_.Name) }
    $cli = @('portable','--config-dir',('"' + $root + '"'),'--config-file',('"' + $configFile + '"'),'--directory',('"' + $folder + '"'),'--username',$account,'--password-file',('"' + $passwordFile + '"'),'--sftpd-port',([string]$s.port),'--ftpd-port','-1','--webdav-port','-1','--httpd-port','-1','--ssh-commands=','--permissions',$permissions,'--log-file-path',('"' + $logFile + '"'))
    $stdout = Join-Path $root 'console.log'
    $stderr = Join-Path $root 'error.log'
    $proc = Start-Process -FilePath $engine -ArgumentList $cli -WorkingDirectory $root -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    Write-Json $pidFile @{pid=$proc.Id;ticks=$proc.StartTime.ToUniversalTime().Ticks.ToString()}
    for ($i=0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 250
        $proc.Refresh()
        if ($proc.HasExited) {
            $tail = @(Get-Content -LiteralPath $stderr -Tail 10 -ErrorAction SilentlyContinue) -join "`n"
            throw "SFTPGo завершился с кодом $($proc.ExitCode). $tail"
        }
        $listen = @(Get-NetTCPConnection -LocalAddress ([string]$s.ip) -LocalPort ([int]$s.port) -State Listen -ErrorAction SilentlyContinue | Where-Object {$_.OwningProcess -eq $proc.Id})
        if ($listen.Count -gt 0) { return }
        # netstat is available to ordinary desktop users even when the NetTCP CIM provider is restricted.
        $endpoint = [regex]::Escape("$($s.ip):$($s.port)")
        $netstat = & (Join-Path $env:WINDIR 'System32\netstat.exe') -ano -p tcp
        if ($netstat -match "^\s*TCP\s+$endpoint\s+0\.0\.0\.0:0\s+\S+\s+$($proc.Id)\s*$") { return }
    }
    Stop-Process -Id $proc.Id -ErrorAction SilentlyContinue
    throw 'SFTPGo не открыл порт. Проверьте журнал и выберите свободный порт.'
}
function Stop-Engine {
    $proc = Get-EngineProcess
    if ($proc) { Stop-Process -Id $proc.Id -ErrorAction Stop; $proc.WaitForExit(5000) | Out-Null }
    if (Test-Path -LiteralPath $pidFile) { Remove-Item -LiteralPath $pidFile }
}
function Get-Events {
    $items = @()
    foreach ($name in @('sftpgo.log','error.log','console.log')) {
        $path = Join-Path $root $name
        if (Test-Path -LiteralPath $path) {
            $items += @(Get-Content -LiteralPath $path -Tail 30 -ErrorAction SilentlyContinue | ForEach-Object {
                @{time=$name;message=($_ -replace '(password:\s*")[^"]*','$1[redacted]')}
            })
        }
    }
    $items
}
try {
    $req = $global:LanDockRequest | ConvertFrom-Json
    Remove-Variable -Name LanDockRequest -Scope Global -ErrorAction SilentlyContinue
    $p = $req.payload
    $engine = [string]$req.engine
    $result = $null
    switch ($req.action) {
        'status' { $result = Get-Status }
        'setup' {
            Require-Admin
            Assert-Settings $p
            if (Get-State) { throw 'Сервер уже настроен.' }
            if (!(Test-Path -LiteralPath $engine -PathType Leaf)) { throw 'SFTPGo не найден.' }
            Init-Root
            $folder = Get-Folder $null
            if (!(Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
            Assert-Directory $folder
            Set-PasswordHash ([string]$p.password_hash)
            Set-Firewall $p
            Disable-OldLanDock
            Write-Json $stateFile @{ip=[string]$p.ip;port=[int]$p.port;mode=[string]$p.mode;folder=$folder}
            $result = Get-Status
        }
        'save' {
            Require-Admin
            $s = Get-State
            if (!$s) { throw 'Сначала настройте сервер.' }
            if (Get-EngineProcess) { throw 'Остановите сервер перед изменением настроек.' }
            Assert-Settings $p
            Set-Firewall $p
            $s.ip = [string]$p.ip; $s.port = [int]$p.port; $s.mode = [string]$p.mode
            Write-Json $stateFile $s
            $result = Get-Status
        }
        'start' {
            $s = Assert-State
            if ($admin) { throw 'Для безопасного запуска закройте LanDock и откройте обычным способом, без прав администратора. Настройки сохранены.' }
            Start-Engine $s
            $result = Get-Status
        }
        'stop' { Stop-Engine; $result = Get-Status }
        'password' {
            $null = Assert-State
            if (Get-EngineProcess) { throw 'Остановите сервер перед сменой пароля.' }
            Set-PasswordHash ([string]$p.password_hash)
            $result = Get-Status
        }
        'autostart' { throw 'В этой версии автоматический запуск отключен. Запускайте сервер вручную.' }
        'logs' { $result = @(Get-Events) }
        'open_folder' {
            $s = Assert-State
            $folder = Get-Folder $s
            Assert-Directory $folder
            Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"' + $folder + '"')
            $result = $true
        }
        default { throw 'Неизвестная операция.' }
    }
    @{ok=$true;data=$result} | ConvertTo-Json -Depth 8 -Compress
} catch {
    @{ok=$false;error=$_.Exception.Message} | ConvertTo-Json -Compress
}
