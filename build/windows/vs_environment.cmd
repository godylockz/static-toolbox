@echo off
set VSCMD_SKIP_SENDTELEMETRY=1
call "%~1\VC\Auxiliary\Build\vcvarsall.bat" x64_x86 >nul
if errorlevel 1 exit /b 1
set
