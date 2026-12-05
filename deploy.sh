#!/usr/bin/env bash
#
# deploy.sh — Despliegue en producción con Docker Compose.
#
# Uso:
#   ./deploy.sh              # git pull + build + up + healthcheck
#   ./deploy.sh --no-pull    # omite git pull
#   ./deploy.sh --no-build   # no reconstruye, solo up -d
#   ./deploy.sh --pull       # build --pull (actualiza imágenes base)
#   ./deploy.sh --logs       # sigue logs al terminar
#   ./deploy.sh -h|--help    # muestra esta ayuda
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

SERVICE="ppg-unified"
DO_GIT_PULL=true
DO_BUILD=true
BUILD_PULL=false
FOLLOW_LOGS=false

usage() {
    sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
}

for arg in "$@"; do
    case "$arg" in
        --no-pull)  DO_GIT_PULL=false ;;
        --no-build) DO_BUILD=false ;;
        --pull)     BUILD_PULL=true ;;
        --logs)     FOLLOW_LOGS=true ;;
        -h|--help)  usage ;;
        *)
            echo "Opción desconocida: $arg" >&2
            echo "Usa --help para ver las opciones disponibles." >&2
            exit 1
            ;;
    esac
done

log()  { printf '\n[deploy] %s\n' "$*"; }
fail() { printf '\n[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

# ── Detectar motor de Compose ──────────────────────────────────────────────────
command -v docker >/dev/null 2>&1 || fail "Docker no está instalado o no está en el PATH."

if docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose)
else
    fail "No se encontró 'docker compose' ni 'docker-compose'."
fi

# ── Prerrequisitos ─────────────────────────────────────────────────────────────
[ -f .env ] || fail "No existe .env. Crea uno con: cp .env.example .env y edítalo."
mkdir -p data uploads

# ── Código ─────────────────────────────────────────────────────────────────────
if [ "$DO_GIT_PULL" = true ]; then
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        log "Actualizando código (git pull --ff-only)..."
        git pull --ff-only
    else
        log "Aviso: no es un repositorio git; se omite git pull."
    fi
else
    log "Se omite git pull (--no-pull)."
fi

# ── Permisos de volúmenes (el contenedor corre como UID/GID 1001) ──────────────
if [ "$(id -u)" -eq 0 ]; then
    chown -R 1001:1001 data uploads 2>/dev/null || true
else
    for d in data uploads; do
        [ -w "$d" ] || printf '[deploy] Aviso: "%s" no es escribible; el contenedor (UID 1001) podría fallar al escribir.\n' "$d" >&2
    done
fi

# ── Build ──────────────────────────────────────────────────────────────────────
if [ "$DO_BUILD" = true ]; then
    if [ "$BUILD_PULL" = true ]; then
        log "Construyendo imagen (--pull)..."
        "${COMPOSE[@]}" build --pull
    else
        log "Construyendo imagen..."
        "${COMPOSE[@]}" build
    fi
else
    log "Se omite el build (--no-build)."
fi

# ── Levantar servicios ─────────────────────────────────────────────────────────
log "Levantando servicios..."
"${COMPOSE[@]}" up -d --remove-orphans

# ── Healthcheck ────────────────────────────────────────────────────────────────
APP_PORT="$(grep -E '^APP_PORT=' .env 2>/dev/null | tail -n1 | cut -d= -f2- | tr -d '"'\''[:space:]' || true)"
APP_PORT="${APP_PORT:-5000}"

CID="$("${COMPOSE[@]}" ps -q "$SERVICE" 2>/dev/null || true)"
if [ -z "$CID" ]; then
    printf '\n[deploy] ERROR: no se encontró el contenedor del servicio "%s".\n' "$SERVICE" >&2
    "${COMPOSE[@]}" logs --tail=60 || true
    exit 1
fi

log "Esperando a que el contenedor esté saludable (máx. 60 s)..."
HEALTHY=false
for ((i = 0; i < 30; i++)); do
    STATUS="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$CID" 2>/dev/null || echo unknown)"
    case "$STATUS" in
        healthy|running)
            HEALTHY=true
            break
            ;;
        unhealthy)
            printf '\n[deploy] ERROR: el contenedor reportó estado "unhealthy".\n' >&2
            "${COMPOSE[@]}" logs --tail=60 || true
            exit 1
            ;;
    esac
    sleep 2
done

if [ "$HEALTHY" != true ]; then
    printf '\n[deploy] ERROR: el contenedor no quedó saludable a tiempo (estado: %s).\n' "${STATUS:-unknown}" >&2
    "${COMPOSE[@]}" logs --tail=60 || true
    exit 1
fi

# Verificación HTTP de respaldo (si curl está disponible)
if command -v curl >/dev/null 2>&1; then
    if ! curl -fsS "http://localhost:${APP_PORT}/health" >/dev/null 2>&1; then
        printf '\n[deploy] Aviso: /health no respondió por HTTP en el puerto %s.\n' "$APP_PORT" >&2
    fi
fi

log "Despliegue completado correctamente."
printf 'URL: http://localhost:%s\n\n' "$APP_PORT"
"${COMPOSE[@]}" ps

if [ "$FOLLOW_LOGS" = true ]; then
    log "Siguiendo logs (Ctrl+C para salir)..."
    exec "${COMPOSE[@]}" logs -f
fi
