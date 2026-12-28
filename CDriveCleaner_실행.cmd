@echo off
chcp 65001 >nul
if not exist "%~dp0CDriveCleaner.ps1" goto missing
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0CDriveCleaner.ps1"
exit /b 0

:missing
echo.
echo  CDriveCleaner.ps1 파일이 옆에 없어.
echo  ZIP 압축을 먼저 풀고, 풀린 폴더 안에서 다시 실행해줘.
echo.
pause
exit /b 1
