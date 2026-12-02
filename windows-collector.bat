@echo off
rem ===========================================================================
rem  Windows collector: pre-flight blocker check + in-place refresh.
rem
rem  Built to be run by the client on many servers with nobody watching:
rem    - every step is checked; a failure is logged and the script carries on or
rem      stops cleanly, it never crashes half way
rem    - a service this script stopped is ALWAYS started again (safety net)
rem    - a bad new build is rolled back automatically
rem    - one result file + one log per host, optionally copied to a share
rem    - SILENT by default: nothing printed, no prompts, nothing in the event log
rem
rem  Run as administrator / SYSTEM (RMM, GPO startup script, scheduled task, psexec).
rem
rem    update-windows-collector.bat                       check, then update
rem    update-windows-collector.bat /checkonly            check only, change nothing
rem    update-windows-collector.bat /verbose              also print progress
rem    update-windows-collector.bat /out \\server\share   copy log + result there
rem    update-windows-collector.bat /token XXXX           also set the portal enrolment token
rem    update-windows-collector.bat /version 0.7.19       target another release (no "v")
rem
rem  Files (per host):  %SystemRoot%\Temp\wc-maint-<HOST>.log      full detail
rem                     %SystemRoot%\Temp\wc-maint-<HOST>.result   one line per collector
rem
rem  Exit code: 0 done or nothing to do   1 blocker found, nothing changed
rem             2 update failed, previous version restored   3 no collector found
rem             4 collector runs as a plain process (not a service), not updated
rem
rem  Safe to run again at any time. Config and state files are never touched.
rem ===========================================================================
setlocal EnableExtensions EnableDelayedExpansion
 
set "TARGET=0.7.19"
set "REPO=mayankfct/log-collector-releases"
set "CHECKONLY=0"
set "VERBOSE=0"
set "TOKEN="
set "OUTDIR="
set "RC=0"
set "STOPPED="
set "HOST=%COMPUTERNAME%"
set "LOG=%SystemRoot%\Temp\wc-maint-%HOST%.log"
set "RESULT=%SystemRoot%\Temp\wc-maint-%HOST%.result"
set "WORK=%SystemRoot%\Temp\wc-maint"
 
:argloop
if "%~1"=="" goto :argsdone
if /i "%~1"=="/checkonly" set "CHECKONLY=1"
if /i "%~1"=="/verbose" set "VERBOSE=1"
if /i "%~1"=="/token" (set "TOKEN=%~2" & shift)
if /i "%~1"=="/version" (set "TARGET=%~2" & shift)
if /i "%~1"=="/out" (set "OUTDIR=%~2" & shift)
shift
goto :argloop
:argsdone
 
>"%RESULT%" echo host,service,folder,before,after,status
>>"%LOG%" echo ===== %DATE% %TIME% host %HOST% target v%TARGET% =====
 
call :main
call :wrapup
endlocal & exit /b %RC%
 
rem ============================================================ main sequence
:main
net session >nul 2>&1
if errorlevel 1 (
    call :say "[BLOCKER] Not running as administrator / SYSTEM."
    set "RC=1"
    exit /b 0
)
call :say "[ OK ] administrator"
 
rem ---- working folder, with a fallback
if not exist "%WORK%" mkdir "%WORK%" >nul 2>&1
if not exist "%WORK%" (
    set "WORK=%TEMP%\wc-maint"
    mkdir "!WORK!" >nul 2>&1
)
if not exist "!WORK!" (
    call :say "[BLOCKER] cannot create a working folder in %SystemRoot%\Temp or %TEMP%"
    set "RC=1"
    exit /b 0
)
 
rem ---- is PowerShell usable? (blocked by policy or missing on some hosts)
set "NOPS=0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "exit 0" >nul 2>&1
if errorlevel 1 (
    set "NOPS=1"
    call :say "[WARN] PowerShell is blocked or missing, using the built-in fallbacks"
)
 
call :envinfo
 
rem ---- which build: -win7 below Windows 10 / Server 2016
set "MAJ="
if "!NOPS!"=="0" for /f "usebackq" %%M in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "try{[Environment]::OSVersion.Version.Major}catch{}" 2^>nul`) do set "MAJ=%%M"
if not defined MAJ (
    set "MAJ=10"
    ver | findstr /C:"Version 5." /C:"Version 6." >nul 2>&1 && set "MAJ=6"
    call :say "[NOTE] OS major version taken from ver: !MAJ!"
)
set "SUFFIX="
if !MAJ! LSS 10 set "SUFFIX=-win7"
call :say "[ OK ] OS major version !MAJ!, build suffix '!SUFFIX!'"
 
rem ---- network (host-wide). Any HTTP answer counts as reachable.
set "NETBLOCK=0"
if "!NOPS!"=="1" (
    call :say "[NOTE] network pre-check skipped without PowerShell, the download step will show if GitHub is reachable"
) else (
    call :probe "https://api.github.com/" "GitHub API" 1
    call :probe "https://github.com/%REPO%" "GitHub" 1
    call :probe "https://release-assets.githubusercontent.com/" "GitHub release CDN" 1
    call :probe "https://hopper.eagleyesoc.ai/" "portal" 0
)
if "!NETBLOCK!"=="1" (
    if !MAJ! LSS 10 call :say "[HINT] Windows 7 / 2008 R2 / 2012 need TLS 1.2 enabled (KB3140245 plus the SCHANNEL registry values) to reach GitHub."
    set "RC=1"
    exit /b 0
)
 
rem ---- find every collector service by its program, whatever it is called or wherever installed
set "FOUND=0"
if exist "!WORK!\svcs.txt" del /f /q "!WORK!\svcs.txt" >nul 2>&1
if "!NOPS!"=="0" powershell -NoProfile -ExecutionPolicy Bypass -Command "try{ Get-WmiObject Win32_Service | Where-Object { $_.PathName -match '[\\/](windows|log)-collector(-win7)?\.exe' } | ForEach-Object { if($_.PathName -match '^\s*\x22?([^\x22]+?\.exe)'){ $_.Name + '|' + $matches[1] } } }catch{ Write-Host $_.Exception.Message; exit 1 }" > "!WORK!\svcs.txt" 2>>"%LOG%"
if "!NOPS!"=="0" if errorlevel 1 call :say "[WARN] WMI service listing failed, using the fallback lookup"
set "HAVESVC=0"
for %%Z in ("!WORK!\svcs.txt") do if %%~zZ GTR 0 set "HAVESVC=1"
if "!HAVESVC!"=="0" call :legacy_discover
for /f "usebackq tokens=1,2 delims=|" %%A in ("!WORK!\svcs.txt") do (
    set "FOUND=1"
    call :process "%%A" "%%B"
)
 
rem ---- is a collector also (or only) running as a plain process, not as a service?
set "PROCS=0"
type nul > "!WORK!\procs.txt"
if "!NOPS!"=="1" (
    tasklist /fo csv /nh 2>nul | findstr /i "windows-collector log-collector" >>"%LOG%"
    goto :main_tasks
)
powershell -NoProfile -ExecutionPolicy Bypass -Command "try{ $svc=@(Get-WmiObject Win32_Service | ForEach-Object { $_.ProcessId }); Get-WmiObject Win32_Process | Where-Object { $_.Name -match '^(windows|log)-collector(-win7)?\.exe$' -and ($svc -notcontains $_.ProcessId) } | ForEach-Object { 'pid ' + $_.ProcessId + ' | ' + $_.ExecutablePath + ' | user ' + $_.GetOwner().User + ' | cmd ' + $_.CommandLine } }catch{ Write-Host $_.Exception.Message }" > "!WORK!\procs.txt" 2>>"%LOG%"
for %%Z in ("!WORK!\procs.txt") do if %%~zZ GTR 0 set "PROCS=1"
if "!PROCS!"=="1" (
    call :say "[NOTE] a collector runs as a plain process, NOT a service (not updated by this script):"
    type "!WORK!\procs.txt" >>"%LOG%"
    if "%VERBOSE%"=="1" type "!WORK!\procs.txt"
)
:main_tasks
schtasks /query /fo csv /v 2>nul | findstr /i "windows-collector log-collector" >"!WORK!\tasks.txt"
for %%Z in ("!WORK!\tasks.txt") do if %%~zZ GTR 0 (
    call :say "[NOTE] scheduled task(s) that start a collector:"
    type "!WORK!\tasks.txt" >>"%LOG%"
    if "%VERBOSE%"=="1" type "!WORK!\tasks.txt"
)
 
if "!FOUND!"=="0" (
    if "!PROCS!"=="1" (
        call :say "[BLOCKER] no collector service; only a plain process is running. Update it by hand."
        set "RC=4"
    ) else (
        call :say "[BLOCKER] no collector service and no collector process found on this host."
        set "RC=3"
    )
) else (
    if "!PROCS!"=="1" if "!RC!"=="0" set "RC=4"
)
exit /b 0
 
rem ================================================= safety net and wrap up
:wrapup
rem  A service this script stopped must never be left stopped.
if defined STOPPED (
    call :say "[SAFETY] service !STOPPED! was left stopped, starting it"
    net start !STOPPED! >>"%LOG%" 2>&1
    sc query !STOPPED! | findstr /C:"RUNNING" >nul 2>&1
    if errorlevel 1 (call :say "[SAFETY] !STOPPED! is NOT running, start it by hand") else (call :say "[SAFETY] !STOPPED! is running")
)
if exist "!WORK!" rd /s /q "!WORK!" >nul 2>&1
call :say "FINAL host=%HOST% exit=!RC!"
>>"%RESULT%" echo %HOST%,FINAL,,,,exit !RC!
if defined OUTDIR (
    if not exist "!OUTDIR!" mkdir "!OUTDIR!" >nul 2>&1
    copy /y "%LOG%" "!OUTDIR!\" >nul 2>&1
    if errorlevel 1 (>>"%LOG%" echo [WARN] could not copy the log to !OUTDIR!)
    copy /y "%RESULT%" "!OUTDIR!\" >nul 2>&1
)
exit /b 0
 
rem ===================================================== per-service refresh
rem  :process <service name> <full path of its exe>
:process
set "SVC=%~1"
set "EXE=%~2"
set "CURVER=-"
set "NEWVER=-"
set "PSTATUS=unknown"
for %%F in ("%~2") do set "EXENAME=%%~nF"
set "EXENAME=!EXENAME:-win7=!"
set "ASSET=!EXENAME!%SUFFIX%.exe"
call :say "---- service %SVC%  folder %~dp2  exe %~nx2  asset !ASSET!"
 
if not exist "!EXE!" (
    call :say "[BLOCKER] exe not found: !EXE!"
    set "PSTATUS=blocked: exe missing"
    set "RC=1"
    goto :p_end
)
call :getver "!EXE!" CURVER
call :say "[ OK ] installed version: !CURVER!"
set "ALREADY=0"
echo !CURVER!| findstr /C:"%TARGET%" >nul 2>&1
if not errorlevel 1 set "ALREADY=1"
 
set "FREE=999999999999"
if "!NOPS!"=="0" for /f "usebackq" %%F in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "try{(New-Object IO.DriveInfo '!EXE:~0,1!').AvailableFreeSpace}catch{999999999999}"`) do set "FREE=%%F"
if "!FREE:~8,1!"=="" (
    call :say "[BLOCKER] under 100 MB free on !EXE:~0,1!:"
    set "PSTATUS=blocked: disk space"
    set "RC=1"
    goto :p_end
)
 
sc query %SVC% | findstr /C:"RUNNING" >nul 2>&1
if errorlevel 1 (call :say "[NOTE] service is not running right now") else (call :say "[ OK ] service is running")
 
if "%CHECKONLY%"=="1" (
    set "PSTATUS=checked, no changes"
    goto :p_end
)
if "!ALREADY!"=="1" if not defined TOKEN (
    set "PSTATUS=already on v%TARGET%"
    goto :p_end
)
if "!ALREADY!"=="1" goto :p_token
 
set "BASEURL=https://github.com/%REPO%/releases/download/v%TARGET%"
set "NEW=!WORK!\%ASSET%"
set "SUMS=!WORK!\sums.txt"
if exist "!NEW!" del /f /q "!NEW!" >nul 2>&1
if exist "!SUMS!" del /f /q "!SUMS!" >nul 2>&1
 
call :download "%BASEURL%/%ASSET%" "!NEW!"
if errorlevel 1 (
    call :say "[FAILED] download of %ASSET%, nothing changed"
    set "PSTATUS=failed: download"
    set "RC=2"
    goto :p_end
)
set "SZ=0"
for %%Z in ("!NEW!") do set "SZ=%%~zZ"
if !SZ! LSS 1000000 (
    call :say "[FAILED] downloaded file is !SZ! bytes, not a build, nothing changed"
    set "PSTATUS=failed: bad download"
    set "RC=2"
    goto :p_end
)
 
call :download "%BASEURL%/SHA256SUMS" "!SUMS!"
if errorlevel 1 (
    call :say "[WARN] SHA256SUMS not downloadable, checksum skipped"
    goto :p_verified
)
set "WANT="
for /f "tokens=1" %%H in ('findstr /E /C:"%ASSET%" "!SUMS!"') do set "WANT=%%H"
set "GOT="
set "N=0"
for /f "skip=1 tokens=*" %%H in ('certutil -hashfile "!NEW!" SHA256 2^>nul') do (
    if "!N!"=="0" set "GOT=%%H"
    set /a N+=1
)
set "GOT=!GOT: =!"
if not defined WANT (
    call :say "[WARN] %ASSET% not listed in SHA256SUMS, checksum skipped"
    goto :p_verified
)
if /i not "!GOT!"=="!WANT!" (
    call :say "[FAILED] checksum mismatch, nothing changed"
    set "PSTATUS=failed: checksum"
    set "RC=2"
    goto :p_end
)
call :say "[ OK ] checksum"
:p_verified
 
net stop %SVC% >>"%LOG%" 2>&1
set "STOPPED=%SVC%"
set "T=0"
:p_waitstop
sc query %SVC% | findstr /C:"STOPPED" >nul 2>&1
if not errorlevel 1 goto :p_stopped
set /a T+=1
if !T! GEQ 30 (
    call :say "[FAILED] service did not stop within 30 seconds, nothing changed"
    net start %SVC% >nul 2>&1
    set "STOPPED="
    set "PSTATUS=failed: could not stop"
    set "RC=2"
    goto :p_end
)
ping -n 2 127.0.0.1 >nul
goto :p_waitstop
:p_stopped
 
set "BAK=!EXE!.bak"
copy /y "!EXE!" "!BAK!" >nul 2>&1
if errorlevel 1 (
    call :say "[FAILED] could not make a backup copy, restarting the old version"
    net start %SVC% >nul 2>&1
    set "STOPPED="
    set "PSTATUS=failed: backup"
    set "RC=2"
    goto :p_end
)
copy /y "!NEW!" "!EXE!" >nul 2>&1
if errorlevel 1 (
    call :say "[FAILED] could not replace the exe (locked or blocked by antivirus), restarting the old version"
    copy /y "!BAK!" "!EXE!" >nul 2>&1
    net start %SVC% >nul 2>&1
    set "STOPPED="
    set "PSTATUS=failed: replace"
    set "RC=2"
    goto :p_end
)
call :say "[ OK ] exe replaced, backup kept at !BAK!"
 
:p_token
if defined TOKEN (
    "!EXE!" set-control-plane --enrollment-token "!TOKEN!" >>"%LOG%" 2>&1
    if errorlevel 1 (call :say "[WARN] setting the enrolment token failed") else (call :say "[ OK ] enrolment token saved")
)
 
net start %SVC% >>"%LOG%" 2>&1
set "T=0"
:p_waitstart
sc query %SVC% | findstr /C:"RUNNING" >nul 2>&1
if not errorlevel 1 goto :p_started
set /a T+=1
if !T! GEQ 20 goto :p_startfailed
ping -n 2 127.0.0.1 >nul
goto :p_waitstart
 
:p_startfailed
call :say "[FAILED] service did not start with the new build, rolling back"
if exist "!BAK!" (
    net stop %SVC% >nul 2>&1
    copy /y "!BAK!" "!EXE!" >nul 2>&1
    net start %SVC% >>"%LOG%" 2>&1
    sc query %SVC% | findstr /C:"RUNNING" >nul 2>&1
    if errorlevel 1 (call :say "[FAILED] old version also not running, start it by hand") else (call :say "[ OK ] previous version restored and running")
) else (
    call :say "[FAILED] no backup to restore, check the service by hand"
)
set "STOPPED="
set "PSTATUS=failed: rolled back"
set "RC=2"
goto :p_end
 
:p_started
set "STOPPED="
call :getver "!EXE!" NEWVER
call :say "[ OK ] service running, version: !NEWVER!"
if "!ALREADY!"=="1" (
    set "PSTATUS=already on v%TARGET%, token set"
) else (
    echo !NEWVER!| findstr /C:"%TARGET%" >nul 2>&1
    if errorlevel 1 (set "PSTATUS=running, version not %TARGET%") else (set "PSTATUS=updated")
)
 
:p_end
>>"%RESULT%" echo %HOST%,%SVC%,%~dp2,!CURVER!,!NEWVER!,!PSTATUS!
call :say "[RESULT] %SVC%: !PSTATUS!"
exit /b 0
 
rem ============================================================== subroutines
:say
>>"%LOG%" echo %~1
if "%VERBOSE%"=="1" echo %~1
exit /b 0
 
:envinfo
>>"%LOG%" echo --- environment
>>"%LOG%" echo user=%USERNAME% domain=%USERDOMAIN% arch=%PROCESSOR_ARCHITECTURE%/%PROCESSOR_ARCHITEW6432%
>>"%LOG%" ver
if "!NOPS!"=="0" powershell -NoProfile -ExecutionPolicy Bypass -Command "try{ 'powershell ' + $PSVersionTable.PSVersion; 'clr ' + [Environment]::Version; 'os ' + (Get-WmiObject Win32_OperatingSystem).Caption }catch{ 'env query failed: ' + $_.Exception.Message }" >>"%LOG%" 2>&1
netsh winhttp show proxy >>"%LOG%" 2>&1
>>"%LOG%" echo ---
exit /b 0
 
:getver
"%~1" --version > "!WORK!\ver.txt" 2>&1
set "%~2=unknown"
set /p "%~2=" < "!WORK!\ver.txt"
exit /b 0
 
rem  Fallback when WMI is unusable: look the two known service names up with sc.exe
:legacy_discover
for %%S in (windows-collector log-collector) do (
    sc query %%S >nul 2>&1
    if not errorlevel 1 call :legacy_one %%S
)
exit /b 0
 
:legacy_one
set "RAW="
for /f "tokens=1,* delims=:" %%A in ('sc qc %~1 ^| findstr /C:"BINARY_PATH_NAME"') do set "RAW=%%B"
if not defined RAW exit /b 0
set "RAW=!RAW:~1!"
set "LEXE="
for /f delims^=^" %%P in ("!RAW!") do set "LEXE=%%P"
set "LEXE=!LEXE:.exe =.exe|!"
for /f "delims=|" %%P in ("!LEXE!") do set "LEXE=%%P"
>>"!WORK!\svcs.txt" echo %~1^|!LEXE!
exit /b 0
 
rem  :probe <url> <label> <blocking 1|0>   any HTTP answer counts as reachable
:probe
powershell -NoProfile -ExecutionPolicy Bypass -Command "try{[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]3072}catch{}; try{$r=[Net.WebRequest]::Create('%~1'); $r.UserAgent='Mozilla/5.0'; $r.Timeout=20000; $r.Proxy=[Net.WebRequest]::GetSystemWebProxy(); $r.Proxy.Credentials=[Net.CredentialCache]::DefaultCredentials; $x=$r.GetResponse(); $x.Close(); exit 0}catch [Net.WebException]{ if($_.Exception.Response -ne $null){exit 0}else{Write-Host $_.Exception.Message; exit 1}}catch{Write-Host $_.Exception.Message; exit 1}" >>"%LOG%" 2>&1
if errorlevel 1 (
    if "%~3"=="1" (
        call :say "[BLOCKER] cannot reach %~2 over HTTPS (firewall, proxy, SSL inspection or TLS 1.2)"
        set "NETBLOCK=1"
    ) else (
        call :say "[WARN] cannot reach %~2 (portal management inactive, log collection unaffected)"
    )
) else (
    call :say "[ OK ] reachable: %~2"
)
exit /b 0
 
rem  :download <url> <file>   PowerShell first, certutil as the fallback
:download
powershell -NoProfile -ExecutionPolicy Bypass -Command "try{[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]3072}catch{}; try{$w=New-Object Net.WebClient; $w.Headers.Add('User-Agent','Mozilla/5.0'); $w.Proxy=[Net.WebRequest]::GetSystemWebProxy(); $w.Proxy.Credentials=[Net.CredentialCache]::DefaultCredentials; $w.DownloadFile('%~1','%~2'); exit 0}catch{Write-Host $_.Exception.Message; exit 1}" >>"%LOG%" 2>&1
if not errorlevel 1 exit /b 0
certutil -urlcache -split -f "%~1" "%~2" >>"%LOG%" 2>&1
if exist "%~2" exit /b 0
exit /b 1
