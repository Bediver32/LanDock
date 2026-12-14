@echo off
setlocal
cd /d "%~dp0"
where npm >nul 2>&1 || (echo Install Node.js LTS first. & exit /b 1)
where cargo >nul 2>&1 || (echo Install Rust with MSVC toolchain first. & exit /b 1)
powershell.exe -NoProfile -File "%~dp0scripts\prepare-engine.ps1"
if errorlevel 1 exit /b 1
call npm install --no-audit --no-fund
if errorlevel 1 exit /b 1
call npm run tauri build -- --bundles nsis
if errorlevel 1 exit /b 1
echo Installer: src-tauri\target\release\bundle\nsis
pause
