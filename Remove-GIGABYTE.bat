@echo off
rem One-click removal of all GIGABYTE software. Double-click to run (asks for admin via UAC).
if not exist "%~dp0Remove-GigabyteApps.ps1" (
    echo Remove-GigabyteApps.ps1 not found. Extract the whole ZIP first, then run this file again.
    pause
    exit /b 1
)
rem The relaunched copy never checks again, so it cannot loop. "net session" is not used for the
rem check because it also fails for administrators when the Server service is not running.
if "%~1"=="elevated" goto run
fltmc >nul 2>&1
if %errorlevel% equ 0 goto run
set "SELF=%~f0"
powershell -NoProfile -Command "$q=[char]34; Start-Process cmd.exe -Verb RunAs -ArgumentList ('/c '+$q+$q+$env:SELF+$q+' elevated'+$q)"
exit /b
:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Remove-GigabyteApps.ps1"
echo.
pause
