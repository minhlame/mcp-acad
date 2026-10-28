@echo off
rem Double-click to install AutoCAD MCP for this Windows account - no EXE, no admin rights needed.
rem Arguments are passed through, e.g.  Install.cmd -SkipClaude   or   Install.cmd -Uninstall
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-AutoCAD-MCP.ps1" %*
set rc=%errorlevel%
pause
exit /b %rc%
