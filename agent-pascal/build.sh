#!/usr/bin/env bash
# Builds rc-agent-pascal.exe (Free Pascal port of agent-dotnet).
# Produces build/rc-agent-pascal.exe (win64) and, when the i386-win32 units
# are available, build/rc-agent-pascal-win32.exe.
# The version is read from ../shared/version.ts (single source of truth),
# like the .NET agent does. Set MRC_PASCAL_TEST_BUILD=1 to stamp a low
# 0.0.1 version (used for the side-by-side test deploy on PERSONAL so the
# hub can never let this build take over an existing agent id).
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(grep -oE 'VERSION = "[0-9]+\.[0-9]+\.[0-9]+"' ../shared/version.ts | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
if [ -n "${MRC_PASCAL_TEST_BUILD:-}" ]; then
  VERSION="0.0.1"
fi
echo "const PASCAL_VERSION = '$VERSION';" > src/uVersion.inc
echo "==> PASCAL_VERSION = $VERSION"

# --- built-in fleet defaults (src/uBuiltIn.inc) ---
# Server + hub token baked into the binary so a bare copy of the exe
# (downloaded from /agent/pascal.exe, no installer, no args) connects
# on its own. CLI/env still win at runtime (see uSettings.LoadSettings).
# Overrides for staging/other hubs: MRC_PASCAL_BUILTIN_SERVER /
# MRC_PASCAL_BUILTIN_TOKEN at build time. Keep the default token in sync
# with TOKEN in scripts/INSTALAR-AGENTE-PASCAL.bat.
BUILTIN_SERVER="${MRC_PASCAL_BUILTIN_SERVER:-ws://192.168.1.192:8787}"
BUILTIN_TOKEN="${MRC_PASCAL_BUILTIN_TOKEN:-mrc_LajSuZKlZ57FDiI2ohKll0eisXagGTFndEv2GYu7-SY}"
{
  echo "BuiltInServer = '$BUILTIN_SERVER';"
  echo "BuiltInToken = '$BUILTIN_TOKEN';"
} > src/uBuiltIn.inc
echo "==> built-in server/token embedded ($BUILTIN_SERVER)"

PPC="${PPCROSS:-}"
if [ -z "$PPC" ]; then
  if command -v fpc >/dev/null 2>&1; then
    PPC="fpc"
  else
    PPC="/usr/lib/x86_64-linux-gnu/fpc/3.2.2/ppcx64"
  fi
fi
echo "==> compiler: $PPC"

# --- VS_VERSIONINFO resource: OTA verifies the stamped file version ---
# The version comes from the same $VERSION above (uVersion.inc), so a test
# build (0.0.1) also stamps 0.0.1 into the binary metadata.
VERSION_FLAGS=()
IFS='.' read -r V1 V2 V3 <<< "$VERSION"
mkdir -p build
cat > build/version.rc <<EOF
#include <winver.h>
VS_VERSIONINFO VERSIONINFO
FILEVERSION $V1,$V2,$V3,0
PRODUCTVERSION $V1,$V2,$V3,0
FILEFLAGSMASK 0x3fL
FILEFLAGS 0x0L
FILEOS 0x40004L
FILETYPE 0x1L
FILESUBTYPE 0x0L
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904B0"
        BEGIN
            VALUE "FileVersion", "$VERSION.0"
            VALUE "ProductVersion", "$VERSION"
            VALUE "FileDescription", "mcp-remote-control agent (Pascal)"
            VALUE "ProductName", "mcp-remote-control"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x409, 1200
    END
END
EOF
if command -v x86_64-w64-mingw32-windres >/dev/null 2>&1; then
  x86_64-w64-mingw32-windres build/version.rc -O coff -o src/version.res
  VERSION_FLAGS=(-dEMBED_VERSION)
  echo "==> version resource embedded (src/version.res, $VERSION)"
else
  echo "!! windres not found: building without VS_VERSIONINFO (OTA file-version check fails closed)"
fi

# --- embed the Java AWT helper jar as an RCDATA resource (id 1000) ---
EMBED_FLAGS=()
if [ -f ../agent-dotnet/java-helper/build/mcp-awt-helper.jar ]; then
  mkdir -p build
  cp ../agent-dotnet/java-helper/build/mcp-awt-helper.jar build/mcp-awt-helper.jar
  printf '1000 RCDATA "%s"\n' "$PWD/build/mcp-awt-helper.jar" > build/helper.rc
  if command -v x86_64-w64-mingw32-windres >/dev/null 2>&1; then
    x86_64-w64-mingw32-windres build/helper.rc -O coff -o src/helper.res
    EMBED_FLAGS=(-dEMBED_HELPER)
    echo "==> helper jar embedded (src/helper.res)"
  else
    echo "!! windres not found: building without embedded helper jar (ship mcp-awt-helper.jar next to the exe)"
  fi
else
  echo "!! no helper jar at ../agent-dotnet/java-helper/build/mcp-awt-helper.jar (AWT ops will need the jar next to the exe)"
fi

mkdir -p build
rm -f src/*.ppu src/*.o

echo "==> building win64"
"$PPC" -TWin64 -Px86_64 -WG -O2 -Fu./src "${EMBED_FLAGS[@]}" "${VERSION_FLAGS[@]}" -obuild/rc-agent-pascal.exe src/rc-agent.lpr || {
  # fall back to the raw ppcx64 binary path used on Debian multiarch
  /usr/lib/x86_64-linux-gnu/fpc/3.2.2/ppcx64 -TWin64 -Px86_64 -WG -O2 -Fu./src "${EMBED_FLAGS[@]}" "${VERSION_FLAGS[@]}" -obuild/rc-agent-pascal.exe src/rc-agent.lpr
}
ls -la build/rc-agent-pascal.exe

# --- win32 (only if the i386-win32 units are installed) ---
if ls /usr/lib/x86_64-linux-gnu/fpc/*/units/i386-win32/rtl/system.ppu >/dev/null 2>&1; then
  echo "==> building win32"
  rm -f src/*.ppu src/*.o
  EMBED32=()
  VFLAGS32=()
  if [ -f src/helper.res ] && command -v i686-w64-mingw32-windres >/dev/null 2>&1; then
    i686-w64-mingw32-windres build/helper.rc -O coff -o src/helper.res
    EMBED32=(-dEMBED_HELPER)
  fi
  if command -v i686-w64-mingw32-windres >/dev/null 2>&1; then
    i686-w64-mingw32-windres build/version.rc -O coff -o src/version.res
    VFLAGS32=(-dEMBED_VERSION)
  fi
  "$PPC" -TWin32 -Pi386 -WG -O2 -Fu./src "${EMBED32[@]}" "${VFLAGS32[@]}" -obuild/rc-agent-pascal-win32.exe src/rc-agent.lpr || \
    echo "!! win32 build failed (continuing with win64 only)"
  ls -la build/rc-agent-pascal-win32.exe 2>/dev/null || true
else
  echo "==> win32 units not installed (apt install fp-units-win-rtl provides i386-win32 on some distros); skipping win32"
fi

# restore the release stamps for the committed tree
VERSION="$(grep -oE 'VERSION = "[0-9]+\.[0-9]+\.[0-9]+"' ../shared/version.ts | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
echo "const PASCAL_VERSION = '$VERSION';" > src/uVersion.inc
{
  echo "BuiltInServer = '${MRC_PASCAL_BUILTIN_SERVER:-ws://192.168.1.192:8787}';"
  echo "BuiltInToken = '${MRC_PASCAL_BUILTIN_TOKEN:-mrc_LajSuZKlZ57FDiI2ohKll0eisXagGTFndEv2GYu7-SY}';"
} > src/uBuiltIn.inc
echo "done: build/rc-agent-pascal.exe (version $VERSION)"
