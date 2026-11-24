#!/usr/bin/env bash
# Pass this host's GPU into the agents' containers (goal stage2-learn: task s2-1-env blocked on it,
# 2026-11-23). Run by the operator, from a terminal (it asks for sudo once):
#
#   ~/repos/1-hive/deploy/gpu-containers.sh
#
# Safe to run again: each step checks whether it's done.
#  1. Install the NVIDIA container toolkit from NVIDIA's apt repository (nvidia.github.io/libnvidia-container,
#     signed with its key in /usr/share/keyrings). Ubuntu's own archive doesn't carry it.
#  2. The CDI spec, what `--device nvidia.com/gpu=all` gives a container (device nodes, driver libraries,
#     nvidia-smi): /var/run/cdi/nvidia.json, written by the toolkit's nvidia-cdi-refresh.service at boot and
#     whenever the driver changes. Ubuntu 24.04's Podman (4.9) reads CDI specs up to version 0.6.0, but the
#     toolkit (1.20) writes 0.7.0, whose only addition here is `additionalGids` (groups video and render, for
#     /dev/dri; CUDA doesn't need them: /dev/nvidia* are 0666). Podman 4.9 refuses that spec ("unresolvable CDI
#     devices"). So a drop-in for that service writes JSON and then /usr/local/sbin/nvidia-cdi-for-podman4
#     drops additionalGids and marks the spec 0.6.0. The first version of this script wrote
#     /etc/cdi/nvidia.yaml (0.7.0); that file goes.
#  3. Check it: nvidia-smi in a fresh agent container, as hive-worker-claude-1 (rootless Podman, the agent image).
# deploy/gpu (`all`) tells launch-task.sh (hive-runtime v0.5.77+) to pass the GPU to every task's container.
set -euo pipefail
step() { printf '\n== %s\n' "$*"; }
sudo -v

step "1/3 NVIDIA container toolkit"
if command -v nvidia-ctk >/dev/null; then
  echo "already installed: $(nvidia-ctk --version | head -1)"
else
  KR=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | sudo gpg --batch --yes --dearmor -o "$KR"
  curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
    | sed "s#deb https://#deb [signed-by=$KR] https://#g" \
    | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
  sudo apt-get update -qq
  sudo apt-get install -y nvidia-container-toolkit
  nvidia-ctk --version | head -1
fi

step "2/3 CDI spec /var/run/cdi/nvidia.json, refreshed by nvidia-cdi-refresh.service, readable by Podman 4.9"
sudo tee /usr/local/sbin/nvidia-cdi-for-podman4 >/dev/null <<'EOF'
#!/usr/bin/python3
"""Make an NVIDIA CDI spec (JSON) readable by Podman 4.9, whose CDI library knows spec versions up to 0.6.0:
drop `additionalGids` (spec 0.7.0; here the video and render groups, for /dev/dri, which CUDA doesn't use) and
mark it 0.6.0. 1-hive deploy/gpu-containers.sh installs it; nvidia-cdi-refresh.service runs it after each refresh."""
import json, os, sys

path = sys.argv[1]
with open(path) as f:
    spec = json.load(f)

def strip(o):
    if isinstance(o, dict):
        o.pop("additionalGids", None)
        for v in o.values():
            strip(v)
    elif isinstance(o, list):
        for v in o:
            strip(v)

strip(spec)
if tuple(int(x) for x in str(spec.get("cdiVersion", "0.6.0")).split(".")) > (0, 6, 0):
    spec["cdiVersion"] = "0.6.0"
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(spec, f, indent=1)
os.chmod(tmp, 0o644)
os.replace(tmp, path)
print(f"{path}: CDI spec {spec['cdiVersion']}, {len(spec.get('devices', []))} devices, for Podman 4.9")
EOF
sudo chmod 755 /usr/local/sbin/nvidia-cdi-for-podman4
sudo mkdir -p /etc/systemd/system/nvidia-cdi-refresh.service.d
sudo tee /etc/systemd/system/nvidia-cdi-refresh.service.d/podman4.conf >/dev/null <<'EOF'
# 1-hive deploy/gpu-containers.sh: a spec Podman 4.9 (Ubuntu 24.04) can read. See /usr/local/sbin/nvidia-cdi-for-podman4.
[Service]
Environment=NVIDIA_CTK_CDI_OUTPUT_FILE_PATH=/var/run/cdi/nvidia.json
ExecStartPost=/usr/local/sbin/nvidia-cdi-for-podman4 /var/run/cdi/nvidia.json
EOF
sudo rm -f /etc/cdi/nvidia.yaml /var/run/cdi/nvidia.yaml
sudo systemctl daemon-reload
sudo systemctl restart nvidia-cdi-refresh.service
if [ ! -s /var/run/cdi/nvidia.json ]; then
  echo "nvidia-cdi-refresh.service wrote no spec (systemctl status nvidia-cdi-refresh); writing it once by hand"
  sudo mkdir -p /var/run/cdi
  sudo nvidia-ctk cdi generate --output=/var/run/cdi/nvidia.json 2>&1 | tail -1
  sudo /usr/local/sbin/nvidia-cdi-for-podman4 /var/run/cdi/nvidia.json
fi
grep -o '"cdiVersion": *"[0-9.]*"' /var/run/cdi/nvidia.json
nvidia-ctk cdi list 2>/dev/null | grep nvidia.com/gpu

step "3/3 nvidia-smi in an agent container (hive-worker-claude-1)"
sudo -u hive-worker-claude-1 /usr/local/bin/hive-agent-podman run --rm --device nvidia.com/gpu=all \
  --security-opt label=disable --entrypoint nvidia-smi localhost/1hive-agent:latest -L
echo
echo "Done: the agents' containers can use the GPU. Tell Claude, or the chief of staff, that it's in."
