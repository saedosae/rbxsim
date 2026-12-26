@echo off
setlocal
set "RBXSIM_ROOT=%~dp0.."
for %%I in ("%RBXSIM_ROOT%") do set "RBXSIM_ROOT=%%~fI"
python "%RBXSIM_ROOT%\dashboard\server.py" %*
exit /b %ERRORLEVEL%
