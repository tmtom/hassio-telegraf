#!/usr/bin/env bash
#
# /run.sh — Home Assistant app entrypoint wrapper for Telegraf.
#
# Responsibilities (in order):
#   1. Read the Supervisor options from /data/options.json (jq).
#   2. On first start, seed /config/telegraf.conf from the template (never
#      overwrite) and create /config/telegraf.conf.d/; log the config
#      fingerprint (bytes + md5) for "who overwrote my config?" forensics.
#   3. MQTT auto-wiring: GET http://supervisor/services/mqtt (mqtt:want) ->
#      export TELEGRAF_MQTT_{HOST,PORT,USERNAME,PASSWORD} (raw values — env
#      substitution happens at the TOML value level). Explicitly set mqtt_*
#      options override the discovery; empty credentials are warned about,
#      never silent (they surface later as "not Authorized"). ALWAYS export
#      all four (empty is fine) — strict env handling since Telegraf 1.38
#      makes an undefined ${VAR} a startup error.
#   4. Startup summary: telegraf version, config path + fingerprint, MQTT
#      target (host:port, user or 'anonymous', source: api/manual/none).
#   5. Run the agent in a resilience loop (retry after fatal errors; clean
#      stop forwarding) — see section 5 in the script.
#
set -eu

OPTIONS_FILE="${OPTIONS_FILE:-/data/options.json}"
CONFIG_DIR="${CONFIG_DIR:-/config}"
CONFIG_FILE="${CONFIG_DIR}/telegraf.conf"
CONFIG_DROPIN_DIR="${CONFIG_DIR}/telegraf.conf.d"
SEED_FILE="${SEED_FILE:-/usr/src/templates/telegraf.conf.seed}"

log() { printf '[run.sh] %s\n' "$*"; }
warn() { printf '[run.sh] WARNING: %s\n' "$*" >&2; }

# opt <key> <default> — print the option value; booleans print as true/false.
opt() {
  jq -r --arg key "$1" --arg default "$2" '
    if has($key) and .[$key] != null
    then (if (.[$key] | type) == "boolean" then (if .[$key] then "true" else "false" end)
          else (.[$key] | tostring) end)
    else $default end
  ' "${OPTIONS_FILE}" 2>/dev/null || printf '%s' "$2"
}

#-----------------------------------------------------------------------------
# 1. Options.
#-----------------------------------------------------------------------------
MQTT_AUTOMATIC="$(opt mqtt_automatic true)"

#-----------------------------------------------------------------------------
# 2. First-start seeding + config fingerprint.
#-----------------------------------------------------------------------------
mkdir -p "${CONFIG_DROPIN_DIR}"

if [ -f "${CONFIG_FILE}" ]; then
  log "Config present: ${CONFIG_FILE} ($(wc -c < "${CONFIG_FILE}" | tr -d ' ') bytes, md5 $(md5sum "${CONFIG_FILE}" | cut -c1-8))"
else
  log "No config found: seeding ${CONFIG_FILE} from the template (this happens once; the file is yours afterwards)"
  cp "${SEED_FILE}" "${CONFIG_FILE}"
  log "Config seeded: ${CONFIG_FILE} ($(wc -c < "${CONFIG_FILE}" | tr -d ' ') bytes, md5 $(md5sum "${CONFIG_FILE}" | cut -c1-8))"
fi

# The upstream entrypoint drops to the non-root 'telegraf' user: give it the
# config folder so outputs (e.g. outputs.file) can write there. Root-capable
# editors (Samba, File editor, VS Code) keep working regardless of ownership.
chown -R telegraf:telegraf "${CONFIG_DIR}"

#-----------------------------------------------------------------------------
# 3. MQTT connection: Supervisor services API first (mqtt:want), then the
#    manual mqtt_* options — an explicitly set option always wins (explicit
#    intent beats discovery). Always all four exported.
#-----------------------------------------------------------------------------
MQTT_HOST=""
MQTT_PORT=""
MQTT_USER=""
MQTT_PASS=""
MQTT_SOURCE="none"

# GET /services/mqtt answers {"result":"ok","data":{...}} with the service
# fields flat in "data" (supervisor/api/services.py get_service). Be liberal:
# accept a LIST of services as well and pick the first entry with a host.
MQTT_SVC='(if (.data | type) == "array" then (.data // []) else [(.data // {})] end)
  | map(select(type == "object" and ((.host // "") != ""))) | first // {}'

mqtt_svc_field() {  # <json-file> <field> — empty on any parse problem
  jq -r "${MQTT_SVC} | .${2} // empty" "$1" 2>/dev/null || true
}

if [ "${MQTT_AUTOMATIC}" = "true" ] && [ -n "${SUPERVISOR_TOKEN:-}" ]; then
  HTTP_CODE="$(curl -s -m 10 -w '%{http_code}' \
       -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" \
       "http://supervisor/services/mqtt" -o /tmp/mqtt-service.json 2>/dev/null)" || HTTP_CODE="000"
  if [ "${HTTP_CODE}" = "200" ]; then
    MQTT_HOST="$(mqtt_svc_field /tmp/mqtt-service.json host)"
    MQTT_PORT="$(mqtt_svc_field /tmp/mqtt-service.json port)"
    MQTT_USER="$(mqtt_svc_field /tmp/mqtt-service.json username)"
    MQTT_PASS="$(mqtt_svc_field /tmp/mqtt-service.json password)"
    if [ -n "${MQTT_HOST}" ]; then
      MQTT_SOURCE="api"
      log "MQTT broker discovered via Supervisor services API (${MQTT_HOST}:${MQTT_PORT:-1883})"
    else
      warn "Supervisor MQTT service returned no entry with a host — using manual mqtt_* options"
    fi
  else
    API_MSG="$(jq -r '.message // empty' /tmp/mqtt-service.json 2>/dev/null || true)"
    warn "Supervisor MQTT service call failed (HTTP ${HTTP_CODE}${API_MSG:+: ${API_MSG}}) — using manual mqtt_* options"
    warn "Known case: 'Service not enabled' while a broker app IS running = the Supervisor services registry is out of sync (supervisor issue #7212); restarting the broker app or the Supervisor clears it."
  fi
elif [ "${MQTT_AUTOMATIC}" = "true" ]; then
  log "MQTT: automatic discovery requested but no Supervisor token — using manual mqtt_* options"
fi

# Manual options: mqtt_host set = fully manual (all four from the options);
# otherwise set user/password override the discovered ones and the rest keeps
# the discovered values.
MANUAL_HOST="$(opt mqtt_host '')"
MANUAL_USER="$(opt mqtt_user '')"
MANUAL_PASS="$(opt mqtt_password '')"
if [ -n "${MANUAL_HOST}" ]; then
  MQTT_HOST="${MANUAL_HOST}"
  MQTT_PORT="$(opt mqtt_port 1883)"
  MQTT_USER="${MANUAL_USER}"
  MQTT_PASS="${MANUAL_PASS}"
  MQTT_SOURCE="manual"
  [ "${MQTT_AUTOMATIC}" = "true" ] && log "Manual mqtt_host set — overriding the Supervisor discovery"
else
  if [ -n "${MANUAL_USER}" ] || [ -n "${MANUAL_PASS}" ]; then
    [ -n "${MANUAL_USER}" ] && MQTT_USER="${MANUAL_USER}"
    [ -n "${MANUAL_PASS}" ] && MQTT_PASS="${MANUAL_PASS}"
    MQTT_SOURCE="${MQTT_SOURCE}+options"
  fi
  [ -z "${MQTT_PORT}" ] && MQTT_PORT="1883"
fi

# ALWAYS export all four (empty ok) — Telegraf >= 1.38 fails on undefined
# ${VAR}. Defaults live in the seed's ${VAR:-default} forms — keep the same
# defaults here so log output reflects what the seed really connects to.
# NOTE: values are exported RAW — Telegraf substitutes env vars at the TOML
# value level (verified with passwords containing " and \; TOML-escaping them
# produces a wrong literal password and breaks MQTT auth).
EFF_HOST="${MQTT_HOST:-core-mosquitto}"
EFF_PORT="${MQTT_PORT:-1883}"
EFF_USER="${MQTT_USER:-}"
EFF_PASS="${MQTT_PASS:-}"
export TELEGRAF_MQTT_HOST="${EFF_HOST}"
export TELEGRAF_MQTT_PORT="${EFF_PORT}"
export TELEGRAF_MQTT_USERNAME="${EFF_USER}"
export TELEGRAF_MQTT_PASSWORD="${EFF_PASS}"

# Never let empty credentials slip through silently: an anonymous connect to a
# broker that requires auth dies at startup with "not Authorized" — and one
# failing input takes the whole agent with it.
if [ -z "${EFF_USER}" ] && [ -z "${EFF_PASS}" ]; then
  warn "No MQTT credentials resolved — ${EFF_HOST}:${EFF_PORT} will be connected to anonymously."
  warn "If the broker requires auth, inputs fail at startup with 'not Authorized'. Set the mqtt_* options or use literal credentials in telegraf.conf."
fi

#-----------------------------------------------------------------------------
# 4. Startup summary.
#-----------------------------------------------------------------------------
log "Telegraf $(telegraf --version 2>/dev/null | awk '{print $2}' || echo 'version unknown')"
PW_STATE="empty"
[ -n "${EFF_PASS}" ] && PW_STATE="set"
if [ -z "${MQTT_HOST}" ]; then
  warn "No MQTT broker configured (no Supervisor service, mqtt_host empty) — falling back to the seed default ${EFF_HOST}."
  warn "The seed's mqtt_consumer input will fail to connect unless that broker exists — set the mqtt_* options or install an MQTT broker app (e.g. Mosquitto)."
fi
log "MQTT target: ${EFF_HOST}:${EFF_PORT} (user: ${EFF_USER:-<anonymous>}, password: ${PW_STATE}, source: ${MQTT_SOURCE})"
log "Config: ${CONFIG_FILE} + drop-ins in ${CONFIG_DROPIN_DIR}/ (edit -> auto-reload via --watch-config)"
log "Handing over to Telegraf (/entrypoint.sh)"

#-----------------------------------------------------------------------------
# 5. Resilience loop: a fatal Telegraf error (bad config, broker down) exits
#    the agent — wait and retry so a FIXED config self-heals without a manual
#    app start. The HEALTHCHECK (pgrep -x telegraf) reports the real agent
#    state while we are here; stop signals are forwarded so Telegraf shuts
#    down cleanly (flush) instead of being killed.
#-----------------------------------------------------------------------------
RETRY_SECONDS="${RETRY_SECONDS:-30}"
CHILD_PID=""
STOPPING=0

forward_stop() {
  STOPPING=1
  [ -n "${CHILD_PID}" ] && kill -TERM "${CHILD_PID}" 2>/dev/null || true
}
trap forward_stop TERM INT

while [ "${STOPPING}" = 0 ]; do
  /entrypoint.sh "$@" &
  CHILD_PID=$!
  CODE=0
  wait "${CHILD_PID}" || CODE=$?
  wait "${CHILD_PID}" 2>/dev/null || true   # reap fully after a trapped signal
  [ "${STOPPING}" = 1 ] && break
  warn "Telegraf exited (code ${CODE}) — retrying in ${RETRY_SECONDS}s."
  warn "Fix the config/broker and the agent comes back by itself (or press Start to retry now)."
  sleep "${RETRY_SECONDS}" &
  CHILD_PID=$!
  wait "${CHILD_PID}" 2>/dev/null || true
  CHILD_PID=""
done

log "Stop requested — Telegraf shut down cleanly"
exit 0
