#!/usr/bin/env bash
# Off-machine record copies, both ways between omegahive-host (1-hive) and vm2 (proto-hive) (andy, 2026-12-09).
#
#   deploy/offsite.sh           one exchange now (the 1-hive-offsite timer runs it daily, after the backups)
#
# Before this, each hive's backups lived only on the disk they protect (a laptop and a VM). Each run:
# - pulls the proto-hive's newest backup's record.jsonl and workspace.bundle (proto-hive deploy/backup.sh) into
#   $OFFSITE_DIR/proto-hive/<backup name>/, re-verifying the record with proto-hive's registry;
# - pushes 1-hive's newest backup's record.jsonl, plus the registry and actor list that verify it, to vm2's
#   /var/backups/1-hive/<backup name>/.
# Keys and secrets never move: config.tar stays on each host. The big git bundles stay too (the code is on GitHub;
# the workspace is small on vm2, 0.5 GB here). The last $HIVE_BACKUP_KEEP (default 14) are kept on each side.
source "$(dirname "$0")/lib.sh"
umask 077
VM2=${PROTO_HIVE_SSH:-root@202.181.159.71}
KEY=${PROTO_HIVE_SSH_KEY:-$HOME/.ssh/proto-hive-review}
KEEP=${HIVE_BACKUP_KEEP:-14}
LOCAL=${HIVE_BACKUP_DIR:-$HOME/.local/share/1-hive/backups}
OFFSITE=${OFFSITE_DIR:-$HOME/.local/share/1-hive/offsite}
SSH=(ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=15)
retry() { local n; for n in 1 2 3; do "$@" && return 0; sleep 20; done; return 1; }

log "pull the proto-hive's newest backup"
name=$(retry "${SSH[@]}" "$VM2" 'readlink /var/backups/hive/latest') || { echo "vm2 has no backup yet (or can't be reached)" >&2; exit 1; }
mkdir -p "$OFFSITE/proto-hive"
if [ ! -d "$OFFSITE/proto-hive/$name" ]; then
  tmp="$OFFSITE/proto-hive/$name.partial"; mkdir -p "$tmp"
  retry rsync -a -e "${SSH[*]}" "$VM2:/var/backups/hive/$name/record.jsonl" "$VM2:/var/backups/hive/$name/workspace.bundle" "$tmp/"
  retry "${SSH[@]}" "$VM2" 'cat /opt/hive/proto-hive/deploy/registry.json' > "$tmp/registry.json"
  hive verify-log --registry "$tmp/registry.json" "$tmp/record.jsonl" >/dev/null \
    || { echo "the proto-hive record in $tmp did not re-verify" >&2; exit 1; }
  mv "$tmp" "$OFFSITE/proto-hive/$name"
fi
ls -1d "$OFFSITE/proto-hive"/proto-hive-*Z 2>/dev/null | head -n -"$KEEP" | xargs -r rm -rf
log "have $OFFSITE/proto-hive/$name ($(du -sh "$OFFSITE/proto-hive/$name" | cut -f1))"

log "push 1-hive's newest backup's record"
mine=$(ls -1d "$LOCAL/$HIVE_ID"-*Z 2>/dev/null | tail -1)
[ -n "$mine" ] || { echo "no 1-hive backup in $LOCAL" >&2; exit 1; }
base=$(basename "$mine")
retry "${SSH[@]}" "$VM2" "install -d -m 700 /var/backups/1-hive/$base.partial"
retry rsync -a -e "${SSH[*]}" "$mine/record.jsonl" "$DEPLOY_DIR/registry.json" "$DEPLOY_DIR/actors.json" "$VM2:/var/backups/1-hive/$base.partial/"
retry "${SSH[@]}" "$VM2" "cd /var/backups/1-hive && rm -rf $base && mv $base.partial $base && ln -sfn $base latest && ls -1d 1-hive-*Z | head -n -$KEEP | xargs -r rm -rf"
log "vm2 has /var/backups/1-hive/$base"
