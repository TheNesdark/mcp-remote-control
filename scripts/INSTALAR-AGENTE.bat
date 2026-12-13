@echo off
setlocal EnableDelayedExpansion

REM ---------------------------------------------------------------
REM  rc-agent - instalador unico (sin share SMB)
REM
REM  Detecta Windows y la arquitectura, descarga el binario que
REM  corresponde del hub por HTTP y lo instala en
REM  %LOCALAPPDATA%\mrc-remote-control con autoinicio en HKCU\...\Run.
REM
REM  Endpoints del hub:
REM    /agent/latest.exe      net8  -> Windows 10/11 x64
REM    /agent/legacy.exe      net6  -> Windows 7 SP1 / 8 / 8.1 x64
REM    /agent/legacy-x86.exe  net6  -> Windows 32 bits (incl. Win10 x86)
REM
REM  Configura SERVER/TOKEN abajo. Esta ventana se queda abierta al
REM  final para poder leer el resultado.
REM ---------------------------------------------------------------

set "SERVER=ws://192.168.1.192:8787"
set "TOKEN=mrc_LajSuZKlZ57FDiI2ohKll0eisXagGTFndEv2GYu7-SY"
set "NAME=SERVER-RX"

set "DIR=%LOCALAPPDATA%\mrc-remote-control"
set "EXE=%DIR%\rc-agent.exe"
set "TMPEXE=%TEMP%\rc-agent-download.exe"
set "CFG=%APPDATA%\mcp-remote-control\agent.json"

REM ws:// -> http:// (wss:// -> https://): misma boca HTTP del hub.
set "HTTPBASE=!SERVER!"
set "HTTPBASE=!HTTPBASE:wss://=https://!"
set "HTTPBASE=!HTTPBASE:ws://=http://!"
if "!HTTPBASE:~-1!"=="/" set "HTTPBASE=!HTTPBASE:~0,-1!"

REM ---------------------------------------------------------------
REM  Deteccion de arquitectura y version de Windows
REM ---------------------------------------------------------------
REM PROCESSOR_ARCHITEW6432 existe cuando este cmd es de 32 bits sobre un
REM Windows de 64 bits.
set "ARCH=x86"
if /i "%PROCESSOR_ARCHITECTURE%"=="AMD64" set "ARCH=x64"
if /i "%PROCESSOR_ARCHITEW6432%"=="AMD64" set "ARCH=x64"

REM WMI no sufre el shim de compatibilidad: devuelve 6.1 (Win7), 6.2 (Win8),
REM 6.3 (8.1) o 10.0 (Win10/11) de verdad. Si falla, FAMILY queda en legacy,
REM que es la opcion segura: el net6 arranca desde Windows 7 hasta Windows 11.
set "OSVER=desconocida"
for /f "usebackq delims=" %%v in (`powershell -NoProfile -Command "(Get-WmiObject Win32_OperatingSystem).Version" 2^>nul`) do set "OSVER=%%v"
set "OSMAJOR="
for /f "tokens=1 delims=." %%a in ("!OSVER!") do set "OSMAJOR=%%a"

REM El net8 solo corre en Windows 10+ x64. Todo lo demas usa net6, que
REM tambien arranca en Windows 7 SP1 / 8 / 8.1 y en Windows de 32 bits.
set "FAMILY=legacy"
if "!OSMAJOR!"=="10" set "FAMILY=modern"
set "SRC=legacy.exe"
if "!ARCH!"=="x86" set "SRC=legacy-x86.exe"
if "!FAMILY!"=="modern" if "!ARCH!"=="x64" set "SRC=latest.exe"
set "URL=!HTTPBASE!/agent/!SRC!"

echo.
echo   rc-agent - instalando
echo   ============================================
echo   Windows:  !OSVER! ^(!ARCH!^)
echo   Binario:  !SRC!
echo   Servidor: !SERVER!
echo.

REM --- 1) descargar del hub ---
echo [1/4] Descargando el agente...
if exist "%TMPEXE%" del /f /q "%TMPEXE%" >nul 2>&1
powershell -NoProfile -Command "(New-Object System.Net.WebClient).DownloadFile('!URL!', '%TMPEXE%')"
if not exist "%TMPEXE%" goto error_descarga
set "SIZE="
for %%A in ("%TMPEXE%") do set "SIZE=%%~zA"
if not defined SIZE goto error_descarga
if "!SIZE!"=="0" goto error_descarga
echo        descargado: !SIZE! bytes

REM --- 2) parar el agente anterior ---
echo [2/4] Parando el agente anterior...
taskkill /f /im rc-agent.exe >nul 2>&1
timeout /t 2 /nobreak >nul

REM --- 3) instalar ---
echo [3/4] Instalando en %DIR%...
if not exist "%DIR%" mkdir "%DIR%"
copy /y "%TMPEXE%" "%EXE%" >nul
if errorlevel 1 goto error_copia
del /f /q "%TMPEXE%" >nul 2>&1

REM Quitar la marca "descargado de internet" (Win8+). En Win7 PowerShell 2.0
REM no tiene Unblock-File: el error se ignora y no pasa nada, porque el
REM archivo lo bajo este script y no un navegador.
powershell -NoProfile -Command "Unblock-File -Path '%EXE%' -ErrorAction SilentlyContinue" >nul 2>&1

REM La version se lee del binario QUE SE ACABA DE COPIAR, para ver de verdad
REM que quedo instalado. El FileVersion es "1.0.31.0"; ProductVersion "1.0.31".
set "VER="
for /f "usebackq delims=" %%v in (`powershell -NoProfile -Command "(Get-Item '%EXE%').VersionInfo.ProductVersion.Split('+')[0]" 2^>nul`) do set "VER=%%v"
if defined VER (
  echo        version instalada: !VER!
) else (
  echo        AVISO: no se pudo leer la version del binario instalado.
)

REM --- 4) autoinicio + arranque ---
echo [4/4] Registrando el autoinicio y arrancando...
REM Si ya hay config se conserva el nombre guardado (no se pisa con NAME);
REM server y token se pasan siempre para que un config ilegible no deje al
REM agente sin poder conectar.
if exist "%CFG%" (
  set "AGENTARGS=--server !SERVER! --token !TOKEN!"
  echo        (config existente: se conserva el nombre guardado)
) else (
  set "AGENTARGS=--name !NAME! --server !SERVER! --token !TOKEN!"
  echo        (instalacion nueva: se usara el nombre !NAME!)
)

set "RUNCMD="%EXE%""
if defined AGENTARGS set "RUNCMD="%EXE%" !AGENTARGS!"
reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\Run" /v "mcp-remote-control" /t REG_SZ /d "!RUNCMD!" /f >nul 2>&1
if errorlevel 1 (
  echo        AVISO: no se pudo registrar el autoinicio.
) else (
  echo        Hecho: arrancara solo al iniciar sesion.
)

start "" "%EXE%" !AGENTARGS!
timeout /t 8 /nobreak >nul
tasklist /fi "imagename eq rc-agent.exe" 2>nul | find /i "rc-agent.exe" >nul
if errorlevel 1 (
  echo.
  echo   ERROR: el agente no arranco. Ultimas lineas de su log:
  echo   ------------------------------------------------------------
  if exist "%DIR%\logs\agent.log" (
    powershell -NoProfile -Command "Get-Content '%DIR%\logs\agent.log' -Tail 20"
  ) else (
    echo   (no hay log)
  )
  echo   ------------------------------------------------------------
  goto fin
)

echo.
echo   OK: el agente esta en marcha.
echo   Log: %DIR%\logs\agent.log
goto fin

:error_descarga
echo.
echo   ERROR: no se pudo descargar el agente:
echo     !URL!
echo   Comprueba que el hub responde en !HTTPBASE! y que ese
echo   endpoint existe (el binario legacy debe estar publicado).
goto fin

:error_copia
echo.
echo   ERROR: no se pudo copiar a "%EXE%".
echo   Cierra el agente (administrador de tareas) y vuelve a intentarlo.
goto fin

:fin
echo.
echo   Pulsa una tecla para cerrar esta ventana.
pause >nul
endlocal
