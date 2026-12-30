#!/usr/bin/env bats
# Exercise the complete single-file installer with no apt, sudo or daemon access.
load helpers

# Mock script bodies expand variables only when invoked.
# shellcheck disable=SC2016

setup() {
    setup_mock_bin
    unset SUDO_USER
    export TRACE="$BATS_TEST_TMPDIR/trace"
    export EXPECTED="$BATS_TEST_TMPDIR/packages"
    : > "$TRACE"
    cat > "$EXPECTED" <<'EOF'
docker-ce=5:29.10.2-1~ubuntu.24.04~noble
docker-ce-cli=5:29.10.2-1~ubuntu.24.04~noble
docker-ce-rootless-extras=5:29.10.2-1~ubuntu.24.04~noble
containerd.io=2.4.3-1~ubuntu.24.04~noble
docker-buildx-plugin=0.39.1-1~ubuntu.24.04~noble
docker-compose-plugin=5.8.1-1~ubuntu.24.04~noble
EOF
    printf 'ID=ubuntu\nVERSION_ID=24.04\n' > "$BATS_TEST_TMPDIR/os-release"
    sed 's|^\. /etc/os-release$|. "$BATS_TEST_TMPDIR/os-release"|' \
        "$BATS_TEST_DIRNAME/../infra.sh" > "$BATS_TEST_TMPDIR/infra.sh"
    for tool in bash cat cmp mv; do
        ln -s "$(command -v "$tool")" "$MOCK_BIN/$tool"
    done
    mock_cmd dpkg 'echo "${ARCH:-amd64}"'
    mock_cmd dpkg-query '
        read -r want < "$BATS_TEST_TMPDIR/installed" || exit 1
        while IFS== read -r pkg version; do
            if [[ "$3" == "$pkg" ]]; then
                echo "$want ok installed $version"
                exit 0
            fi
        done < "$EXPECTED"
        exit 1'
    # Never execute the argument to sudo. Unknown operations fail the test.
    mock_cmd sudo '
        echo "$*" >> "$TRACE"
        case "$1" in
          cmp) cmp -s - "$BATS_TEST_TMPDIR/daemon.json" ;;
          test) test "$2" "$BATS_TEST_TMPDIR/${3##*/}" ;;
          install) cat > "$BATS_TEST_TMPDIR/${6##*/}" ;;
          mv) mv "$BATS_TEST_TMPDIR/${3##*/}" "$BATS_TEST_TMPDIR/${4##*/}" ;;
          apt-get)
            if [[ "$*" == *docker-ce=* ]]; then
                [[ -z "$FAIL_INSTALL" ]] || exit 100
                echo install > "$BATS_TEST_TMPDIR/installed"
            elif [[ "$*" == *chrony ]]; then
                [[ "$*" != *--no-remove* && -s "$BATS_TEST_TMPDIR/cam-aws.conf" ]] || exit 100
                : > "$BATS_TEST_TMPDIR/chrony.conf"
            fi
            ;;
          apt-mark)
            [[ -f "$BATS_TEST_TMPDIR/installed" ]] || exit 1
            echo hold > "$BATS_TEST_TMPDIR/installed" ;;
          docker)
            if [[ "$2" == --host ]]; then
                echo "${SERVER:-29.10.2 overlay2 /var/lib/docker json-file}"
            fi
            ;;
          dockerd) [[ -z "$INVALID_CONFIG" ]] ;;
          sysctl) [[ -z "$FAIL_SYSCTL" ]] ;;
          systemctl)
            if [[ "$*" == "systemctl start chrony" ]]; then
                [[ -f "$BATS_TEST_TMPDIR/chrony.conf" && -z "$FAIL_CHRONY" ]] || exit 1
            fi
            ;;
          usermod) ;;
          *) exit 90 ;;
        esac'
    mock_cmd curl 'echo "curl $*" >> "$TRACE"; echo key'
    mock_cmd id 'echo "${CALLER:-deploy}"'
}

run_infra() {
    # A host Docker CLI or sudo must never leak into the test.
    PATH="$MOCK_BIN" bash "$BATS_TEST_TMPDIR/infra.sh" "$@"
}

@test "新机先配置 overlay2 和日志轮转，再一次性安装并锁定六个目标版本" {
    run run_infra
    [ "$status" -eq 0 ]
    [[ "$output" != *"daemon.json differs"* ]]
    pins=$(paste -sd ' ' "$EXPECTED")
    names=$(cut -d= -f1 "$EXPECTED" | paste -sd ' ' -)
    grep -Fqx "apt-get install -y -o DPkg::Lock::Timeout=120 --no-remove $pins" "$TRACE"
    grep -Fqx "apt-mark hold $names" "$TRACE"
    awk '/^mv .*daemon.json$/{cfg=NR}
         /^apt-get install .*docker-ce=/{install=NR; count++}
         END {exit !(cfg && cfg<install && count==1)}' "$TRACE"
    run grep -Eq 'unhold|allow-downgrades|autoremove|apt-get (upgrade|remove)|systemctl restart docker' "$TRACE"
    [ "$status" -eq 1 ]
    grep -Fq 'docker --host unix:///var/run/docker.sock info' "$TRACE"
    grep -Fqx 'systemctl enable --now docker' "$TRACE"
    grep -Fqx 'install -D -m 0755 /dev/stdin /usr/local/bin/docker-compose.tmp' "$TRACE"
    grep -Fq 'exec docker compose "$@"' "$BATS_TEST_TMPDIR/docker-compose"
    grep -Fqx 'usermod -aG docker -s /bin/bash deploy' "$TRACE"
    python3 - "$BATS_TEST_TMPDIR/daemon.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
assert cfg["storage-driver"] == "overlay2"
assert not cfg.get("features", {}).get("containerd-snapshotter")
assert cfg["log-driver"] == "json-file"
assert cfg["log-opts"] == {"max-size":"500m", "max-file":"5", "compress":"true"}
PY
}

@test "sudo invocation on arm64 selects the invoking account" {
    export CALLER=root SUDO_USER=ubuntu ARCH=arm64
    run run_infra
    [ "$status" -eq 0 ]
    grep -Fqx 'Architectures: arm64' "$BATS_TEST_TMPDIR/docker.sources"
    grep -Fqx 'usermod -aG docker -s /bin/bash ubuntu' "$TRACE"
}

@test "sudo -u 以部署账号执行时只配置该账号" {
    export CALLER=deploy SUDO_USER=operator
    run run_infra
    [ "$status" -eq 0 ]
    grep -Fqx 'usermod -aG docker -s /bin/bash deploy' "$TRACE"
}

@test "重复执行保留配置和运行中的 Docker，不重复配置 chrony" {
    run run_infra
    [ "$status" -eq 0 ]
    : > "$TRACE"
    run run_infra
    [ "$status" -eq 0 ]
    [[ "$output" == *"Docker verified"* ]]
    grep -Eq '^apt-get install .*--no-remove docker-ce=' "$TRACE"
    run grep -Eq '^(install |mv |curl |systemctl restart|apt-get install .*chrony)' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "CAM 部署后重跑保留已有 daemon.json 和 docker-compose" {
    echo '{"log-opts":{"max-size":"100m"}}' > "$BATS_TEST_TMPDIR/daemon.json"
    echo existing > "$BATS_TEST_TMPDIR/docker-compose"
    run run_infra
    [ "$status" -eq 0 ]
    [[ "$output" == *"daemon.json differs"* ]]
    grep -Fqx '{"log-opts":{"max-size":"100m"}}' "$BATS_TEST_TMPDIR/daemon.json"
    grep -Fqx existing "$BATS_TEST_TMPDIR/docker-compose"
}

@test "已有 Docker 使用 overlayfs 且没有 daemon.json 时，报告不匹配且不切换驱动" {
    mock_cmd dockerd 'exit 90'
    export SERVER='29.10.2 overlayfs /var/lib/docker json-file'
    run run_infra
    [ "$status" -ne 0 ]
    [[ "$output" == *"overlayfs"*"期望"*"overlay2"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/daemon.json" ]
    run grep -q '^systemctl restart' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "写入 daemon.json 后安装中断，重跑补齐 Docker" {
    export FAIL_INSTALL=1
    run run_infra
    [ "$status" -eq 100 ]
    [ -s "$BATS_TEST_TMPDIR/daemon.json" ]
    [ ! -e "$BATS_TEST_TMPDIR/installed" ]
    unset FAIL_INSTALL
    run run_infra
    [ "$status" -eq 0 ]
    [ -f "$BATS_TEST_TMPDIR/installed" ]
    [ "$(grep -c '^mv .*daemon.json$' "$TRACE")" -eq 1 ]
}

@test "Docker 就绪后中断，重跑仍执行用户组和 chrony 配置" {
    export FAIL_SYSCTL=1
    run run_infra
    [ "$status" -ne 0 ]
    [ -f "$BATS_TEST_TMPDIR/installed" ]
    unset FAIL_SYSCTL
    : > "$TRACE"
    run run_infra
    [ "$status" -eq 0 ]
    grep -Fqx 'usermod -aG docker -s /bin/bash deploy' "$TRACE"
    grep -Fqx 'server 169.254.169.123 prefer iburst minpoll 4 maxpoll 4' "$BATS_TEST_TMPDIR/cam-aws.conf"
}

@test "chrony 启动失败时退出，重跑只重试启动，不重装或重写配置" {
    export FAIL_CHRONY=1
    run run_infra
    [ "$status" -ne 0 ]
    [[ "$output" == *"journalctl -u chrony"* ]]
    [ -f "$BATS_TEST_TMPDIR/chrony.conf" ]

    unset FAIL_CHRONY
    : > "$TRACE"
    run run_infra
    [ "$status" -eq 0 ]
    grep -Fqx 'systemctl start chrony' "$TRACE"
    run grep -Eq '^(apt-get install .*chrony|install |mv |systemctl restart)' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "保留系统预装的 chrony" {
    echo existing > "$BATS_TEST_TMPDIR/chrony.conf"
    run run_infra
    [ "$status" -eq 0 ]
    grep -Fqx existing "$BATS_TEST_TMPDIR/chrony.conf"
    [ ! -e "$BATS_TEST_TMPDIR/cam-aws.conf" ]
    run grep -Eq '^(apt-get install|systemctl) .*chrony' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "wrong OS or unexpected arguments cannot trigger installation" {
    run run_infra --upgrade
    [ "$status" -ne 0 ]
    printf 'ID=ubuntu\nVERSION_ID=22.04\n' > "$BATS_TEST_TMPDIR/os-release"
    run run_infra
    [ "$status" -ne 0 ]
    [ ! -s "$TRACE" ]
}

@test "--check only inspects installed packages, daemon and plugins" {
    echo hold > "$BATS_TEST_TMPDIR/installed"
    echo '{}' > "$BATS_TEST_TMPDIR/daemon.json"
    run run_infra --check
    [ "$status" -eq 0 ]
    [[ "$output" == *"Docker verified: 29.10.2"* ]]
    [[ "$output" == *"daemon.json differs"* ]]
    run grep -Ev '^(cmp -s|dockerd --validate|systemctl is-active|docker (--host|compose version|buildx version))' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "verification rejects missing holds, invalid config, wrong version or storage" {
    echo install > "$BATS_TEST_TMPDIR/installed"
    run run_infra --check
    [ "$status" -ne 0 ]
    echo hold > "$BATS_TEST_TMPDIR/installed"
    export INVALID_CONFIG=1
    run run_infra --check
    [ "$status" -ne 0 ]
    unset INVALID_CONFIG
    for value in '27.5.1 overlay2 /var/lib/docker json-file' '29.10.2 overlayfs /var/lib/docker json-file'; do
        export SERVER="$value"
        run run_infra --check
        [ "$status" -ne 0 ]
        [[ "$output" == *"$value"*"期望"*"29.10.2 overlay2"* ]]
    done
}
