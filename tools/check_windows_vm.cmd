@echo off
rem Run from a fixture directory containing the console binaries and mac WAVs.
setlocal
cd /d "%~dp0"
set "result=out-%RANDOM%-%RANDOM%"
mkdir "%result%" || exit /b 1
ver > "%result%\guest.log"
echo %PROCESSOR_ARCHITECTURE% >> "%result%\guest.log"
reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion" /v ProductName >> "%result%\guest.log"
call :check kernel-probe.exe --kernel=kernels/05-drums/kick.fy --word=k-kick-render --case=drum-kick-render --iters=96000 --out=%result%/kick || exit /b 1
call :check bench.exe ms20 --case=held --no-sheets --out=%result% || exit /b 1
call :check bench.exe rhodes organ juno2 --case=chord --no-sheets --out=%result% || exit /b 1
call :check bench.exe verb2 delay2 comp2 --case=burst --no-sheets --out=%result% || exit /b 1
for %%S in (organ_demo rhodes_demo) do (
    call :check slab.exe songs/%%S.slab --render %result%/%%S.wav --threads 1 --bits 32f || exit /b 1
    call :check slab.exe songs/%%S.slab --render %result%/%%S-parallel.wav --threads 4 --bits 32f || exit /b 1
    fc /b "%result%\%%S.wav" "%result%\%%S-parallel.wav" >nul || exit /b 1
)
for %%F in (kick.wav ms20\held.wav rhodes\chord.wav organ\chord.wav juno2\chord.wav verb2\burst.wav delay2\burst.wav comp2\burst.wav organ_demo.wav rhodes_demo.wav) do (
    fc /b "%result%\%%F" "mac\%%F" >nul || (
        echo Failed comparison for %%F
        exit /b 1
    )
    echo Identical %%F
)
call :check fy-tests.exe || exit /b 1
echo Checks passed. See %result%\guest.log
exit /b 0

:check
echo %time% %*
%* >> "%result%\guest.log" 2>&1
exit /b %errorlevel%
