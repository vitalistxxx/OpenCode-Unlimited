@echo off
setlocal
set "SCRIPT=%~dp0opencode-unlimited.ps1"
set "CANON="
if /i "%~1"=="--version" set "CANON=version"
if /i "%~1"=="-v" set "CANON=version"
if /i "%~1"=="--help" set "CANON=help"
if /i "%~1"=="-h" set "CANON=help"

where pwsh >nul 2>nul
if %ERRORLEVEL%==0 goto :use_pwsh

if defined CANON goto :ps_canon
powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*
exit /b %ERRORLEVEL%
:ps_canon
powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %CANON%
exit /b %ERRORLEVEL%

:use_pwsh
if defined CANON goto :pwsh_canon
pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*
exit /b %ERRORLEVEL%
:pwsh_canon
pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %CANON%
exit /b %ERRORLEVEL%
