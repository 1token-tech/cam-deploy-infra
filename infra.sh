#!/usr/bin/env bash
# Bootstrap a NEW Ubuntu 24.04 host. Do not use this to upgrade a Docker host.
set -euo pipefail

DOCKER_VERSION=29.10.2
NOBLE_SUFFIX="-1~ubuntu.24.04~noble"
CE="5:$DOCKER_VERSION$NOBLE_SUFFIX"
PACKAGES=(
  "docker-ce=$CE" "docker-ce-cli=$CE" "docker-ce-rootless-extras=$CE"
  "containerd.io=2.4.3$NOBLE_SUFFIX"
  "docker-buildx-plugin=0.39.1$NOBLE_SUFFIX"
  "docker-compose-plugin=5.8.1$NOBLE_SUFFIX"
)
PACKAGE_NAMES=("${PACKAGES[@]%%=*}")

CONFIG=/etc/docker/daemon.json
DAEMON_JSON='{
  "features": {"containerd-snapshotter": true},
  "log-driver": "json-file",
  "log-opts": {"max-size": "500m", "max-file": "5", "compress": "true"}
}'

die() {
  echo "ERROR: $*" >&2
  exit 1
}

check_fresh_host() {
  local pkg state path
  local conflicts=("${PACKAGE_NAMES[@]}" docker.io docker-compose docker-compose-v2
                   docker-doc podman-docker containerd runc)
  # Match whole package names. pipefail also catches a broken dpkg database.
  dpkg-query -W -f='${Package} ${db:Status-Status}\n' | while read -r pkg state; do
    [[ $state == not-installed || $state == config-files ]] && continue
    [[ " ${conflicts[*]} " != *" $pkg "* ]] || die "Found $pkg. This installer is for new hosts only."
  done

  # Also catch manual installs, Snap, and disks left behind after an uninstall.
  for path in "$CONFIG" /var/lib/docker /var/lib/containerd \
              /run/docker.sock /run/containerd/containerd.sock /var/snap/docker \
              /usr/local/bin/docker-compose; do
    sudo test ! -e "$path" || die "Cannot confirm $path is absent. Refusing to install."
    sudo test ! -L "$path" || die "Refusing to follow a symlink at $path."
  done
  if command -v dockerd >/dev/null || command -v docker >/dev/null; then
    die "Docker is already on PATH. Use the existing-host upgrade procedure."
  fi
}

verify_docker() {
  local spec actual
  for spec in "${PACKAGES[@]}"; do
    actual=$(dpkg-query -W -f='${Status} ${Version}' "${spec%%=*}")
    [[ "$actual" == "hold ok installed ${spec#*=}" ]] ||
      die "Expected $spec on hold, got $actual"
  done
  sudo dockerd --validate --config-file="$CONFIG"
  sudo cmp -s - "$CONFIG" <<< "$DAEMON_JSON" ||
    echo "WARNING: daemon.json differs from the bootstrap file. Review storage and log rotation." >&2
  sudo systemctl is-active --quiet docker
  actual=$(sudo docker --host unix:///var/run/docker.sock info \
    --format '{{.ServerVersion}} {{.Driver}} {{.DockerRootDir}} {{.LoggingDriver}}')
  [[ "$actual" == "$DOCKER_VERSION overlayfs /var/lib/docker json-file" ]] ||
    die "Unexpected Docker server, storage or logging driver: $actual"
  sudo docker compose version
  sudo docker buildx version
  echo "Docker verified: $actual"
}

if (( $# )); then
  [[ $# == 1 && $1 == --check ]] || die "Usage: bash infra.sh [--check]"
  verify_docker
  exit 0
fi

# shellcheck source=/dev/null
. /etc/os-release
[[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 ]] || die "Ubuntu 24.04 is required"
arch=$(dpkg --print-architecture)
[[ $arch == amd64 || $arch == arm64 ]] || die "Unsupported architecture: $arch"
check_fresh_host

echo "Installing ${PACKAGES[*]}"
echo "WARNING: Test candidate. Review the containerd security notes in README.md before rollout." >&2

sudo apt-get update -o APT::Update::Error-Mode=any
sudo apt-get install -y --no-remove \
  ca-certificates curl pass gnupg2 tmux \
  python3 python3-pip python3-docopt python3-requests python3-yaml

sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL --retry 3 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: noble
Components: stable
Architectures: $arch
Signed-By: /etc/apt/keyrings/docker.asc
EOF

sudo apt-get update -o APT::Update::Error-Mode=any
# Resolve and download all pins before creating daemon.json.
sudo apt-get install --download-only -y --no-remove "${PACKAGES[@]}"

# Docker's package scripts can start the daemon during installation.
sudo install -m 0755 -d /etc/docker
sudo tee "$CONFIG" >/dev/null <<< "$DAEMON_JSON"

sudo apt-get install -y --no-remove "${PACKAGES[@]}"
sudo apt-mark hold "${PACKAGE_NAMES[@]}"
sudo systemctl enable --now docker
verify_docker

# Keep legacy docker-compose command working for existing camdeploy scripts.
sudo tee /usr/local/bin/docker-compose >/dev/null <<'EOF'
#!/usr/bin/env bash
exec docker compose "$@"
EOF
sudo chmod +x /usr/local/bin/docker-compose

# Limit dirty page writeback bursts.
sudo tee /etc/sysctl.d/99-oom-tuning.conf >/dev/null <<'EOF'
vm.dirty_bytes = 2147483648
vm.dirty_background_bytes = 536870912
vm.dirty_expire_centisecs = 800
vm.dirty_writeback_centisecs = 200
vm.swappiness = 1
EOF
sudo sysctl --system

deploy_user=$(id -un)
if [[ "$deploy_user" == root ]]; then
  deploy_user=${SUDO_USER:-root}
fi
if [[ "$deploy_user" != root ]]; then
  sudo usermod -aG docker -s /bin/bash "$deploy_user"
fi

# On Noble, installing chrony for AWS replaces systemd-timesyncd.
if [[ ! -f /etc/chrony/chrony.conf ]]; then
  sudo apt-get install -y chrony
  sudo cp /etc/chrony/chrony.conf /etc/chrony/chrony.conf.bak
  sudo sed -i '16a server 169.254.169.123 prefer iburst minpoll 4 maxpoll 4' /etc/chrony/chrony.conf
  sudo /etc/init.d/chrony restart
  chronyc tracking
fi
