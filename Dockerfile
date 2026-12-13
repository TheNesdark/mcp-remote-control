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
# Dos puertos: 8787 = WebSocket de los agentes (rc-agent-pascal.exe), 8788 = MCP HTTP
# para opencode. Los datos (SQLite de tokens, auditoría, screenshots) viven en
# /app/server/data -> monta un volumen o se pierden al recrear el contenedor.
#
# El agente Windows es el Pascal (agent-pascal/, Free Pascal): se compila
# aqui en una etapa separada (cross-compile win64 con FPC + mingw) y se
# deja en /app/agent/rc-agent-pascal.exe. El hub lo sirve por HTTP en
# /agent/pascal.exe (MRC_AGENT_PASCAL_PATH) y los agentes Pascal lo
# descargan automaticamente al conectarse cuando el welcome anuncia una
# version mayor (OTA, canal pascal*). El build .NET (agent-dotnet/) ya no
# se compila ni se sirve: la flota migro por completo al Pascal.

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
# 0) agente Windows (Pascal): agent-pascal/ con Free Pascal (cross win64)
# ---------------------------------------------------------------------------
# Mismos paquetes que el entorno de desarrollo (Debian + FPC 3.2.2): el
# compilador, las units win64 (rtl/base/fcl/net) y el binutils mingw para
# enlazar y para windres (el recurso VS_VERSIONINFO que el OTA verifica).
# build.sh lee shared/version.ts para estampar la versión y embebe el jar
# del helper AWT de la etapa java-builder.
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
    MRC_AGENT_PASCAL_PATH=/app/agent/rc-agent-pascal.exe

COPY --from=deps /app/node_modules ./node_modules
COPY package.json tsconfig.json ./
COPY shared ./shared
COPY server ./server
# Binario del agente Pascal (build cross-compilado en la etapa
# pascal-builder), servido en /agent/pascal.exe.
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