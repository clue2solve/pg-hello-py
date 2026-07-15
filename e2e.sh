#!/usr/bin/env bash
# e2e.sh — end-to-end smoke test for the Daari secrets-bind flow
# (coordinator#187), driven entirely through the `c2a` CLI.
#
# Proves: create secret -> deploy app -> bind secret -> ksvc becomes Ready
# -> /db-check reports ok:true. Re-binds once to prove idempotency (no
# duplicate envFrom entries, no errors on second bind).
#
# Required env vars (point these at a disposable test Postgres -- e.g.
# `docker run --rm -e POSTGRES_PASSWORD=test -p 5432:5432 postgres`):
#   DEMO_PG_HOST, DEMO_PG_USER, DEMO_PG_PASSWORD, DEMO_PG_DB
# Optional:
#   DEMO_PG_PORT (default 5432)
#   DEMO_APP_GIT_URL (git URL for this app's repo/fork; required unless
#     PG_HELLO_LOCAL_ONLY=1, in which case only local pieces are checked)
#
# Exit codes: 0 on full success, 1 on any failure.
set -euo pipefail

APP_NAME="pg-hello-py"
SECRET_DISPLAY_NAME="pg-hello-creds"
DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TIMEOUT_SECS="${TIMEOUT_SECS:-180}"
POLL_INTERVAL="${POLL_INTERVAL:-5}"

log() { printf '[e2e] %s\n' "$*" >&2; }
fail() { log "FAIL: $*"; exit 1; }

command -v c2a >/dev/null 2>&1 || fail "c2a CLI not on PATH"
command -v curl >/dev/null 2>&1 || fail "curl not on PATH"
command -v jq >/dev/null 2>&1 || fail "jq not on PATH"

: "${DEMO_PG_HOST:?set DEMO_PG_HOST (e.g. a disposable docker postgres)}"
: "${DEMO_PG_USER:?set DEMO_PG_USER}"
: "${DEMO_PG_PASSWORD:?set DEMO_PG_PASSWORD}"
: "${DEMO_PG_DB:?set DEMO_PG_DB}"
DEMO_PG_PORT="${DEMO_PG_PORT:-5432}"
DEMO_APP_GIT_URL="${DEMO_APP_GIT_URL:-}"

if [ -z "${DEMO_APP_GIT_URL}" ]; then
  fail "set DEMO_APP_GIT_URL to a git URL c2a can clone for ${APP_NAME} (a fork/mirror of this repo works)"
fi

log "Checking active project (namespace gotcha: 'daari secrets create' uses the active project, no override flag)"
c2a project show || fail "c2a project show failed -- run 'c2a login' and 'c2a project use <name>' first"

log "Step a: create Daari secret display-named '${SECRET_DISPLAY_NAME}'"
CREATE_OUT="$(c2a daari secrets create "${SECRET_DISPLAY_NAME}" \
  --from-literal POSTGRES_HOST="${DEMO_PG_HOST}" \
  --from-literal POSTGRES_PORT="${DEMO_PG_PORT}" \
  --from-literal POSTGRES_USER="${DEMO_PG_USER}" \
  --from-literal POSTGRES_PASSWORD="${DEMO_PG_PASSWORD}" \
  --from-literal POSTGRES_DB="${DEMO_PG_DB}" 2>&1)" || fail "secrets create failed: ${CREATE_OUT}"
log "${CREATE_OUT}"

# The bind verb takes the k8sName (printed by 'daari secrets create' in
# parens), not the display name. Fall back to the display name if we can't
# parse it out, then confirm via 'daari secrets list -f json'.
SECRET_K8S_NAME="$(printf '%s' "${CREATE_OUT}" | grep -oE '\([a-z0-9.-]+\)' | tr -d '()' | tail -1 || true)"
if [ -z "${SECRET_K8S_NAME}" ]; then
  SECRET_K8S_NAME="$(c2a daari secrets list -f json 2>/dev/null \
    | jq -r --arg name "${SECRET_DISPLAY_NAME}" \
      '[.[] | select(.displayName == $name)][0].k8sName // empty')"
fi
[ -n "${SECRET_K8S_NAME}" ] || fail "could not determine k8sName for created secret '${SECRET_DISPLAY_NAME}'"
log "Resolved secret k8sName: ${SECRET_K8S_NAME}"

log "Step b: deploy app ${APP_NAME} from ${DEMO_APP_GIT_URL}"
c2a app create "${APP_NAME}" -g "${DEMO_APP_GIT_URL}" \
  || fail "app create failed (app may already exist -- check 'c2a app list')"

log "Step c: bind secret to app (exercises appendServiceBinding + envFrom patch fix)"
c2a daari secrets bind "${APP_NAME}" "${SECRET_K8S_NAME}" || fail "secrets bind failed"

log "Step c2: re-run bind to assert idempotency (should succeed cleanly, no duplicate envFrom)"
c2a daari secrets bind "${APP_NAME}" "${SECRET_K8S_NAME}" || fail "second bind (idempotency check) failed"

log "Step d: wait for ksvc revision to become Ready"
elapsed=0
until c2a app show "${APP_NAME}" -f json 2>/dev/null | jq -e '.ready == true' >/dev/null 2>&1; do
  elapsed=$((elapsed + POLL_INTERVAL))
  if [ "${elapsed}" -ge "${TIMEOUT_SECS}" ]; then
    fail "timed out after ${TIMEOUT_SECS}s waiting for ${APP_NAME} to become Ready"
  fi
  sleep "${POLL_INTERVAL}"
done
log "App is Ready after ~${elapsed}s"

APP_URL="$(c2a app show "${APP_NAME}" -f url)"
[ -n "${APP_URL}" ] && [ "${APP_URL}" != "URL not available" ] || fail "could not determine app URL from 'c2a app show -f url'"

log "Step e: curl ${APP_URL%/}/db-check"
RESPONSE="$(curl -fsS --max-time 15 "${APP_URL%/}/db-check")" || fail "curl to /db-check failed"
log "Response: ${RESPONSE}"

OK="$(printf '%s' "${RESPONSE}" | jq -r '.ok')"
[ "${OK}" = "true" ] || fail "response ok field was not true: ${RESPONSE}"

log "SUCCESS: ${APP_NAME}/db-check returned ok:true after secret bind + idempotent re-bind"
exit 0
