# mcp-remote-control — servidor central (hub de agentes + MCP sobre HTTP).
#
# Build:
#   docker build -t mrc-server .
# Run:
#   docker run -d --name mrc \
#     -p 8787:8787 -p 8788:8788 \
#     -v mrc-data:/app/server/data \
#     --env-file .env \
#     mrc-server
#
# Dos puertos: 8787 = WebSocket de los agentes (rc-agent.exe), 8788 = MCP HTTP
# para opencode. Los datos (SQLite de tokens, auditoría, screenshots) viven en
# /app/server/data -> monta un volumen o se pierden al recrear el contenedor.
#
# El agente Windows (.NET 8, agent-dotnet/) SE compila aqui en una etapa
# separada (cross-compile para win-x64 con EnableWindowsTargeting) y se
# deja en /app/agent/rc-agent.exe. El hub lo sirve por HTTP en
# /agent/latest.exe (MRC_AGENT_BINARY_PATH) y los agentes lo descargan
# automaticamente al conectarse (OTA). Las builds legacy para Windows 7 SP1 /
# 8 / 8.1 (net6, x64/x86) se compilan en la misma etapa y el hub las sirve en
# /agent/legacy.exe y /agent/legacy-x86.exe (ver docs/OPERATIONS.md).
# El agente Pascal (agent-pascal/, Free Pascal) se compila en su propia
# etapa (cross-compile win64 con FPC + mingw) y el hub lo sirve en
# /agent/pascal.exe (MRC_AGENT_PASCAL_PATH); su OTA usa el canal pascal*
# del welcome, separado del .NET.

# ---------------------------------------------------------------------------
# 0a) helper Java del agente (lectura del árbol AWT de apps Swing)
# ---------------------------------------------------------------------------
FROM eclipse-temurin:21-jdk AS java-builder
WORKDIR /src
COPY agent-dotnet/java-helper ./java-helper
RUN javac --release 8 -cp java-helper/lib/asm-9.7.jar -d build/classes java-helper/src/McpAwtAgent.java \
 && javac --release 8 -d build/classes java-helper/src/McpAwtAttach.java \
 && (cd build/classes && jar xf ../../java-helper/lib/asm-9.7.jar) \
 && jar --create --file build/mcp-awt-helper.jar --manifest java-helper/AgentManifest.mf -C build/classes . \
 && mkdir -p /out && cp build/mcp-awt-helper.jar /out/mcp-awt-helper.jar

# ---------------------------------------------------------------------------
# 0) agente Windows: net8 win-x64 + legacy net6 win-x64/x86 (self-contained)
# ---------------------------------------------------------------------------
FROM mcr.microsoft.com/dotnet/sdk:8.0 AS agent-builder
WORKDIR /src
COPY agent-dotnet ./agent-dotnet
# El csproj lee ../shared/version.ts para estampar Version/FileVersion: sin
# este archivo el binario sale como 1.0.0 y los agentes rechazan el OTA
# ("the build is 1.0.0, the hub announced X").
COPY shared/version.ts ./shared/version.ts
# El jar del helper AWT ya compilado: el csproj lo embebe tal cual (aquí no
# hay JDK; su target BuildJavaHelper solo lo regenera si javac existe).
COPY --from=java-builder /out/mcp-awt-helper.jar ./agent-dotnet/java-helper/build/mcp-awt-helper.jar
RUN dotnet publish agent-dotnet -c Release -r win-x64 --self-contained true \
      -p:EnableWindowsTargeting=true \
      -p:IncludeNativeLibrariesForSelfExtract=true \
      -p:RequireJavaHelper=true \
      -o /out -v q --nologo
# Legacy build (net6) para Windows 7 SP1 / 8 / 8.1, x64 y x86: esos equipos no
# pueden ejecutar el binario net8. Mismas fuentes, target framework anterior.
RUN dotnet publish agent-dotnet -c Release -r win-x64 --self-contained true \
      -p:EnableWindowsTargeting=true -p:LegacyWindows=true \
      -p:IncludeNativeLibrariesForSelfExtract=true \
      -p:RequireJavaHelper=true \
      -o /out/legacy-x64 -v q --nologo
RUN dotnet publish agent-dotnet -c Release -r win-x86 --self-contained true \
      -p:EnableWindowsTargeting=true -p:LegacyWindows=true \
      -p:IncludeNativeLibrariesForSelfExtract=true \
      -p:RequireJavaHelper=true \
      -o /out/legacy-x86 -v q --nologo

# ---------------------------------------------------------------------------
# 0b) agente Windows (Pascal): agent-pascal/ con Free Pascal (cross win64)
# ---------------------------------------------------------------------------
# Mismos paquetes que el entorno de desarrollo (Debian + FPC 3.2.2): el
# compilador, las units win64 (rtl/base/fcl/net) y el binutils mingw para
# enlazar y para windres (el recurso VS_VERSIONINFO que el OTA verifica).
# build.sh lee shared/version.ts para estampar la versión, igual que el
# csproj .NET, y embebe el jar del helper AWT de la etapa java-builder.
FROM debian:trixie-slim AS pascal-builder
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      fpc fp-units-win-rtl fp-units-win-base fp-units-win-fcl fp-units-win-net \
      binutils-mingw-w64-x86-64 mingw-w64-x86-64-dev gcc-mingw-w64-x86-64 \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY agent-pascal ./agent-pascal
COPY shared/version.ts ./shared/version.ts
COPY --from=java-builder /out/mcp-awt-helper.jar ./agent-dotnet/java-helper/build/mcp-awt-helper.jar
RUN cd agent-pascal && ./build.sh \
 && mkdir -p /out && cp build/rc-agent-pascal.exe /out/rc-agent-pascal.exe

# ---------------------------------------------------------------------------
# 1) dependencias (capa cacheable: solo se invalida si cambian los manifests)
# ---------------------------------------------------------------------------
FROM oven/bun:1.4.3 AS deps
WORKDIR /app
COPY package.json bun.lock ./
COPY shared/package.json ./shared/
COPY server/package.json ./server/
RUN bun install --frozen-lockfile --production

# ---------------------------------------------------------------------------
# 2) runtime: solo lo necesario para servir (sin tests)
# ---------------------------------------------------------------------------
FROM oven/bun:1.4.3 AS runtime
WORKDIR /app

# tini recoge zombies y propaga SIGTERM (el hub cierra sockets al salir).
RUN apt-get update \
 && apt-get install -y --no-install-recommends tini \
 && rm -rf /var/lib/apt/lists/*

ENV NODE_ENV=production \
    MRC_HOST=0.0.0.0 \
    MRC_PORT=8787 \
    MRC_MCP_HTTP_PORT=8788 \
    MRC_DATA_DIR=/app/server/data \
    MRC_LOG_LEVEL=info \
    MRC_AGENT_BINARY_PATH=/app/agent/rc-agent.exe \
    MRC_AGENT_BINARY_PATH_LEGACY=/app/agent/rc-agent-win7-x64.exe \
    MRC_AGENT_BINARY_PATH_LEGACY_X86=/app/agent/rc-agent-win7-x86.exe \
    MRC_AGENT_PASCAL_PATH=/app/agent/rc-agent-pascal.exe

COPY --from=deps /app/node_modules ./node_modules
COPY package.json tsconfig.json ./
COPY shared ./shared
COPY server ./server
# Binarios del agente (build cross-compilado en la etapa agent-builder):
# net8 para Win10/11 y legacy net6 para Win7/8/8.1 (x64 y x86), servidos en
# /agent/latest.exe, /agent/legacy.exe y /agent/legacy-x86.exe. El build
# Pascal (etapa pascal-builder) se sirve en /agent/pascal.exe.
COPY --from=agent-builder /out/rc-agent.exe /app/agent/rc-agent.exe
COPY --from=agent-builder /out/legacy-x64/rc-agent.exe /app/agent/rc-agent-win7-x64.exe
COPY --from=agent-builder /out/legacy-x86/rc-agent.exe /app/agent/rc-agent-win7-x86.exe
COPY --from=pascal-builder /out/rc-agent-pascal.exe /app/agent/rc-agent-pascal.exe

# Usuario sin privilegios; el directorio de datos es el único escribible.
# /app/agent queda para el binario OTA si se monta o copia (opcional).
RUN useradd --system --uid 10001 --home /app mrc \
 && mkdir -p /app/server/data/screenshots /app/agent \
 && chown -R mrc:mrc /app/server/data /app/agent
USER mrc

VOLUME ["/app/server/data"]

EXPOSE 8787 8788

# El hub expone GET / con {ok:true}; es la comprobación más barata y honesta.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD bun -e "const p=process.env.MRC_PORT||8787; const r=await fetch('http://127.0.0.1:'+p+'/'); if(!r.ok) process.exit(1); const j=await r.json(); if(!j.ok) process.exit(1);" || exit 1

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["bun", "run", "server/src/index.ts", "--no-mcp-stdio"]