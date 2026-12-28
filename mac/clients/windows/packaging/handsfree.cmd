@echo off
rem Handsfree (the Start menu entry): start the bundled brain in its own window
rem unless one already answers, then ask for tasks and run each one with the
rem Windows client. In its default mode, dry-run, nothing is clicked or typed.
rem With Drive on, the client asks for a yes every time before it acts.
rem No program of its own: cmd.exe runs this, and the brain runs through
rem handsfree-brain.cmd (python.exe -I -B).
setlocal EnableExtensions DisableDelayedExpansion
title Handsfree
set "HERE=%~dp0"
set "CLIENT=%HERE%bin\handsfree-windows.exe"

echo Windows preview: Handsfree plans each task and shows what it would do.
echo It does not click or type unless you turn Drive on.
echo.

rem Is a brain answering? --fake: fake backends, so the check installs no
rem input hooks and captures nothing from the screen; without --text it only
rem connects, and exits 0 when the brain answers and 1 when none does. Any
rem other code (2, 4 and up, or negative when Windows cannot load or stops the
rem client) means the client itself failed: stop and say so, never "ready".
rem An ERRORLEVEL variable in the environment would hide the real code.
set "ERRORLEVEL="
rem The owner token of the brain this launcher starts (below). One left in
rem the environment from elsewhere would make the client refuse every brain.
set "HANDSFREE_OWNER_TOKEN="
set "HANDSFREE_OWNER_BRAIN="
if not exist "%CLIENT%" goto no_client
"%CLIENT%" --fake >nul 2>&1
set "CODE=%errorlevel%"
if "%CODE%"=="0" goto ready
rem 3: another Handsfree's brain answers and serves only the Handsfree that
rem started it. A second brain could not get the port: say so instead.
if "%CODE%"=="3" goto other_handsfree
if not "%CODE%"=="1" goto client_failed
rem No brain answers: start one, but only when its files are there. A brain
rem that already answers needs none of them.
set "MISSING=%HERE%handsfree-brain.cmd"
if not exist "%MISSING%" goto missing
set "MISSING=%HERE%brain\python\python.exe"
if not exist "%MISSING%" goto missing
rem A fresh 32-byte owner token for the brain started here. The brain reads
rem it once (HANDSFREE_OWNER_TOKEN) and every client run below proves it holds
rem the same token and checks the brain's answer before anything is sent, so
rem a program that only holds the port gets nothing (same handshake as the
rem Mac app). The check below waits for that proof, not for any reply.
for /f "delims=" %%t in ('call "%MISSING%" -I -B -c "import secrets; print(secrets.token_hex(32))"') do set "HANDSFREE_OWNER_TOKEN=%%t"
if not defined HANDSFREE_OWNER_TOKEN goto no_token
set "HANDSFREE_OWNER_BRAIN=ws://127.0.0.1:8885/v1/session"
echo Starting the Handsfree brain in its own window...
rem --only-named-hosted: a key in the environment alone never picks a hosted
rem safety checker or speech-to-text (as the client's own brain start).
start "Handsfree brain" /min "%HERE%handsfree-brain.cmd" --only-named-hosted
for /l %%i in (1,1,60) do (
  timeout /t 1 /nobreak >nul
  "%CLIENT%" --fake >nul 2>&1 && goto ready
)
echo The brain did not answer within a minute. Open the "Handsfree brain"
echo window on the taskbar to see why.
pause
exit /b 1

:other_handsfree
echo Handsfree is already running: its brain serves only the Handsfree that
echo started it. Close the "Handsfree brain" window on the taskbar (and the
echo other Handsfree window), then start Handsfree again.
goto stop

:no_token
echo Handsfree cannot start its brain: the bundled Python made no owner token:
echo   "%MISSING%"
echo Reinstall Handsfree to put it back.
goto stop

:no_client
echo Handsfree cannot start: the Windows client is missing:
echo   "%CLIENT%"
echo Reinstall Handsfree to put it back.
goto stop

:client_failed
echo Handsfree cannot start: the Windows client exited with code %CODE%:
echo   "%CLIENT%"
echo Run that file in a terminal to see the error, or reinstall Handsfree.
goto stop

:missing
echo Handsfree cannot start its brain: this file is missing:
echo   "%MISSING%"
echo Reinstall Handsfree to put it back.
goto stop

:stop
pause
exit /b 1

:ready
echo Handsfree is ready. Esc twice stops a task.
echo To teach it a job, type "watch me do this:" and the job. Then do it yourself
echo and press Enter here.
echo To say a request out loud, type "speak". The microphone opens for that one
echo request only. Type "mic check" to see how loud you are.
echo To keep talking, type "live". It listens and watches until you type "stop".
echo To let it use your mouse and keyboard, type "drive on". "drive off" ends that.
echo The brain keeps running in its own window; close that window to stop it.
echo.

set "ACT="
:ask
set "TASK="
set /p "TASK=What should Handsfree do? "
if not defined TASK goto ask
rem Delayed expansion keeps & | < > ^ in the task as text; quotes are dropped
rem so the task stays one argument.
setlocal EnableDelayedExpansion
set "TASK=!TASK:"=!"
if /i "!TASK!"=="drive on" goto drive_on
if /i "!TASK!"=="drive off" goto drive_off
if /i "!TASK!"=="speak" (
  "!CLIENT!" !ACT! --voice
) else if /i "!TASK!"=="live" (
  "!CLIENT!" !ACT! --live
) else if /i "!TASK!"=="mic check" (
  "!CLIENT!" --mic-check
) else (
  "!CLIENT!" !ACT! --text "!TASK!"
)
endlocal
echo.
goto ask

:drive_on
endlocal
set "ACT=--mode drive --seconds 300"
echo Drive is on: Handsfree may move your real mouse and type. It asks you for a
echo yes before each request, or once when you start "live". Use the mouse or a key
echo to interrupt it. Press Esc twice to stop everything.
echo.
goto ask

:drive_off
endlocal
set "ACT="
echo Drive is off: Handsfree only shows what it would do.
echo.
goto ask
