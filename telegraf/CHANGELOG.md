# Changelog

All notable changes to the Telegraf app are documented here. The `version` in
`telegraf/config.yaml` is the source of truth; the baked Telegraf version is
tracked in `telegraf/Dockerfile` (`ARG BUILD_FROM`) and, since `1.40.3.1`,
embedded in the version itself.

## 1.40.4.1 (2026-11-30)

- Automated bump: Telegraf 1.40.3 → 1.40.4.

## 1.40.3.2 (2026-11-28)

- **MQTT auto-wiring: fail loudly instead of silently going anonymous.** When
  the Supervisor services call failed or returned no usable entry, run.sh
  exported *empty* credentials; the seed-style `${TELEGRAF_MQTT_*}` blocks
  then connected anonymously to `core-mosquitto` and died at startup with
  `starting input inputs.mqtt_consumer: not Authorized` — a message pointing
  at the broker, not at the wiring. The log now warns explicitly whenever no
  credentials are resolved (and names "not Authorized" as the consequence),
  and the startup summary shows `password: set/empty` alongside the target.
- Discovery is more robust and transparent: the `/services/mqtt` payload is
  accepted as an object *or* a list of services (first entry with a host
  wins), HTTP failures are logged with the Supervisor's own error message
  (e.g. `Service not enabled` — a services-registry desync, supervisor issue
  #7212, cleared by restarting the broker app) instead of a generic
  "unavailable".
- **Explicit `mqtt_*` options now override the discovered values** (an
  option the user typed beats discovery): `mqtt_host` set = fully manual
  host/port/user/password; set `mqtt_user`/`mqtt_password` override the
  discovered ones. Previously a successful discovery silently ignored all
  manual options.
- Docs: troubleshooting entry for `not Authorized` in USER_GUIDE.

## 1.40.3.1 (2026-11-09)

- Version scheme is now **Telegraf-first**: `1.40.3.1` = Telegraf 1.40.3,
  app build 1. The last segment is the app build counter (bumped for
  app-only releases); a Telegraf bump resets it to 1. The old
  `0.x.y-telegraf1.40` style hid which Telegraf patch was baked in — the
  1.40.2 → 1.40.3 change was invisible in the version string. No functional
  change: still wraps Telegraf 1.40.3.
- Docs: troubleshooting note that the update tile can show "Preparing" for a
  few minutes after an update has actually finished (Home Assistant display
  lag, resolves by itself).

## 0.1.1-telegraf1.40 (2026-11-09)

- Automated bump: Telegraf 1.40.2 → 1.40.3.

## 0.1.0-telegraf1.40 (2026-11-01)

- Initial release: wraps the official Telegraf image (pinned 1.40.2).
- MQTT consumer input (JSON) seeded on first start, with the connection
  auto-wired from the Supervisor's MQTT service (manual `mqtt_*` options as
  fallback) — credentials are injected as environment variables and never
  need to live in the config file.
- One user-owned TOML config (`telegraf.conf` + `telegraf.conf.d/` drop-ins)
  in the app config folder — seeded once, never overwritten, included in
  Home Assistant backups, auto-reloaded on save (poll every 10 s —
  inotify is not delivered on the HAOS config mount, see USER_GUIDE).
- Commented output examples with connection details (VictoriaMetrics,
  InfluxDB 1.x/2.x, prometheus_client, MQTT), stdout placeholder output for
  proof-of-life.
- Health monitoring (3 s healthcheck — drives the UI state chip), pre-built
  multi-arch images (amd64, aarch64).
- Resilience: a fatal agent error (bad config, broker down) is retried every
  30 s — fix the config and the agent self-heals without a manual restart.
