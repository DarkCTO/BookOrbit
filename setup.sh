#!/usr/bin/env bash
#
# BookOrbit — full teardown + rebuild
#
# Completely tears down the stack (containers + Postgres data), regenerates the
# DB from scratch, re-runs the headless setup (admin, library, dock), rescans
# the library from the books drive, and verifies the app is reachable.
#
# Usage:  ./setup.sh            # interactive-ish, prints prompts, 30s default waits
#         ADMIN_USER=admin \
#         ADMIN_PASSWORD=... \
#         ./setup.sh
#
# Safe to re-run at any time (idempotent: it always tears down first).
set -euo pipefail

# ---------------------------------------------------------------------------
# Config (override via environment)
# ---------------------------------------------------------------------------
PROJECT_DIR="${PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
APP_CONTAINER="bookorbit-app"
DB_CONTAINER="bookorbit-db"
BASE_URL="${BASE_URL:-http://127.0.0.1:3000/api/v1}"

ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_NAME="${ADMIN_NAME:-Admin}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@example.com}"
# Password: use ADMIN_PASSWORD if given, otherwise generate a random one once
# (so the same value is used by setup and reported at the end).
if [ -z "${ADMIN_PASSWORD:-}" ]; then
  ADMIN_PASSWORD="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-20)"
  GENERATED_PASSWORD=1
else
  GENERATED_PASSWORD=0
fi

LIBRARY_NAME="${LIBRARY_NAME:-Books A}"
LIBRARY_FOLDER="${LIBRARY_FOLDER:-/books}"
ORG_MODE="${ORG_MODE:-book_per_folder}"
SCAN_CRON="${SCAN_CRON:-0 4 * * *}"

HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-120}"   # seconds to wait for both containers healthy
SCAN_TIMEOUT="${SCAN_TIMEOUT:-180}"       # seconds to wait for the initial scan

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { printf '\033[1;36m[bookorbit-setup]\033[0m %s\n' "$*"; }
step() { printf '\033[1;33m[bookorbit-setup]\033[0m \033[1m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m[bookorbit-setup]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[bookorbit-setup]\033[0m %s\n' "$*" >&2; }

json() { python3 -c "import sys,json; print(json.load(sys.stdin).get('$1',''))"; }

api() { # api METHOD PATH [BODY]
  local method="$1" path="$2" body="${3:-}"
  local args=(-s -X "$method" "$BASE_URL$path" -H "Authorization: Bearer $TOKEN")
  [ -n "$body" ] && args+=(-H "Content-Type: application/json" -d "$body")
  curl -s "${args[@]}"
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
cd "$PROJECT_DIR"
[ -f docker-compose.yml ] || { fail "docker-compose.yml not found in $PROJECT_DIR"; exit 1; }
[ -f .env ] || { fail ".env not found in $PROJECT_DIR"; exit 1; }

BOOT_TOKEN=$(grep '^SETUP_BOOTSTRAP_TOKEN=' .env | cut -d= -f2)
[ -n "$BOOT_TOKEN" ] || { fail "SETUP_BOOTSTRAP_TOKEN missing from .env"; exit 1; }

command -v docker >/dev/null || { fail "docker not found"; exit 1; }

# ---------------------------------------------------------------------------
# 1. TEARDOWN — stop containers, wipe Postgres data
# ---------------------------------------------------------------------------
step "1/6  Teardown"

if docker ps -a --format '{{.Names}}' | grep -q "$APP_CONTAINER"; then
  log "removing $APP_CONTAINER"
  docker rm -f "$APP_CONTAINER" >/dev/null 2>&1 || true
fi
if docker ps -a --format '{{.Names}}' | grep -q "$DB_CONTAINER"; then
  log "removing $DB_CONTAINER"
  docker rm -f "$DB_CONTAINER" >/dev/null 2>&1 || true
fi

# Wipe pgdata. It's owned by uid 999 (postgres) and may resist the host user,
# so remove it through a root container.
if [ -d "$PROJECT_DIR/data/postgres/pgdata" ]; then
  log "wiping Postgres data (data/postgres/pgdata)"
  docker run --rm -v "$PROJECT_DIR/data/postgres:/data" alpine \
    sh -c 'rm -rf /data/pgdata && echo "  pgdata removed"' >/dev/null 2>&1 \
    || fail "could not wipe pgdata"
fi
mkdir -p "$PROJECT_DIR/data/app" "$PROJECT_DIR/data/postgres"
ok "data dirs ready"

# ---------------------------------------------------------------------------
# 2. START STACK
# ---------------------------------------------------------------------------
step "2/6  Start stack"

docker compose up -d 2>&1 | sed 's/^/  /'

log "waiting for containers to become healthy"
elapsed=0
while [ "$elapsed" -lt "$HEALTH_TIMEOUT" ]; do
  app=$(docker inspect "$APP_CONTAINER" --format '{{.State.Health.Status}}' 2>/dev/null || echo "?")
  db=$(docker inspect "$DB_CONTAINER" --format '{{.State.Health.Status}}' 2>/dev/null || echo "?")
  if [ "$app" = "healthy" ] && [ "$db" = "healthy" ]; then
    ok "app: healthy | db: healthy"
    break
  fi
  sleep 3
  elapsed=$((elapsed + 3))
done
[ "${app:-?}" = "healthy" ] || { fail "app not healthy after ${HEALTH_TIMEOUT}s (status: $app)"; }
[ "${db:-?}" = "healthy" ]  || { fail "db not healthy after ${HEALTH_TIMEOUT}s (status: $db)"; }

# ---------------------------------------------------------------------------
# 3. HEADLESS SETUP — admin account
# ---------------------------------------------------------------------------
step "3/6  Setup: admin account"

log "checking setup status"
SETUP_STATUS=$(curl -s "$BASE_URL/auth/setup-status")
echo "  $SETUP_STATUS"

log "POST /auth/setup"
SETUP=$(curl -s -X POST "$BASE_URL/auth/setup" \
  -H "Content-Type: application/json" \
  -H "x-setup-token: $BOOT_TOKEN" \
  -d "{\"username\":\"$ADMIN_USER\",\"name\":\"$ADMIN_NAME\",\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}")
TOKEN=$(echo "$SETUP" | json accessToken)
if [ -z "$TOKEN" ]; then
  fail "setup did not return a token (already set up? re-running with fresh DB is fine)"
  echo "  response: $SETUP" | head -c 400; echo
  # fall back to login
  log "falling back to POST /auth/login"
  TOKEN=$(curl -s -X POST "$BASE_URL/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"username\":\"$ADMIN_USER\",\"password\":\"$ADMIN_PASSWORD\"}" | json accessToken)
  [ -n "$TOKEN" ] && ok "login token obtained" || { fail "no token — aborting"; exit 1; }
fi
ok "admin '$ADMIN_USER' ready (token len: ${#TOKEN})"

# ---------------------------------------------------------------------------
# 4. LIBRARY
# ---------------------------------------------------------------------------
step "4/6  Library: $LIBRARY_NAME"

log "POST /libraries"
LIB=$(api POST /libraries "{\"name\":\"$LIBRARY_NAME\",\"icon\":\"books\",\"folders\":[\"$LIBRARY_FOLDER\"],\"organizationMode\":\"$ORG_MODE\",\"autoScanCronExpression\":\"$SCAN_CRON\",\"readOnly\":false,\"watch\":false}")
LIB_ID=$(echo "$LIB" | json id)
LIB_MODE=$(echo "$LIB" | json organizationMode)
LIB_FOLDER=$(echo "$LIB" | python3 -c "import sys,json; d=json.load(sys.stdin); print(','.join(f['path'] for f in d.get('folders',[])))" 2>/dev/null || echo "?")
if [ -z "$LIB_ID" ]; then
  fail "library creation failed"
  echo "  response: $LIB" | head -c 400; echo
  exit 1
fi
ok "library id=$LIB_ID | mode=$LIB_MODE | folders=$LIB_FOLDER"

# ---------------------------------------------------------------------------
# 5. BOOK DOCK (enable library dock)
# ---------------------------------------------------------------------------
step "5/6  Book Dock"

log "PUT /book-dock/docks/$LIB_ID"
DOCK=$(api PUT "/book-dock/docks/$LIB_ID" '{"enabled": true}')
DOCK_FOLDER=$(echo "$DOCK" | python3 -c "import sys,json; print(json.load(sys.stdin)['dock']['folderName'])" 2>/dev/null || echo "?")
DOCK_ENABLED=$(echo "$DOCK" | python3 -c "import sys,json; print(json.load(sys.stdin)['dock']['enabled'])" 2>/dev/null || echo "?")
ok "dock folder: $DOCK_FOLDER | enabled: $DOCK_ENABLED"

DOCK_DIR="$PROJECT_DIR/data/app/book-dock/_libraries/$LIBRARY_NAME"
[ -d "$DOCK_DIR" ] && ok "dock drop folder exists on host" || log "dock drop folder not on host yet (created on first drop/upload)"

# ---------------------------------------------------------------------------
# 6. SCAN + VERIFY
# ---------------------------------------------------------------------------
step "6/6  Scan + verify"

log "triggering initial scan (POST /scanner/libraries/$LIB_ID/scan)"
api POST "/scanner/libraries/$LIB_ID/scan" >/dev/null || true

log "waiting for scan to complete"
scan_elapsed=0
while [ "$scan_elapsed" -lt "$SCAN_TIMEOUT" ]; do
  STATUS=$(api GET "/scanner/libraries/$LIB_ID/scan-history" | python3 -c "
import sys, json
s = json.load(sys.stdin)
if s:
    print(s[0].get('status',''))
else:
    print('empty')
" 2>/dev/null || echo "?")
  case "$STATUS" in
    completed|failed) break ;;
  esac
  sleep 3
  scan_elapsed=$((scan_elapsed + 3))
done
SCAN=$(api GET "/scanner/libraries/$LIB_ID/scan-history" | python3 -c "
import sys, json
s = json.load(sys.stdin)
s = s[0] if s else {}
print(f\"status={s.get('status','?')} added={s.get('addedCount','?')} updated={s.get('updatedCount','?')}\")
" 2>/dev/null || echo "?")
ok "scan: $SCAN"

log "books in library"
api POST "/libraries/$LIB_ID/books" '{"page":1,"pageSize":50}' | python3 -c "
import sys, json
d = json.load(sys.stdin)
items = d if isinstance(d, list) else d.get('books', d.get('items', d.get('data', [])))
print(f'  count: {len(items)}')
for b in items:
    t = b.get('title') or b.get('name') or '?'
    print('   -', str(t)[:70])
" 2>/dev/null

# reachability
log "reachability"
LAN=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${APP_PORT:-3000}/" || echo "000")
echo "  App  http://127.0.0.1:${APP_PORT:-3000}/ -> $LAN"
if [ -n "${TAILSCALE_URL:-}" ]; then
  TS=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "$TAILSCALE_URL/" || echo "000")
  echo "  TS   $TAILSCALE_URL -> $TS"
fi

echo
if [ "$GENERATED_PASSWORD" = "1" ]; then
  ok "DONE — BookOrbit rebuilt"
  printf '\n  Login:  %s\n  Password: %s  (randomly generated — save it!)\n\n' "$ADMIN_USER" "$ADMIN_PASSWORD"
else
  ok "DONE — BookOrbit rebuilt"
  printf '\n  Login:  %s\n  Password: %s  (from ADMIN_PASSWORD)\n\n' "$ADMIN_USER" "$ADMIN_PASSWORD"
fi
docker ps --format '  {{.Names}}\t{{.Status}}' | grep bookorbit || true