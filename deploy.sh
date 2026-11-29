#!/usr/bin/env bash
# Paynless deployment script. Run on the Docker host (e.g. TrueNAS).
#
# Usage: ./deploy.sh [branch]        (default branch: main)
#
# What it does:
#   1. Syncs this repo to origin/<branch> (local edits on the server are discarded)
#   2. Builds a Docker image (tagged paynless:<git-sha> and paynless:latest)
#   3. Stops the app, snapshots the database, applies DB migrations
#   4. Starts the new version and health-checks it
#   5. Records the deploy in data/backup/deploy-history.log (used by rollback.sh)
#
# Database location and credentials come from .env (same file docker compose
# reads), so there is a single source of truth. See README.md for setup.
set -euo pipefail

BRANCH="${1:-${BRANCH:-main}}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

# ---------------------------------------------------------------- config --
ENV_FILE="$REPO_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: $ENV_FILE not found."
  echo "Copy .env.example to .env and set at least DATA_DIR, HA_URL and HA_TOKEN (see README.md)."
  exit 1
fi

# DATA_DIR is read from .env so the script and docker compose agree on where
# the database lives.
DATA_DIR="$(grep '^DATA_DIR=' "$ENV_FILE" | tail -n1 | cut -d= -f2-)"
DATA_DIR="$(printf '%s' "$DATA_DIR" | sed 's/\r$//; s/^"//; s/"$//; s/^[[:space:]]*//; s/[[:space:]]*$//')"
DATA_DIR="${DATA_DIR:-$REPO_DIR/data}"

BACKUP_DIR="$DATA_DIR/backup"
HISTORY_LOG="$BACKUP_DIR/deploy-history.log"
HEALTH_URL="${HEALTH_URL:-http://localhost:3000/api/health}"
SERVICE="paynless"

command -v docker >/dev/null 2>&1 || { echo "ERROR: docker not found on PATH."; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "ERROR: docker compose plugin not available."; exit 1; }

# --------------------------------------------------------------- helpers --
PHASE="init"
SUCCESS=false
NEW_SHA=""
PREV_SHA=""
BACKUP_FILE=""

log() { printf '\n==> %s\n' "$1"; }

# History format: <timestamp> | <action> | <target> | <previous> | <backup> | <result>
history_write() {
  mkdir -p "$BACKUP_DIR"
  printf '%s | %s | %s | %s | %s | %s\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" "$2" "$3" "$4" "$5" >> "$HISTORY_LOG"
}

on_exit() {
  local code=$?
  if [ "$SUCCESS" = true ]; then
    return 0
  fi
  printf '\n!! Deploy failed during phase: %s\n' "$PHASE"
  history_write "deploy" "${NEW_SHA:-unknown}" "${PREV_SHA:-none}" "${BACKUP_FILE:-none}" "failed"
  printf 'To roll back to the previous version:\n'
  printf '    ./rollback.sh %s %s\n' "${BACKUP_FILE:-<backup-file>}" "${PREV_SHA:-<image-tag>}"
  exit "$code"
}
trap on_exit EXIT

# ------------------------------------------------------------- main flow --
log "Syncing code (origin/$BRANCH)"
PHASE="git sync"
git fetch origin "$BRANCH"
# Deterministic deploys: the server copy always matches origin exactly.
git reset --hard "origin/$BRANCH"

NEW_SHA="$(git rev-parse --short HEAD)"
PREV_SHA="$(grep -F ' | deploy | ' "$HISTORY_LOG" 2>/dev/null | tail -n1 | cut -d'|' -f3 || true)"
PREV_SHA="$(printf '%s' "$PREV_SHA" | tr -d ' ')"
PREV_SHA="${PREV_SHA:-none}"
echo "Deploying commit $NEW_SHA (previous version: $PREV_SHA)"

log "Building image paynless:$NEW_SHA"
PHASE="docker build"
IMAGE_TAG="$NEW_SHA" docker compose build
docker tag "paynless:$NEW_SHA" paynless:latest

log "Stopping app"
PHASE="stop"
docker compose stop "$SERVICE"

if [ -f "$DATA_DIR/paynless.db" ]; then
  BACKUP_FILE="paynless-$(date '+%Y%m%d-%H%M%S')-predeploy.db"
  log "Snapshotting database -> backup/$BACKUP_FILE"
  PHASE="backup"
  docker compose run --rm --no-deps "$SERVICE" bun run src/db/backup.ts "$BACKUP_FILE"
else
  log "No database at $DATA_DIR/paynless.db yet - skipping backup (first install)"
fi

log "Applying database migrations"
PHASE="migrate"
docker compose run --rm --no-deps "$SERVICE" bun run src/db/migrate.ts

log "Starting paynless:$NEW_SHA"
PHASE="start"
docker compose up -d --force-recreate

log "Health check ($HEALTH_URL)"
PHASE="health check"
healthy=false
for _ in $(seq 1 30); do
  if curl -fsS -o /dev/null "$HEALTH_URL"; then
    healthy=true
    break
  fi
  sleep 1
done
if [ "$healthy" != true ]; then
  echo "Health check failed after 30s."
  exit 1
fi

PHASE="record history"
history_write "deploy" "$NEW_SHA" "$PREV_SHA" "$BACKUP_FILE" "success"
SUCCESS=true

docker image prune -f >/dev/null 2>&1 || true

log "Done - deployed $NEW_SHA"
if [ -n "$BACKUP_FILE" ]; then
  echo "Database snapshot: $BACKUP_DIR/$BACKUP_FILE"
fi
