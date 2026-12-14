@echo off
setlocal EnableDelayedExpansion

REM ---------------------------------------------------------------
REM  rc-agent-pascal - instalador (Free Pascal, convive con el .NET)
REM
REM  Deja el agente en %LOCALAPPDATA%\mrc-remote-control-pascal
REM  con autoinicio propio (acceso directo en Startup "mrc-pascal.lnk";
REM  el valor Run de HKCU con la linea larga no arranca en el logon de
REM  Windows 7, verificado con reinicios reales), tray y watchdog
REM  activos. No toca el agente .NET
REM  (mrc-remote-control): carpeta, config, autostart y mutex propios.
REM
REM  El binario se toma, en este orden:
REM    1. rc-agent-pascal.exe junto a este .bat
REM    2. \\192.168.1.191\Hermes\rc-agent-pascal.exe (share de despliegue)
REM
REM  ffmpeg.exe es opcional pero recomendado (record x264, camara y
REM  stream gdigrab): copialo junto a este .bat si lo quieres; el
REM  instalador NO lo descarga (esa descarga sin timeout dejaba la
REM  instalacion colgada). Sin ffmpeg el agente graba AVI MJPEG y
REM  usa captura GDI para el stream.
REM
REM  Nombre del agente: se pregunta al ejecutar (Enter = nombre de
REM  la maquina, %COMPUTERNAME%). Si %MRC_PASCAL_NAME% esta definida
REM  se usa esa y no se pregunta (instalacion desatendida).
REM ---------------------------------------------------------------

REM Servidor: se pregunta la IP LAN del hub (Enter = 192.168.1.192,
REM el actual). Con %MRC_PASCAL_SERVER_IP% definida no se pregunta.
if defined MRC_PASCAL_SERVER_IP (
  set "SERVER_IP=!MRC_PASCAL_SERVER_IP!"
) else (
  set /p "SERVER_IP_INPUT=IP del servidor [192.168.1.192]: "
  if defined SERVER_IP_INPUT (set "SERVER_IP=!SERVER_IP_INPUT!") else (set "SERVER_IP=192.168.1.192")
)
set "SERVER=ws://!SERVER_IP!:8787"
set "TOKEN=mrc_LajSuZKlZ57FDiI2ohKll0eisXagGTFndEv2GYu7-SY"
if defined MRC_PASCAL_NAME (
  set "NAME=!MRC_PASCAL_NAME!"
) else (
  set /p "NAME_INPUT=Nombre del agente [%COMPUTERNAME%]: "
  if defined NAME_INPUT (set "NAME=!NAME_INPUT!") else (set "NAME=%COMPUTERNAME%")
)

set "DIR=%LOCALAPPDATA%\mrc-remote-control-pascal"
set "EXE=%DIR%\rc-agent-pascal.exe"
set "CFG=%DIR%\agent.json"
set "LOG=%DIR%\logs\agent.log"
set "SHAREEXE=\\192.168.1.191\Hermes\rc-agent-pascal.exe"

REM ---------------------------------------------------------------
REM  Si ya esta instalado, solo abrirlo.
REM ---------------------------------------------------------------
if exist "%EXE%" (
  echo.
  echo   rc-agent-pascal ya esta instalado en %DIR%
  tasklist /fi "imagename eq rc-agent-pascal.exe" 2>nul | find /i "rc-agent-pascal.exe" >nul
  if errorlevel 1 (
    echo   Se abre ahora ^(no se descarga nada^).
    start "" "%EXE%" --config "%CFG%" --log-file "%LOG%"
  ) else (
    echo   Ya esta en marcha ^(no se descarga nada^).
  )
  echo   Para forzar una reinstalacion, borra "%EXE%" y vuelve a ejecutar.
  goto fin
)

echo.
echo   rc-agent-pascal - instalando
echo   ============================================
echo   Servidor: !SERVER!
echo   Nombre:   !NAME!
echo.

REM --- 1) localizar el binario ---
echo [1/4] Buscando rc-agent-pascal.exe...
set "SRC="
if exist "%~dp0rc-agent-pascal.exe" set "SRC=%~dp0rc-agent-pascal.exe"
if not defined SRC if exist "!SHAREEXE!" set "SRC=!SHAREEXE!"
if not defined SRC goto error_origen
echo        origen: !SRC!

REM --- 2) parar el agente Pascal anterior (no toca al .NET) ---
echo [2/4] Parando el agente Pascal anterior...
taskkill /f /im rc-agent-pascal.exe >nul 2>&1
timeout /t 2 /nobreak >nul

REM --- 3) instalar ---
echo [3/4] Instalando en %DIR%...
if not exist "%DIR%" mkdir "%DIR%"
copy /y "!SRC!" "%EXE%" >nul
if errorlevel 1 goto error_copia
powershell -NoProfile -Command "Unblock-File -Path '%EXE%' -ErrorAction SilentlyContinue" >nul 2>&1

REM ffmpeg opcional junto al exe
if exist "%~dp0ffmpeg.exe" (
  copy /y "%~dp0ffmpeg.exe" "%DIR%\ffmpeg.exe" >nul
  echo        ffmpeg: copiado desde junto al instalador
) else if not exist "%DIR%\ffmpeg.exe" (
  echo        AVISO: sin ffmpeg el record sera AVI y el stream por GDI.
  echo               ^(no se descarga nada; pon ffmpeg.exe junto a este
  echo                .bat y reinstala si lo quieres^).
)

REM --- 4) autoinicio + arranque ---
echo [4/4] Registrando el autoinicio y arrancando...
REM Si ya hay config se conserva el nombre guardado; server/token/config
REM y log se pasan siempre para que un config ilegible no deje al agente
REM sin poder conectar.
if exist "%CFG%" (
  set "AGENTARGS=--server !SERVER! --token !TOKEN!"
  echo        ^(config existente: se conserva el nombre guardado^)
) else (
  set "AGENTARGS=--name !NAME! --server !SERVER! --token !TOKEN!"
  echo        ^(instalacion nueva: se usara el nombre !NAME!^)
)
set "AGENTARGS=!AGENTARGS! --config "%CFG%" --log-file "%LOG%""

REM Autoinicio via acceso directo en Startup (no HKCU Run: esa linea,
REM de mas de 300 caracteres con rutas entrecomilladas, no llega a
REM ejecutarse en el logon de Windows 7; el .lnk guarda destino y
REM argumentos por separado y si arranca, probado con reinicio).
powershell -NoProfile -Command "$ws=New-Object -ComObject WScript.Shell; $s=$ws.CreateShortcut('%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\mrc-pascal.lnk'); $s.TargetPath='!EXE!'; $s.Arguments='!AGENTARGS!'; $s.WorkingDirectory='!DIR!'; $s.Save()" >nul 2>&1
reg delete "HKCU\Software\Microsoft\Windows\CurrentVersion\Run" /v "mcp-remote-control-pascal" /f >nul 2>&1
if not exist "%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\mrc-pascal.lnk" (
  echo        AVISO: no se pudo registrar el autoinicio.
) else (
  echo        Hecho: arrancara solo al iniciar sesion.
)

start "" "%EXE%" !AGENTARGS!
timeout /t 8 /nobreak >nul
tasklist /fi "imagename eq rc-agent-pascal.exe" 2>nul | find /i "rc-agent-pascal.exe" >nul
if errorlevel 1 (
  echo.
  echo   ERROR: el agente no arranco. Ultimas lineas de su log:
  echo   ------------------------------------------------------------
  if exist "%LOG%" (
    powershell -NoProfile -Command "Get-Content '%LOG%' -Tail 20"
  ) else (
    echo    (no hay log)
  )
  echo   ------------------------------------------------------------
  goto fin
)

echo.
echo   OK: rc-agent-pascal esta en marcha ^(tray + watchdog^).
echo   Log: %LOG%
echo   Config: %CFG%
goto fin

:error_origen
echo.
echo   ERROR: no se encuentra rc-agent-pascal.exe ni junto a este
echo   instalador ni en !SHAREEXE!
echo   Copia el exe junto a este .bat y vuelve a ejecutar.
goto fin

:error_copia
echo.
echo   ERROR: no se pudo copiar a "%EXE%".
echo   Cierra el agente Pascal (administrador de tareas) y vuelve a intentarlo.
goto fin

:fin
echo.
echo   Pulsa una tecla para cerrar esta ventana.
pause >nul
endlocal
