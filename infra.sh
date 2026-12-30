#!/usr/bin/env bash
# Ubuntu 24.04 新机首次部署，可重复执行。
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

CONFIG=/etc/docker/daemon.json
DAEMON_JSON='{
  "storage-driver": "overlay2",
  "log-driver": "json-file",
  "log-opts": {"max-size": "500m", "max-file": "5", "compress": "true"}
}'

die() {
  echo "ERROR: $*" >&2
  exit 1
}

install_if_missing() {
  local path=$1 mode=${2:-0644}
  if sudo test -e "$path" || sudo test -L "$path"; then
    return
  fi
  # 完整写入后再改名，避免重跑时把半写入的文件当成已有配置。
  sudo install -D -m "$mode" /dev/stdin "$path.tmp" &&
    sudo mv -Tn "$path.tmp" "$path"
}

apt_install() {
  sudo apt-get install -y -o DPkg::Lock::Timeout=120 "$@"
}

verify_docker() {
  local spec actual expected="$DOCKER_VERSION overlay2 /var/lib/docker json-file"
  for spec in "${PACKAGES[@]}"; do
    actual=$(dpkg-query -W -f='${Status} ${Version}' "${spec%%=*}")
    [[ "$actual" == "hold ok installed ${spec#*=}" ]] ||
      die "Expected $spec on hold, got $actual"
  done
  sudo dockerd --validate
  sudo cmp -s - "$CONFIG" <<< "$DAEMON_JSON" ||
    echo "WARNING: daemon.json differs from the bootstrap file. Review storage and log rotation." >&2
  sudo systemctl is-active --quiet docker || die "Docker 服务未运行，请检查 journalctl -u docker"
  actual=$(sudo docker --host unix:///var/run/docker.sock info \
    --format '{{.ServerVersion}} {{.Driver}} {{.DockerRootDir}} {{.LoggingDriver}}')
  [[ "$actual" == "$expected" ]] || die "Docker 实际配置为 $actual，期望 $expected"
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

echo "Installing ${PACKAGES[*]}"
echo "WARNING: Test candidate. Review the containerd security notes in README.md before rollout." >&2

sudo apt-get update -o APT::Update::Error-Mode=any
apt_install --no-upgrade --no-remove \
  ca-certificates curl pass gnupg2 tmux \
  python3 python3-pip python3-docopt python3-requests python3-yaml

docker_source=/etc/apt/sources.list.d/docker.sources
if ! sudo test -e "$docker_source"; then
  docker_key=$(curl -fsSL --retry 3 https://download.docker.com/linux/ubuntu/gpg)
  install_if_missing /etc/apt/keyrings/docker.asc <<< "$docker_key"
  install_if_missing "$docker_source" <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: noble
Components: stable
Architectures: $arch
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  sudo apt-get update -o APT::Update::Error-Mode=any
fi

# 安装时可能自动启动，首次安装前指定 overlay2，已安装的 Docker 保留原存储驱动。
if ! command -v dockerd >/dev/null; then
  install_if_missing "$CONFIG" <<< "$DAEMON_JSON"
fi
apt_install --no-remove "${PACKAGES[@]}"
sudo apt-mark hold "${PACKAGES[@]%%=*}"
sudo systemctl enable --now docker
verify_docker

# 兼容 camdeploy 仍在使用的 docker-compose 命令。
install_if_missing /usr/local/bin/docker-compose 0755 <<'EOF'
#!/usr/bin/env bash
exec docker compose "$@"
EOF

# 限制脏页集中回写。
install_if_missing /etc/sysctl.d/99-oom-tuning.conf <<'EOF'
vm.dirty_bytes = 2147483648
vm.dirty_background_bytes = 536870912
vm.dirty_expire_centisecs = 800
vm.dirty_writeback_centisecs = 200
vm.swappiness = 1
EOF
sudo sysctl -p /etc/sysctl.d/99-oom-tuning.conf

deploy_user=$(id -un)
if [[ "$deploy_user" == root ]]; then
  deploy_user=${SUDO_USER:-root}
fi
if [[ "$deploy_user" != root ]]; then
  sudo usermod -aG docker -s /bin/bash "$deploy_user"
fi

# Noble 的 chrony 首次启动时会加载 conf.d，安装时允许替换 systemd-timesyncd。
chrony_source=/etc/chrony/conf.d/cam-aws.conf
if ! sudo test -f /etc/chrony/chrony.conf; then
  install_if_missing "$chrony_source" <<< 'server 169.254.169.123 prefer iburst minpoll 4 maxpoll 4'
  apt_install chrony
fi
# 仅管理本脚本配置的 chrony。安装成功后若启动失败，重跑时仍会尝试启动。
if sudo test -f "$chrony_source"; then
  sudo systemctl start chrony || die "chrony 启动失败，请检查 journalctl -u chrony"
fi
