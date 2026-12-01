#!/usr/bin/env bash
# Daily backup of the authoritative data (handoff §19): the PostgreSQL app
# database + guacamole_db, and the challenge-attachments volume. Guest disk
# state (writable disks) is deliberately NOT backed up: per the owner's
# policy, guest-state loss falls back to the pinned template (labs/services.py
# notifies users). Pinned VM templates are also NOT backed up here (owner
# decision 2026-12-01): multi-gigabyte image tars filled the controller disk
# and took the database down — templates are launch content re-creatable
# from the build flow, and their distribution copies live on the workhorses.
#
# Owner policy (2026-11-15): LOCAL-ONLY destination for now, daily run,
# 14-day retention, log-file-only alerting (this script logs loudly and
# exits nonzero on failure). Restore: backup/restore.sh; the restore drill
# that satisfies validation gate §22.39 ("backups can actually be
# restored") is backup/restore-drill.sh. Runbook: backup/BACKUPS.md.

set -euo pipefail

cd "$(dirname "$0")/.."

# Configuration: defaults live in .env; real environment overrides.
if [[ -f .env ]]; then
  set -a; source .env; set +a
fi
BACKUP_DIR="${BACKUP_DIR:-./backups}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
BACKUP_LOG="$BACKUP_DIR/backup.log"
# Disk-space protection (owner decision 2026-12-01, after the 2026-11-25
# outage): the script must NEVER be able to fill the disk that the
# database lives on. Pre-flight refuses to run unless the backup
# filesystem has the floor free PLUS the estimated backup size with
# margin; each artifact write re-checks and aborts mid-run rather than
# risking a full disk.
BACKUP_MIN_FREE_MB="${BACKUP_MIN_FREE_MB:-5120}"
# Reserved for the future off-machine copy (owner deferred the decision):
# when nonempty, the backup tree is mirrored there with rsync -a --delete.
BACKUP_REMOTE_DEST="${BACKUP_REMOTE_DEST:-}"

stamp="$(date +%Y-%m-%d_%H%M%S)"
mkdir -p "$BACKUP_DIR"
exec > >(tee -a "$BACKUP_LOG") 2>&1

log()  { echo "==> [$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
fail() { log "FATAL: $*"; exit 1; }

# §23 owner decision (2026-11-14): operational warnings go through the
# on-platform notification system. On any nonzero exit, try to leave an
# admin notification; when the stack itself is down, the log is all there is.
alert_failure() {
  status=$?
  [[ $status -eq 0 ]] && return 0
  log "Attempting on-platform admin notification for the failure"
  docker compose exec -T app python manage.py notify_admins \
    "Nightly backup FAILED (exit $status). Details in backups/backup.log on the controller." \
    >/dev/null 2>&1 || log "(on-platform notification could not be delivered — stack down? check the log on the host)"
  exit $status
}
trap alert_failure EXIT

[[ -f compose.yaml ]] || fail "compose.yaml not found (run from the repo root)"
docker compose ps --status running >/dev/null 2>&1 \
  || fail "docker compose stack is not running (docker compose up -d db first)"

PGUSER="${POSTGRES_USER:-ctf}"
APP_DB="${POSTGRES_DB:-ctf}"

# --- 0. Disk-space protection --------------------------------------------------
free_mb() { df -Pm "$BACKUP_DIR" | awk 'NR==2 {print $4}'; }
check_free() {
  local need_mb="$1" what="$2"
  local have
  have=$(free_mb)
  if (( have < need_mb )); then
    fail "Only ${have}MB free on the backup filesystem — ${what} needs ${need_mb}MB. \
Free space (or raise retention pruning / adjust BACKUP_MIN_FREE_MB); \
refusing to risk the database's disk."
  fi
  log "Disk check ok: ${have}MB free (need ${need_mb}MB for ${what})"
}

log "Pre-flight disk checks (floor ${BACKUP_MIN_FREE_MB}MB)"
check_free "$BACKUP_MIN_FREE_MB" "the pre-flight floor"

# Resolve the attachments volume up front (needed by the estimate).
APP_CID="$(docker compose ps -q app)"
ATTACH_VOL="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/private_attachments"}}{{.Name}}{{end}}{{end}}' "$APP_CID")"
[[ -n "$ATTACH_VOL" ]] || fail "attachments volume not mounted on the app container"

# Estimate the run's worst-case footprint: uncompressed source sizes with
# a 2x margin (pg_dump -Fc actually compresses well below source size).
DB_SOURCE_MB="$(docker compose exec -T db psql -U "$PGUSER" -tAc \
  "SELECT (pg_database_size('${APP_DB}') + pg_database_size('guacamole_db')) / 1048576")"
ATTACH_MB="$(docker run --rm -v "$ATTACH_VOL":/src:ro alpine du -sm /src | awk '{print $1}')"
ESTIMATE_MB=$(( (DB_SOURCE_MB + ATTACH_MB) * 2 + BACKUP_MIN_FREE_MB ))
check_free "$ESTIMATE_MB" "the estimated backup (db ${DB_SOURCE_MB}MB + attachments ${ATTACH_MB}MB, 2x margin + floor)"

# --- 1. Application database ------------------------------------------------
log "Dumping app database '$APP_DB'"
check_free "$BACKUP_MIN_FREE_MB" "the app database dump"
docker compose exec -T db pg_dump -U "$PGUSER" -d "$APP_DB" -Fc \
  > "$BACKUP_DIR/db-$APP_DB-$stamp.dump"
APP_DUMP="$BACKUP_DIR/db-$APP_DB-$stamp.dump"
[[ -s "$APP_DUMP" ]] || fail "app database dump is empty"
docker compose exec -i db sh -c 'pg_restore --list' < "$APP_DUMP" >/dev/null \
  || fail "app database dump failed pg_restore --list sanity check"

# --- 2. guacamole_db ----------------------------------------------------------
# Grants are re-issuable via the signed-JSON extension, but guacamole_db
# stores the connection records the grants point at; dump it so a restore
# needs no re-registration dance. The app DB user is the cluster superuser.
log "Dumping guacamole_db"
check_free "$BACKUP_MIN_FREE_MB" "the guacamole_db dump"
docker compose exec -T db pg_dump -U "$PGUSER" -d guacamole_db -Fc \
  > "$BACKUP_DIR/db-guacamole_db-$stamp.dump"
GUAC_DUMP="$BACKUP_DIR/db-guacamole_db-$stamp.dump"
[[ -s "$GUAC_DUMP" ]] || fail "guacamole_db dump is empty"

# --- 3. Attachments volume ----------------------------------------------------
log "Tarring attachments volume '$ATTACH_VOL'"
check_free "$BACKUP_MIN_FREE_MB" "the attachments tar"
docker run --rm -v "$ATTACH_VOL":/src:ro -v "$(cd "$BACKUP_DIR" && pwd)":/dst \
  alpine tar czf "/dst/attachments-$stamp.tar.gz" -C /src .
[[ -s "$BACKUP_DIR/attachments-$stamp.tar.gz" ]] || fail "attachments tar is empty"

# --- 3b. Pinned VM templates: deliberately NOT backed up ---------------------
# Owner decision (2026-12-01): template tars (multi-gigabyte per run) filled
# the controller disk and crashed the database on 2026-11-25. Templates are
# launch content: re-creatable via the build flow, and every workhorse holds
# its own verified distribution copy (template-verify against the recorded
# sha256). If you need a template off-box, copy it from a workhorse by hand.

# --- 4. Retention ------------------------------------------------------------
# Keep the newest $BACKUP_RETENTION_DAYS sets: prune per family (app db,
# guacamole_db, attachments) by count so one backup run never starves the
# other families of their full window.
prune_family() {
  local pattern="$1" keep="$2"
  ls -1t "$BACKUP_DIR"/$pattern 2>/dev/null | tail -n +$((keep + 1)) | xargs -r rm -f --
}
prune_family "db-$APP_DB-*.dump" "$BACKUP_RETENTION_DAYS"
prune_family "db-guacamole_db-*.dump" "$BACKUP_RETENTION_DAYS"
prune_family "attachments-*.tar.gz" "$BACKUP_RETENTION_DAYS"
log "Retention: keeping the last $BACKUP_RETENTION_DAYS of each family"

# --- 5. Reserved off-machine hook (owner deferred) ------------------------------
if [[ -n "$BACKUP_REMOTE_DEST" ]]; then
  log "Mirroring backup tree to $BACKUP_REMOTE_DEST"
  rsync -a --delete "$BACKUP_DIR/" "$BACKUP_REMOTE_DEST/"
else
  log "Off-machine copy: none configured (BACKUP_REMOTE_DEST empty) — local-only policy"
fi

log "Summary (this run):"
check_free "$BACKUP_MIN_FREE_MB" "the post-run floor"
ls -lh "$APP_DUMP" "$GUAC_DUMP" "$BACKUP_DIR/attachments-$stamp.tar.gz" | sed 's/^/    /'
log "BACKUP OK"
