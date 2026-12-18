@echo off
setlocal
set "PATH=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer;%PATH%"
set "BRIDGE_ROOT=%~dp0.."
set "BRIDGE_BUILD=%TEMP%\agent-ephemeral\soundcore-bridge\build-%RANDOM%-%RANDOM%"
if not exist "%BRIDGE_BUILD%" mkdir "%BRIDGE_BUILD%" || exit /b 1
set "TEMP=%BRIDGE_BUILD%"
set "TMP=%BRIDGE_BUILD%"
if defined VCToolsInstallDir goto ready
call "%ProgramFiles(x86)%\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
if errorlevel 1 exit /b %errorlevel%
:ready
if /i "%~1"=="test" goto test
cl.exe /nologo /std:c++20 /utf-8 /W4 /EHsc /O2 /MT /DUNICODE /D_UNICODE /Fo"%BRIDGE_BUILD%\soundcore_mic_bridge.obj" /Fe"%BRIDGE_ROOT%\soundcore-mic-bridge.exe" "%~dp0soundcore_mic_bridge.cpp" /link /SUBSYSTEM:WINDOWS /MACHINE:X64 /INCREMENTAL:NO ws2_32.lib ole32.lib uuid.lib propsys.lib avrt.lib shell32.lib user32.lib
set "BRIDGE_RESULT=%ERRORLEVEL%"
if "%BRIDGE_RESULT%"=="0" echo Built x64 "%BRIDGE_ROOT%\soundcore-mic-bridge.exe"
exit /b %BRIDGE_RESULT%
:test
cl.exe /nologo /std:c++20 /utf-8 /W4 /EHsc /O2 /MT /DUNICODE /D_UNICODE /Fo"%BRIDGE_BUILD%\bridge_tests.obj" /Fe"%BRIDGE_BUILD%\tests.exe" "%~dp0bridge_tests.cpp" /link /SUBSYSTEM:CONSOLE /MACHINE:X64 /INCREMENTAL:NO ws2_32.lib ole32.lib uuid.lib propsys.lib avrt.lib shell32.lib user32.lib psapi.lib
if errorlevel 1 exit /b 1
"%BRIDGE_BUILD%\tests.exe"
exit /b %ERRORLEVEL%

