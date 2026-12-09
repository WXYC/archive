#!/usr/bin/env bash
# Smoke-test the built Cloudflare Worker before it is deployed.
#
# `tsc`, lint, unit tests and `opennextjs-cloudflare build` can all pass on a
# Worker that crashes on its first request, because some failures only happen
# at request time inside workerd (see #150). This script starts the already
# built Worker with `wrangler dev` in local mode, requests `/`, and fails if the
# response is not 200 or the Worker log shows a runtime error.
#
# Prerequisite: `npx opennextjs-cloudflare build` has produced `.open-next/`.
# Needs no Cloudflare credentials and never touches the deployed Worker.
#
# Environment:
#   SMOKE_PORT     port for wrangler dev (default 8799)
#   SMOKE_TIMEOUT  seconds to wait for the Worker to answer (default 90)
#   SMOKE_LOG      wrangler log path (default .wrangler/smoke-worker.log)
set -euo pipefail

cd "$(dirname "$0")/.."

PORT="${SMOKE_PORT:-8799}"
TIMEOUT="${SMOKE_TIMEOUT:-90}"
LOG="${SMOKE_LOG:-.wrangler/smoke-worker.log}"
URL="http://127.0.0.1:${PORT}/"

log() { printf '[smoke] %s\n' "$*"; }

dump_log() {
  log "---- wrangler dev log (${LOG}) ----"
  cat "$LOG" || true
  log "---- end of wrangler dev log ----"
}

if [[ ! -f .open-next/worker.js ]]; then
  log "error: .open-next/worker.js not found; run 'npx opennextjs-cloudflare build' first"
  exit 1
fi

mkdir -p "$(dirname "$LOG")"
: >"$LOG"

# Keep wrangler non-interactive and away from Cloudflare's API.
export CI=true
export WRANGLER_SEND_METRICS=false
unset CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID

log "starting wrangler dev (local mode) on port ${PORT}, logging to ${LOG}"
npx wrangler dev --port "$PORT" --ip 127.0.0.1 --local --show-interactive-dev-session=false >"$LOG" 2>&1 &
SERVER_PID=$!

cleanup() {
  if kill -0 "$SERVER_PID" 2>/dev/null; then
    log "stopping wrangler dev (pid ${SERVER_PID})"
    # wrangler spawns workerd as a child; stop the children before the parent.
    pkill -TERM -P "$SERVER_PID" 2>/dev/null || true
    kill -TERM "$SERVER_PID" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$SERVER_PID" 2>/dev/null || break
      sleep 0.5
    done
    pkill -KILL -P "$SERVER_PID" 2>/dev/null || true
    kill -KILL "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

log "waiting up to ${TIMEOUT}s for ${URL}"
STATUS=""
deadline=$((SECONDS + TIMEOUT))
while ((SECONDS < deadline)); do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    log "error: wrangler dev exited before the Worker answered"
    dump_log
    exit 1
  fi
  # Any HTTP status (even 500) means the Worker is up; 000 means not yet listening.
  STATUS="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "$URL" || true)"
  if [[ -n "$STATUS" && "$STATUS" != "000" ]]; then
    break
  fi
  sleep 1
done

if [[ -z "$STATUS" || "$STATUS" == "000" ]]; then
  log "error: the Worker did not answer within ${TIMEOUT}s"
  dump_log
  exit 1
fi

# The readiness poll may have hit a cold Worker; request once more so the
# status reflects a settled Worker, and keep the body for the failure report.
BODY_FILE="$(dirname "$LOG")/smoke-worker-body.html"
STATUS="$(curl -s -o "$BODY_FILE" -w '%{http_code}' --max-time 30 "$URL" || true)"
log "GET / -> HTTP ${STATUS}"

# Let the Worker flush any log lines from the requests.
sleep 2

# Runtime errors in the Worker log. Wrangler colors its output, so strip ANSI
# escapes before matching. Build-time esbuild warnings such as
# 'Duplicate key "options"' are warnings, not errors, and are not matched.
ERROR_PATTERN='✘ \[ERROR\]|⨯|Error:|Uncaught|not supported'
ERRORS="$(sed $'s/\x1b\\[[0-9;]*m//g' "$LOG" | grep -E "$ERROR_PATTERN" | grep -v 'Duplicate key "options"' || true)"

failed=0
if [[ "$STATUS" != "200" ]]; then
  log "error: expected HTTP 200 from /, got ${STATUS}"
  failed=1
fi
if [[ -n "$ERRORS" ]]; then
  log "error: runtime errors in the Worker log:"
  printf '%s\n' "$ERRORS"
  failed=1
fi

if ((failed)); then
  dump_log
  exit 1
fi

log "ok: / returned 200 and the Worker log shows no runtime errors"
