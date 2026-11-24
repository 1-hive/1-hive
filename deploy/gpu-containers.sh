#!/usr/bin/env bash
# Pass this host's GPU into the agents' containers (goal stage2-learn: task s2-1-env blocked on it,
# 2026-11-23). Run by the operator, from a terminal (it asks for sudo once):
#
#   ~/repos/1-hive/deploy/gpu-containers.sh
#
# Safe to run again: each step checks whether it's done.
#  1. Install the NVIDIA container toolkit from NVIDIA's apt repository (nvidia.github.io/libnvidia-container,
#     signed with its key in /usr/share/keyrings). Ubuntu's own archive doesn't carry it.
#  2. Write the CDI spec, /etc/cdi/nvidia.yaml (`nvidia-ctk cdi generate`): what `--device nvidia.com/gpu=all`
#     gives a container (device nodes, driver libraries, nvidia-smi). Rewritten on each run, so run this
#     again after a driver upgrade.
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

step "2/3 CDI spec /etc/cdi/nvidia.yaml"
sudo mkdir -p /etc/cdi
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml 2>&1 | tail -3
sudo chmod 644 /etc/cdi/nvidia.yaml
nvidia-ctk cdi list

step "3/3 nvidia-smi in an agent container (hive-worker-claude-1)"
sudo -u hive-worker-claude-1 /usr/local/bin/hive-agent-podman run --rm --device nvidia.com/gpu=all \
  --security-opt label=disable --entrypoint nvidia-smi localhost/1hive-agent:latest -L
echo
echo "Done: the agents' containers can use the GPU. Tell Claude, or the chief of staff, that it's in."
