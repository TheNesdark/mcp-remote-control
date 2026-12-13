# rc-agent-pascal — agente Windows en Free Pascal

Puerto del agente .NET (`agent-dotnet/`) a Free Pascal (sin Lazarus/LCL:
puro Win32 + RTL de FPC). Habla el mismo protocolo `proto: 1`
(WebSocket JSON) con el hub, así que puede convivir con el agente .NET
conectándose como un agente más, con otro nombre.

## Build

```sh
./build.sh                     # win64 (+ win32 si están las units i386-win32)
file build/rc-agent-pascal.exe # PE32+ x86-64, ~1.3 MB
```

Requiere Free Pascal 3.2.2 con units `win64` (`fp-units-win-*` en Debian)
y, para embeber el helper Java, `windres` de mingw-w64. La versión se lee
de `../shared/version.ts` (misma fuente que el agente .NET), también
como recurso `VS_VERSIONINFO` del binario. El jar del
helper AWT (`McpAwtAgent`) se incrusta como recurso RCDATA desde
`../agent-dotnet/java-helper/build/mcp-awt-helper.jar`; si no está, el
agente busca `mcp-awt-helper.jar` junto al exe en runtime.

## Despliegue de prueba (al lado del agente .NET, sin quitarlo)

En otra carpeta, con config propia — el agente .NET no se toca:

```bat
mkdir %LOCALAPPDATA%\mrc-pascal-test
:: copiar rc-agent-pascal.exe (+ mcp-awt-helper.jar si no va embebido)
rc-agent-pascal.exe --name PERSONAL-PASCAL --server ws://192.168.1.192:8787 ^
  --token <TOKEN> --config %LOCALAPPDATA%\mrc-pascal-test\agent.json ^
  --log-file %LOCALAPPDATA%\mrc-pascal-test\agent.log --no-watchdog --no-tray
```

Notas:
- El build de prueba (`MRC_PASCAL_TEST_BUILD=1 ./build.sh`) estampa
  versión `0.0.1`: si el hub resolviera el token hacia un agente ya
  existente, la versión menor hace que el hub rechace el hello
  (`superseded`) en vez de dejar que tome el id — el agente .NET queda
  intacto hagamos lo que hagamos.
- `--config` propio ⇒ identidad/agenteId propios tras el primer hello.
- Directorios propios: logs/watchdog/registro de hotpatches en
  `%LOCALAPPDATA%\mrc-remote-control-pascal` (no pisa los del .NET);
  autostart con clave propia `mcp-remote-control-pascal` en HKCU\Run.

Para una instalación persistente está `scripts/INSTALAR-AGENTE-PASCAL.bat`:
copia el exe (junto al .bat o desde `\\192.168.1.191\Hermes`) y
`ffmpeg.exe` (opcional) a `%LOCALAPPDATA%\mrc-remote-control-pascal`,
registra el autostart propio `mcp-remote-control-pascal` y arranca el
agente con tray+watchdog. El nombre sale de `%MRC_PASCAL_NAME%` o del
`COMPUTERNAME`.

## OTA (actualizaciones automáticas)

El hello anuncia `build: "pascal"` y el hub responde solo con el canal
`pascal*` del welcome (`pascalLatestVersion`, `pascalBinaryUnc`,
`pascalBinaryUrl`, `pascalBinarySha256`) — los agentes .NET nunca lo ven
(ni viceversa), así que cada flota se actualiza desde su fuente:

- La imagen Docker compila este agente (etapa `pascal-builder`, FPC
  cross win64) y el hub lo sirve en `/agent/pascal.exe`
  (`MRC_AGENT_PASCAL_PATH`), con el sha256 calculado del fichero servido.
  Alternativas por entorno: `MRC_AGENT_PASCAL_BINARY_UNC` (share SMB,
  preferido si está publicado) y `MRC_AGENT_PASCAL_BINARY_URL`.
- Al recibir un welcome con versión mayor, el agente descarga/copia el
  binario a `%LOCALAPPDATA%\mrc-remote-control-pascal\*.new.exe`,
  verifica el sha256 publicado (si hay) y la versión estampada en el
  recurso `VS_VERSIONINFO` del binario (que `build.sh` genera desde la
  misma versión), y aplica con el restart habitual (swap + relaunch).
- Guarda anti-bucle: máx. 3 intentos por versión objetivo
  (`auto-update-attempts.json` en LocalDir). Desactivable con
  `--no-auto-update` (o `MRC_NO_AUTO_UPDATE=1`).
- Verificado en vivo: una instancia `0.0.1` en PERSONAL se actualizó a
  `1.0.89` desde el endpoint del hub conservando su agentId.

## Cobertura funcional frente al agente .NET

Implementado: exec (con Job Object kill-tree), fs.*, info, ps.*,
screenshot, message, restart (swap + relaunch por schtasks), settings
job, diagnose, cámara (ffmpeg dshow), record (GDI + ffmpeg x264 o AVI
MJPEG puro, modos fijo/start/stop/status y split >15s con
`record.status`), stream (ffmpeg gdigrab/dshow o fallback GDI), las 25
tools CUA (UIA por COM crudo, JAB por FFI, árbol AWT vía helper Java
embebido —incl. panel, hotpatch y snippets—), browser CDP
(state/tabs/open/navigate/text/click/search/enable), tray con menú y
diálogo de ajustes Win32, watchdog `--watchdog`, DPAPI, primer arranque.

Limitaciones conocidas frente al .NET:
- Solo `ws://` (sin TLS): `wss://` devuelve error claro. El hub en LAN
  usa `ws://`; para `wss` haría falta cargar OpenSSL.
- OTA solo por HTTP plano (o UNC): si el servidor es `wss://` o la URL
  del binario es `https://`, el fallback HTTP no aplica (sin cliente
  TLS); la ruta UNC sí funciona.
- JAB solo en el build win64 (la DLL es `WindowsAccessBridge-64.dll`);
  el build win32 sigue teniendo UIA y el árbol AWT.
- `ps.list` sin WMI: `user` va null (igual que la ruta WMI del .NET) y
  `command` es la ruta de imagen (no la línea de comandos completa).
- `version` del tool CUA reporta `engine: uia3-com/free-pascal`.
- Los strings internos son CP1252: el texto en alfabetos fuera de
  Latin-1 (chino, árabe, cirílico…) sale como `?` en `browser text`.
  El español/inglés con acentos y `·`/`Ñ` salen correctos.
- `exec` aplica los overrides de entorno por prefijo de comando
  (`set` en cmd vía .bat temporal, `$env:` en PowerShell): un bloque
  `lpEnvironment` custom devuelve error 87 desde este proceso en las
  máquinas de prueba, aunque el agente .NET sí puede crearlo.
- record/cámara/stream prefieren `ffmpeg.exe` junto al exe (o en PATH);
  sin ffmpeg, record genera AVI MJPEG y el stream usa captura GDI.

## Verificación en PERSONAL (2026-12-13, build final 1.0.89)

Probado en vivo contra `PERSONAL-PASCAL` conviviendo con el agente
.NET `PERSONAL` (intacto): info, exec (cmd/PowerShell/env/timeout/
cancel), fs list/read/write/hash + transferencia con sha256, ps
list/kill, screenshot, diagnose (JAB + helper AWT v1.0.88), las tools
CUA (UIA/JAB/AWT con acentos correctos, input, clipboard texto/imagen/
archivos, ventana, drag, hotkeys, panel show/add/setProp/remove/
probeClass/hide, table_read), browser CDP completo
(state/tabs/open/navigate/text/click/search/enable — Chrome 159
permite la conexión tras pulsar «Permitir» en su prompt de depuración
remota), record fijo y start/status/stop (MP4 x264 con ffmpeg en la
carpeta; AVI sin él), stream de pantalla por HTTP (GDI y gdigrab,
ambos con frames completos; la URL anunciada usa el puerto principal
8787 del hub), cámara
(enumeración dshow verificada; PERSONAL no tiene cámara), message,
settings read/write, restart del agente y watchdog (relanza el main
tras matarlo), y login real en Genoma (usuario de la conversación,
SEDE HOSPITAL, sesión principal cargada). No probados por
destructivos o sin hardware: `hotpatch` con clase real (sí su error
limpio con clase inexistente, probeClass y reapply vacío),
`window close` y captura con cámara.
