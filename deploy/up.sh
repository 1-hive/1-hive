#!/usr/bin/env bash
# Bring 1-hive up from its declaration. Safe to re-run: each step is skipped if done.
source "$(dirname "$0")/lib.sh"
mkdir -p "$HIVE_CONFIG_DIR" && chmod 700 "$HIVE_CONFIG_DIR"

log "hive-record ${HIVE_RECORD_TOOL_REF:-$HIVE_RECORD_REF} (the hive and hive-pin commands)"
uv tool install -q --force --with-executables-from hivepin \
  "git+https://github.com/1-hive/hive-record@${HIVE_RECORD_TOOL_REF:-$HIVE_RECORD_REF}"
# An annotated tag lists its commit as <tag>^{}; a lightweight tag points at the commit itself.
TOOL_TAG=refs/tags/${HIVE_RECORD_TOOL_REF:-$HIVE_RECORD_REF}
SOURCE_COMMIT=$(git ls-remote https://github.com/1-hive/hive-record "$TOOL_TAG^{}" "$TOOL_TAG" | sort -k2 -r | head -1 | cut -f1)
[ -n "$SOURCE_COMMIT" ] || { echo "no commit for $TOOL_TAG" >&2; exit 1; }

log "hive-runtime $HIVE_RUNTIME_REF and hive-bridge $HIVE_BRIDGE_REF (the services run from $COMPONENTS)"
mkdir -p "$COMPONENTS"
install_component hive-runtime "$HIVE_RUNTIME_REF" "$RUNTIME"
install_component hive-bridge "$HIVE_BRIDGE_REF" "$BRIDGE"
ln -sfn "$RUNTIME/op" "$HOME/.local/bin/op"

log "hive-skills $HIVE_SKILLS_REF (the hive-skill command; every attempt loads deploy/skills.json's skills, One Hive R4)"
uv tool install -q --force "git+https://github.com/1-hive/hive-skills@$HIVE_SKILLS_REF"
SKILLS_REG=$DEPLOY_DIR/skills.json
hive-skill --registry "$SKILLS_REG" list
# A skill the deployed runtime ships differently from the one registered: agents keep loading the registered one
# until it is registered again (docs/skills.md in hive-runtime).
hive-skill --registry "$SKILLS_REG" --json list | jq -r '.skills[] | select(.pin.repository == "hive-runtime") | "\(.name) \(.pin.path) \(.pin.content_digest)"' |
while read -r name path digest; do
  have=$(hive-skill --json digest "$RUNTIME/$path" | jq -r '.content_digest // empty')
  [ "$have" = "$digest" ] || echo "warning: hive-runtime $HIVE_RUNTIME_REF ships a different $name than skills.json registers; agents load the registered one. To use the new one: hive-skill --registry deploy/skills.json register hive-runtime $path --commit $HIVE_RUNTIME_REF --replace" >&2
done

if [ ! -f "$PG_ENV" ]; then
  log "new Postgres superuser password"
  umask 077; printf 'POSTGRES_PASSWORD=%s\n' "$(openssl rand -hex 24)" > "$PG_ENV"
fi
log "database container"
compose up -d
until podman exec 1hive-pg pg_isready -U postgres -q; do sleep 1; done
sleep 2; until podman exec 1hive-pg pg_isready -U postgres -q; do sleep 1; done

if [ ! -f "$DB_SECRETS" ]; then
  log "roles and database"
  SU_PW=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$PG_ENV")
  hive db-bootstrap --superuser-url "postgresql://postgres:$SU_PW@127.0.0.1:$HIVE_DB_PORT/postgres" \
    --db "$HIVE_DB" --prefix "$HIVE_DB_PREFIX" --secrets-file "$DB_SECRETS"
fi
( umask 077; python3 - "$DB_SECRETS" "$HIVE_DB_PORT" "$HIVE_DB" > "$PGPASS" <<'PY'
import json, sys
for role, pw in json.load(open(sys.argv[1])).items():
    print(f"127.0.0.1:{sys.argv[2]}:{sys.argv[3]}:{role}:{pw}")
PY
)

if [ ! -f "$POLICY_PIN" ]; then
  log "pin the policy tree at $HIVE_RECORD_REF"
  hive-pin mint hive-record policy --commit "$HIVE_RECORD_REF" --output "$POLICY_PIN"
fi

if [ -z "$(hive export --db-url "$(role_url reader)" 2>/dev/null | head -c1)" ]; then
  log "initialize hive $HIVE_ID ($HIVE_PROFILE, $HIVE_MODE)"
  hive init --admin-url "$(role_url admin)" --prefix "$HIVE_DB_PREFIX" --hive "$HIVE_ID" \
    --profile "$HIVE_PROFILE" --policy "$POLICY_PIN" --mode "$HIVE_MODE" --registry "$REGISTRY" \
    --operator-id "$OPERATOR_ID" --operator-key "$OPERATOR_KEY"
fi

log "gateway user service"
# user services started at boot get systemd's default PATH, without ~/.local/bin (uv, hive, claude).
# environment.d files apply in name order and Ubuntu's 99-environment.conf sets PATH outright,
# so ours has to sort after it and prepend to whatever PATH it leaves.
mkdir -p "$HOME/.config/environment.d"
rm -f "$HOME/.config/environment.d/10-1hive-path.conf"
printf 'PATH=%s/.local/bin:${PATH}\n' "$HOME" > "$HOME/.config/environment.d/999-1hive-path.conf"
# after a reboot, podman (4.x) brings back only restart: always containers, through this unit
systemctl --user enable -q podman-restart.service
mkdir -p "$HOME/.config/systemd/user"
cat > "$HOME/.config/systemd/user/$UNIT" <<UNIT
[Unit]
Description=1-hive record gateway (hive-record $HIVE_RECORD_REF)
After=network.target podman-restart.service
StartLimitIntervalSec=0

[Service]
Environment=PGPASSFILE=$PGPASS
Environment=HIVEPIN_REPOSITORY_REGISTRY_PATH=$REGISTRY
ExecStart=$HOME/.local/bin/hive gateway --db-url $(role_url gateway) --registry $REGISTRY --host 127.0.0.1 --port $HIVE_GATEWAY_PORT --source-commit $SOURCE_COMMIT
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable -q "$UNIT"
systemctl --user restart "$UNIT"
for _ in $(seq 30); do hive health >/dev/null 2>&1 && break; sleep 1; done
hive health

log "supervisor user service"
cat > "$HOME/.config/systemd/user/1-hive-supervisor.service" <<UNIT
[Unit]
Description=1-hive supervisor (keeps tasks moving; signs as actor supervisor)
After=$UNIT

[Service]
ExecStart=/usr/bin/python3 $RUNTIME/supervisor.py --interval 60
# Workers the supervisor relaunches are its children: restarting the supervisor must not kill them.
KillMode=process
Restart=on-failure
RestartSec=30

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable -q 1-hive-supervisor.service
systemctl --user restart 1-hive-supervisor.service

if HIVE_KEY_FILE="$HIVE_CONFIG_DIR/operator.key" hive actors 2>/dev/null | grep -q '"dispatcher"'; then
  log "review dispatcher user service"
  cat > "$HOME/.config/systemd/user/1-hive-dispatcher.service" <<UNIT
[Unit]
Description=1-hive review dispatcher (assigns and launches a reviewer for every new result; signs as actor dispatcher)
After=1-hive-gateway.service 1-hive-agent-ports.service

[Service]
ExecStart=/usr/bin/python3 $RUNTIME/dispatcher.py --interval 60
# Reviewers it launches are its children: restarting it must not kill them.
KillMode=process
Restart=on-failure
RestartSec=30

[Install]
WantedBy=default.target
UNIT
  systemctl --user daemon-reload
  systemctl --user enable -q 1-hive-dispatcher.service
  systemctl --user restart 1-hive-dispatcher.service
fi

log "agent ports user service"
cat > "$HOME/.config/systemd/user/1-hive-agent-ports.service" <<UNIT
[Unit]
Description=1-hive agent ports (the only host services agent containers reach: record, model gateway, sshd)
After=1-hive-gateway.service

[Service]
ExecStart=/usr/bin/python3 $RUNTIME/agent-ports.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable -q 1-hive-agent-ports.service
systemctl --user restart 1-hive-agent-ports.service

if [ -f "$HIVE_CONFIG_DIR/floor.key" ]; then
  log "floor user service (read-only live board on 127.0.0.1:8476)"
  cat > "$HOME/.config/systemd/user/1-hive-floor.service" <<UNIT
[Unit]
Description=1-hive Floor (read-only live board; reads as actor floor, which never emits)
After=$UNIT

[Service]
ExecStart=$(uv tool dir)/hiverecord/bin/python $BRIDGE/floor.py --port 8476
Environment=HIVE_URL=$HIVE_URL HIVE_ID=$HIVE_ID FLOOR_KEY_FILE=$HIVE_CONFIG_DIR/floor.key
Restart=on-failure
RestartSec=30

[Install]
WantedBy=default.target
UNIT
  systemctl --user daemon-reload
  systemctl --user enable -q 1-hive-floor.service
  systemctl --user restart 1-hive-floor.service
fi

if [ -s "$HIVE_CONFIG_DIR/telegram-token" ] && [ -s "$HIVE_CONFIG_DIR/telegram.json" ] && [ -f "$HIVE_CONFIG_DIR/telegram-bridge.key" ]; then
  log "telegram bridge user service"
  # The chat with the chief of staff (TELEGRAM_CHAT_CMD) is hive-runtime's cos.sh.
  [ -f "$HIVE_CONFIG_DIR/telegram-bridge.env" ] && sed -i -E "s#[^ =]*/cos\.sh#$RUNTIME/cos.sh#" "$HIVE_CONFIG_DIR/telegram-bridge.env"
  cat > "$HOME/.config/systemd/user/1-hive-telegram.service" <<UNIT
[Unit]
Description=1-hive Telegram bridge (operator inbox and buttons; signs with its own operator key)
After=$UNIT

[Service]
ExecStart=/usr/bin/python3 $BRIDGE/telegram-bridge.py
EnvironmentFile=-$HIVE_CONFIG_DIR/telegram-bridge.env
Restart=on-failure
RestartSec=30

[Install]
WantedBy=default.target
UNIT
  systemctl --user daemon-reload
  systemctl --user enable -q 1-hive-telegram.service
  systemctl --user restart 1-hive-telegram.service
fi

if id hive-cos >/dev/null 2>&1; then
  log "chief of staff user service (its own container, OS user hive-cos)"
  cat > "$HOME/.config/systemd/user/1-hive-cos.service" <<UNIT
[Unit]
Description=1-hive chief of staff (its own container, OS user hive-cos)
After=1-hive-agent-ports.service

[Service]
ExecStart=$RUNTIME/cos.sh run
ExecStop=$RUNTIME/cos.sh stop
Restart=always
RestartSec=30

[Install]
WantedBy=default.target
UNIT
  systemctl --user daemon-reload
  systemctl --user enable -q 1-hive-cos.service
  systemctl --user restart 1-hive-cos.service
fi

log "agents' git access (pre-receive hooks; SSH keys forced to hive-runtime's git/hive-git-shell)"
# Only the agents that run in containers use git over SSH: the chief of staff, workers and reviewers.
# Host-side actors (router, supervisor, dispatcher, floor) get none, and --prune removes any they had.
GIT_ACTORS=$(jq -r '.actors[] | select(.class == "chief_of_staff" or .class == "worker" or .class == "reviewer") | .actor_id' "$DEPLOY_DIR/actors.json")
"$RUNTIME/git/install.sh" --prune $GIT_ACTORS

log "daily backup timer"
cat > "$HOME/.config/systemd/user/1-hive-backup.service" <<UNIT
[Unit]
Description=1-hive backup (record export, git remotes, keys; deploy/backup.sh)
After=$UNIT

[Service]
Type=oneshot
ExecStart=$DEPLOY_DIR/backup.sh
UNIT
cat > "$HOME/.config/systemd/user/1-hive-backup.timer" <<UNIT
[Unit]
Description=Daily 1-hive backup

[Timer]
OnCalendar=*-*-* 03:30
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl --user daemon-reload
systemctl --user enable -q --now 1-hive-backup.timer

log "daily off-machine record copies with vm2 (deploy/offsite.sh: proto-hive's record here, 1-hive's there; no keys)"
cat > "$HOME/.config/systemd/user/1-hive-offsite.service" <<UNIT
[Unit]
Description=1-hive off-machine record copies with vm2 (deploy/offsite.sh)
After=1-hive-backup.service

[Service]
Type=oneshot
ExecStart=$DEPLOY_DIR/offsite.sh
UNIT
cat > "$HOME/.config/systemd/user/1-hive-offsite.timer" <<UNIT
[Unit]
Description=Daily 1-hive off-machine record copies

[Timer]
OnCalendar=*-*-* 05:00
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl --user daemon-reload
systemctl --user enable -q --now 1-hive-offsite.timer

log "watchdog timer (Telegram when something is down)"
cat > "$HOME/.config/systemd/user/1-hive-watchdog.service" <<UNIT
[Unit]
Description=1-hive watchdog (tells the operator on Telegram when something is down; tools/watchdog.py)

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 $DEPLOY_DIR/../tools/watchdog.py
UNIT
cat > "$HOME/.config/systemd/user/1-hive-watchdog.timer" <<UNIT
[Unit]
Description=1-hive watchdog, every 2 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
UNIT
systemctl --user daemon-reload
systemctl --user enable -q --now 1-hive-watchdog.timer

log "daily task-folder sweep timer"
cat > "$HOME/.config/systemd/user/1-hive-sweeper.service" <<UNIT
[Unit]
Description=1-hive sweeper (removes task folders the record says are no longer needed; hive-runtime sweeper.py)
After=$UNIT

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 $RUNTIME/sweeper.py
UNIT
cat > "$HOME/.config/systemd/user/1-hive-sweeper.timer" <<UNIT
[Unit]
Description=Daily 1-hive task-folder sweep

[Timer]
OnCalendar=*-*-* 04:00
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl --user daemon-reload
systemctl --user enable -q --now 1-hive-sweeper.timer
