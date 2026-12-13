#!/usr/bin/env bash
# deploy-hub.sh — despliega el hub en Dokploy. El Dockerfile compila los tres
# binarios del agente y el hub los sirve por HTTP:
#
#   /agent/latest.exe      net8   -> Windows 10/11
#   /agent/legacy.exe      net6   -> Windows 7 SP1 / 8 / 8.1 (x64)
#   /agent/legacy-x86.exe  net6   -> Windows 7 SP1 / 8 / 8.1 (32-bit)
#
# Los dos lados de la actualización tienen que hablar la misma versión: el hub
# se redespliega desde el repo y anuncia la versión de shared/version.ts; cada
# agente la compara al conectarse y se auto-actualiza desde su propio binario
# (las máquinas legacy nunca reciben el net8, que no arranca allí).
#
# Uso:
#   DOKPLOY_URL=http://192.168.1.192:3000 DOKPLOY_API_KEY=... scripts/deploy-hub.sh
#
# Variables de entorno:
#   APP_ID         id de la app de Dokploy (por defecto vrF20-AfsekB2AZOba-yw)
#   SKIP_HUB       poner a 1 para no desplegar el hub

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_ID="${APP_ID:-vrF20-AfsekB2AZOba-yw}"
DOKPLOY_URL="${DOKPLOY_URL:-http://192.168.1.192:3000}"
DOKPLOY_API_KEY="${DOKPLOY_API_KEY:-}"

if [ -z "$DOKPLOY_API_KEY" ]; then
  echo "Falta DOKPLOY_API_KEY (cabecera x-api-key)." >&2
  exit 1
fi

VERSION="$(grep -oE 'VERSION\s*=\s*"[0-9]+\.[0-9]+\.[0-9]+"' "$ROOT/shared/version.ts" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
echo "==> version del repo: $VERSION"

# ------------------------------------------------------------------- hub ----
if [ "${SKIP_HUB:-0}" != "1" ]; then
  echo "==> desplegando el hub (application-deploy)"
  # application-deploy vuelve a clonar el repo; application-redeploy reutiliza
  # el checkout anterior y puede desplegar una version vieja.
  curl -sS -X POST "$DOKPLOY_URL/api/application.deploy" \
    -H "x-api-key: $DOKPLOY_API_KEY" -H 'content-type: application/json' \
    -d "{\"applicationId\":\"$APP_ID\",\"title\":\"hub $VERSION\"}" >/dev/null
  echo "    despliegue lanzado; espera a que el contenedor arranque"
fi

echo
echo "Listo. Comprueba la version que anuncia el hub:"
echo "  curl -sS -H 'x-api-key: \$DOKPLOY_API_KEY' \\"
echo "    '$DOKPLOY_URL/api/application.one?applicationId=$APP_ID' | grep -o '\"applicationStatus\":\"[^\"]*\"'"
