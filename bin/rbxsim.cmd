@echo off
rem rbxsim launcher: works from any working directory.
setlocal
set "RBXSIM_ROOT=%~dp0.."
for %%I in ("%RBXSIM_ROOT%") do set "RBXSIM_ROOT=%%~fI"

set "RBXSIM_LUNE=lune"
where lune >nul 2>nul
if errorlevel 1 (
  if exist "%USERPROFILE%\.local\bin\lune.exe" (
    set "RBXSIM_LUNE=%USERPROFILE%\.local\bin\lune.exe"
  ) else (
    echo rbxsim: lune not found on PATH and not at %USERPROFILE%\.local\bin\lune.exe 1>&2
    exit /b 127
  )
)

"%RBXSIM_LUNE%" run "%RBXSIM_ROOT%\src\cli.luau" -- %*
exit /b %ERRORLEVEL%
