#!/usr/bin/env bash
# Bootstrap a NEW Ubuntu 24.04 host. Do not use this to upgrade a Docker host.
set -euo pipefail

DOCKER_VERSION="29.10.2"
DOCKER_VERSION_STRING="5:${DOCKER_VERSION}-1~ubuntu.24.04~noble"
CONTAINERD_VERSION_STRING="2.4.3-1~ubuntu.24.04~noble"
DOCKER_BUILDX_VERSION_STRING="0.39.1-1~ubuntu.24.04~noble"
DOCKER_COMPOSE_VERSION_STRING="5.8.1-1~ubuntu.24.04~noble"
DOCKER_PACKAGES=(
  "docker-ce=${DOCKER_VERSION_STRING}"
  "docker-ce-cli=${DOCKER_VERSION_STRING}"
  "docker-ce-rootless-extras=${DOCKER_VERSION_STRING}"
  "containerd.io=${CONTAINERD_VERSION_STRING}"
  "docker-buildx-plugin=${DOCKER_BUILDX_VERSION_STRING}"
  "docker-compose-plugin=${DOCKER_COMPOSE_VERSION_STRING}"
)

die() {
  echo "ERROR: $*" >&2
  exit 1
}

check_fresh_host() {
  local installed pkg path
  # Query the complete list once. A broken dpkg database must not look empty.
  installed=$(dpkg-query -W -f='${Package} ${db:Status-Status}\n' |
    awk '$2 != "not-installed" && $2 != "config-files" {print $1}')
  while read -r pkg; do
    case "$pkg" in
      docker.io|docker-compose|docker-compose-v2|docker-doc|podman-docker|containerd|runc|\
      docker-ce|docker-ce-cli|docker-ce-rootless-extras|containerd.io|docker-buildx-plugin|docker-compose-plugin)
        die "Found $pkg. This installer is for new hosts only." ;;
    esac
  done <<< "$installed"

  # Also catch manual installs, Snap, and disks left behind after an uninstall.
  for path in /etc/docker/daemon.json /var/lib/docker /var/lib/containerd \
              /run/docker.sock /run/containerd/containerd.sock /var/snap/docker \
              /usr/local/bin/docker-compose; do
    sudo test ! -e "$path" || die "Cannot confirm $path is absent. Refusing to install."
    sudo test ! -L "$path" || die "Refusing to follow a symlink at $path."
  done
  if command -v dockerd >/dev/null || command -v docker >/dev/null; then
    die "Docker is already on PATH. Use the existing-host upgrade procedure."
  fi
}

daemon_config() {
  cat <<'EOF'
{
  "features": {
    "containerd-snapshotter": true
  },
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "500m",
    "max-file": "5",
    "compress": "true"
  }
}
EOF
}

verify_docker() {
  local spec actual
  for spec in "${DOCKER_PACKAGES[@]}"; do
    actual=$(dpkg-query -W -f='${Status} ${Version}' "${spec%%=*}")
    [[ "$actual" == "hold ok installed ${spec#*=}" ]] ||
      die "Expected $spec on hold, got $actual"
  done
  sudo dockerd --validate --config-file=/etc/docker/daemon.json
  # Detect later provisioning steps replacing the bootstrap defaults.
  if ! daemon_config | sudo cmp -s - /etc/docker/daemon.json; then
    echo "WARNING: daemon.json differs from the bootstrap file. Review storage and log rotation." >&2
  fi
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
case "$arch" in
  amd64|arm64) ;;
  *) die "Unsupported architecture: $arch" ;;
esac
check_fresh_host

echo "Installing Docker CE $DOCKER_VERSION with containerd.io $CONTAINERD_VERSION_STRING"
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
sudo apt-get install --download-only -y --no-remove "${DOCKER_PACKAGES[@]}"

# Docker's package scripts can start the daemon during installation.
sudo install -m 0755 -d /etc/docker
daemon_config | sudo tee /etc/docker/daemon.json >/dev/null

sudo apt-get install -y --no-remove "${DOCKER_PACKAGES[@]}"
sudo apt-mark hold "${DOCKER_PACKAGES[@]%%=*}"
sudo systemctl enable --now docker
verify_docker

# Keep legacy docker-compose command working for existing camdeploy scripts.
sudo tee /usr/local/bin/docker-compose >/dev/null <<'EOF'
#!/usr/bin/env bash
exec docker compose "$@"
EOF
sudo chmod +x /usr/local/bin/docker-compose

# update memory dirty page bytes, avoid dirty page write back storm
sudo tee /etc/sysctl.d/99-oom-tuning.conf >/dev/null <<'EOF'
vm.dirty_bytes = 2147483648
vm.dirty_background_bytes = 536870912
vm.dirty_expire_centisecs = 800
vm.dirty_writeback_centisecs = 200
vm.swappiness = 1
EOF
sudo sysctl --system
sysctl -n vm.dirty_bytes vm.dirty_background_bytes vm.dirty_expire_centisecs vm.dirty_writeback_centisecs vm.swappiness

deploy_user=$(id -un)
if [[ "$deploy_user" == root ]]; then
  deploy_user=${SUDO_USER:-root}
fi
if [[ "$deploy_user" != root ]]; then
  sudo usermod -aG docker "$deploy_user"
  sudo chsh -s /bin/bash "$deploy_user"
fi

# install and config chrony service for AWS
if [ ! -f /etc/chrony/chrony.conf ]; then
    echo 'install chrony'
    # On Noble, chrony replaces systemd-timesyncd.
    sudo apt-get install -y chrony
    sudo cp /etc/chrony/chrony.conf /etc/chrony/chrony.conf.bak
    sudo sed -i '16a server 169.254.169.123 prefer iburst minpoll 4 maxpoll 4' /etc/chrony/chrony.conf
    sudo /etc/init.d/chrony restart
    chronyc tracking
fi
