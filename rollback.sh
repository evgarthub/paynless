#!/usr/bin/env bash
# Paynless rollback script. Run on the Docker host (e.g. TrueNAS).
#
# Usage: ./rollback.sh [backup-file] [image-tag]
#
#   backup-file  DB snapshot in $DATA_DIR/backup/ (or an absolute path).
#                Default: the snapshot taken just before the last deploy.
#   image-tag    Tag of the paynless image to run (e.g. a git sha).
#                Default: the version that was live before that deploy.
#
# A rollback restores the database snapshot and the matching old image
# together, because snapshots are taken before migrations run - the snapshot
# therefore matches the old schema. The current database is snapshotted first
# (as *-prerollback.db), so nothing is lost and the rollback can be undone.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

# ---------------------------------------------------------------- config --
ENV_FILE="$REPO_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: $ENV_FILE not found."
  echo "Copy .env.example to .env and set at least DATA_DIR (see README.md)."
  exit 1
fi

DATA_DIR="$(grep '^DATA_DIR=' "$ENV_FILE" | tail -n1 | cut -d= -f2-)"
DATA_DIR="$(printf '%s' "$DATA_DIR" | sed 's/\r$//; s/^"//; s/"$//; s/^[[:space:]]*//; s/[[:space:]]*$//')"
DATA_DIR="${DATA_DIR:-$REPO_DIR/data}"

BACKUP_DIR="$DATA_DIR/backup"
HISTORY_LOG="$BACKUP_DIR/deploy-history.log"
HEALTH_URL="${HEALTH_URL:-http://localhost:3000/api/health}"
SERVICE="paynless"

command -v docker >/dev/null 2>&1 || { echo "ERROR: docker not found on PATH."; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "ERROR: docker compose plugin not available."; exit 1; }

# ------------------------------------------------------- resolve targets --
LAST_DEPLOY="$(grep -F ' | deploy | ' "$HISTORY_LOG" 2>/dev/null | tail -n1 || true)"

if [ -z "$LAST_DEPLOY" ] && [ $# -lt 2 ]; then
  echo "No deploy history at $HISTORY_LOG and no arguments given."
  echo "Usage: ./rollback.sh <backup-file> <image-tag>"
  echo "Available backups:"
  ls -1 "$BACKUP_DIR" 2>/dev/null || echo "  (none)"
  echo "Available images:"
  docker image ls paynless
  exit 1
fi

trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }

# History format: <timestamp> | <action> | <target> | <previous> | <backup> | <result>
BACKUP_ARG="${1:-$(trim "$(printf '%s' "$LAST_DEPLOY" | cut -d'|' -f5)")}"
IMAGE_TAG="${2:-$(trim "$(printf '%s' "$LAST_DEPLOY" | cut -d'|' -f4)")}"
ROLLING_BACK_FROM="$(trim "$(printf '%s' "$LAST_DEPLOY" | cut -d'|' -f3)")"

if [ -z "$IMAGE_TAG" ] || [ "$IMAGE_TAG" = "none" ]; then
  echo "No previous version recorded in deploy history."
  echo "Pass the image tag explicitly: ./rollback.sh $BACKUP_ARG <image-tag>"
  echo "Available images:"
  docker image ls paynless
  exit 1
fi

case "$BACKUP_ARG" in
  */*) BACKUP_PATH="$BACKUP_ARG" ;;
  *)   BACKUP_PATH="$BACKUP_DIR/$BACKUP_ARG" ;;
esac
BACKUP_NAME="$(basename "$BACKUP_PATH")"

if [ ! -f "$BACKUP_PATH" ]; then
  echo "ERROR: backup not found: $BACKUP_PATH"
  echo "Available backups:"
  ls -1 "$BACKUP_DIR" 2>/dev/null || echo "  (none)"
  exit 1
fi

if ! docker image inspect "paynless:$IMAGE_TAG" >/dev/null 2>&1; then
  echo "ERROR: image paynless:$IMAGE_TAG not found locally."
  echo "Available images:"
  docker image ls paynless
  exit 1
fi

echo "Rolling back:"
echo "  database: $BACKUP_NAME"
echo "  image:    paynless:$IMAGE_TAG (rolling away from ${ROLLING_BACK_FROM:-unknown})"

# --------------------------------------------------------------- helpers --
PHASE="init"
SUCCESS=false
SNAPSHOT_FILE=""

log() { printf '\n==> %s\n' "$1"; }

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
  printf '\n!! Rollback failed during phase: %s\n' "$PHASE"
  history_write "rollback" "$IMAGE_TAG" "${ROLLING_BACK_FROM:-unknown}" "$BACKUP_NAME" "failed"
  if [ -n "$SNAPSHOT_FILE" ]; then
    printf 'The pre-rollback state is preserved in %s\n' "$BACKUP_DIR/$SNAPSHOT_FILE"
  fi
  printf 'Backups: %s\n' "$BACKUP_DIR"
  exit "$code"
}
trap on_exit EXIT

# ------------------------------------------------------------- main flow --
log "Stopping app"
PHASE="stop"
docker compose stop "$SERVICE"

if [ -f "$DATA_DIR/paynless.db" ]; then
  SNAPSHOT_FILE="paynless-$(date '+%Y%m%d-%H%M%S')-prerollback.db"
  log "Snapshotting current database -> backup/$SNAPSHOT_FILE (keeps current state)"
  PHASE="pre-rollback snapshot"
  docker compose run --rm --no-deps "$SERVICE" bun run src/db/backup.ts "$SNAPSHOT_FILE"
fi

log "Restoring database from backup/$BACKUP_NAME"
PHASE="restore"
cp "$BACKUP_PATH" "$DATA_DIR/paynless.db"
rm -f "$DATA_DIR/paynless.db-wal" "$DATA_DIR/paynless.db-shm"

log "Starting paynless:$IMAGE_TAG"
PHASE="start"
docker tag "paynless:$IMAGE_TAG" paynless:latest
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
history_write "rollback" "$IMAGE_TAG" "${ROLLING_BACK_FROM:-unknown}" "$BACKUP_NAME" "success"
SUCCESS=true

log "Done - running paynless:$IMAGE_TAG with database from $BACKUP_NAME"
if [ -n "$SNAPSHOT_FILE" ]; then
  echo "Pre-rollback state saved in: $BACKUP_DIR/$SNAPSHOT_FILE"
fi
