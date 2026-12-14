$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repo = Split-Path -Parent $PSScriptRoot
$url = 'https://github.com/drakkan/sftpgo/releases/download/v2.8.0/sftpgo_v2.8.0_windows_portable.zip'
$expected = 'd093d592827998e4a09a5f4040d267839c3d9433e5a2586e485e288862388adc'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('landock-engine-' + [Guid]::NewGuid().ToString())
try {
    New-Item -Path $temp -ItemType Directory | Out-Null
    $zip = Join-Path $temp 'sftpgo.zip'
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
    if ((Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant() -ne $expected) {
        throw 'SFTPGo archive SHA-256 mismatch.'
    }
    $extract = Join-Path $temp 'extract'
    Expand-Archive -LiteralPath $zip -DestinationPath $extract
    $dest = Join-Path $repo 'src-tauri\engine'
    New-Item -Path $dest -ItemType Directory -Force | Out-Null
    foreach ($file in @('sftpgo.exe','LICENSE.txt','NOTICE.txt')) {
        Copy-Item -LiteralPath (Join-Path $extract $file) -Destination $dest -Force
    }
    & (Join-Path $dest 'sftpgo.exe') portable --help
    if ($LASTEXITCODE -ne 0) { throw 'SFTPGo portable mode check failed.' }
} finally {
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
