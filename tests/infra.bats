#!/usr/bin/env bats
# Exercise the complete single-file installer with no apt, sudo or daemon access.
load helpers

# Mock script bodies expand variables only when invoked.
# shellcheck disable=SC2016

setup() {
    setup_mock_bin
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
    for tool in bash cat cmp; do
        ln -s "$(command -v "$tool")" "$MOCK_BIN/$tool"
    done
    mock_cmd dpkg 'echo "${ARCH:-amd64}"'
    mock_cmd dpkg-query '
        if [[ $# == 2 ]]; then
            [[ -z "$BROKEN_DPKG" ]] || exit 2
            echo "docker-ce config-files"
            echo "runc not-installed"
            echo "docker-ce-cli-extra installed"
            echo "${PRESENT:-base-files} installed"
            exit 0
        fi
        while IFS== read -r pkg version; do
            if [[ "$3" == "$pkg" ]]; then
                echo "${WANT:-hold} ok installed $version"
                exit 0
            fi
        done < "$EXPECTED"
        exit 1'
    # Never execute the argument to sudo. Unknown operations fail the test.
    mock_cmd sudo '
        echo "$*" >> "$TRACE"
        case "$1" in
          cmp) cmp -s - "$BATS_TEST_TMPDIR/daemon.json" ;;
          test) [[ "$4" != "$EXISTING" && "$3:$4" != "-L:$DANGLING" ]] ;;
          tee) cat > "$BATS_TEST_TMPDIR/${2##*/}" ;;
          apt-get)
            if [[ "$*" == *--no-remove*chrony* ]]; then exit 100; fi
            if [[ "$*" == *--download-only* && -n "$NO_PACKAGE" ]]; then exit 100; fi
            ;;
          docker)
            if [[ "$2" == --host ]]; then
                echo "${SERVER:-29.10.2 overlayfs /var/lib/docker json-file}"
            fi
            ;;
          dockerd) [[ -z "$INVALID_CONFIG" ]] ;;
          systemctl|apt-mark|install|chmod|curl|sysctl|usermod|cp|sed|/etc/init.d/chrony) ;;
          *) exit 90 ;;
        esac'
    mock_cmd id 'echo "${CALLER:-deploy}"'
    mock_cmd chronyc 'true'
}

run_infra() {
    # A host Docker CLI or sudo must never leak into the test.
    PATH="$MOCK_BIN" bash "$BATS_TEST_TMPDIR/infra.sh" "$@"
}

@test "fresh Noble: prefetch all six exact pins, configure before install, hold and verify" {
    run run_infra
    [ "$status" -eq 0 ]
    [[ "$output" != *"daemon.json differs"* ]]
    pins=$(paste -sd ' ' "$EXPECTED")
    names=$(cut -d= -f1 "$EXPECTED" | paste -sd ' ' -)
    grep -Fqx "apt-get install --download-only -y --no-remove $pins" "$TRACE"
    grep -Fqx "apt-get install -y --no-remove $pins" "$TRACE"
    grep -Fqx "apt-mark hold $names" "$TRACE"
    awk '/--download-only/{dl=NR} /tee .*daemon.json/{cfg=NR}
         /^apt-get install -y --no-remove docker-ce=/{install=NR}
         END {exit !(dl && dl<cfg && cfg<install)}' "$TRACE"
    run grep -Eq 'unhold|allow-downgrades|autoremove|apt-get (upgrade|remove)|systemctl restart docker' "$TRACE"
    [ "$status" -eq 1 ]
    grep -Fq 'docker --host unix:///var/run/docker.sock info' "$TRACE"
    grep -Fq 'exec docker compose "$@"' "$BATS_TEST_TMPDIR/docker-compose"
    grep -Fqx 'usermod -aG docker -s /bin/bash deploy' "$TRACE"
    python3 - "$BATS_TEST_TMPDIR/daemon.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
assert cfg["features"]["containerd-snapshotter"] is True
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

@test "existing Docker or conflicting packages are left alone before apt or unhold" {
    for pkg in docker.io containerd runc $(cut -d= -f1 "$EXPECTED"); do
        export PRESENT="$pkg"
        run run_infra
        [ "$status" -ne 0 ]
        [[ "$output" == *"Found $pkg."* ]]
        [ ! -s "$TRACE" ]
    done
}

@test "existing data, socket, configuration and dangling links prevent a new install" {
    for path in /var/lib/docker /var/lib/containerd /run/docker.sock /etc/docker/daemon.json; do
        export EXISTING="$path"
        run run_infra
        [ "$status" -ne 0 ]
        [[ "$output" == *"$path"* ]]
    done
    unset EXISTING
    export DANGLING=/etc/docker/daemon.json
    run run_infra
    [ "$status" -ne 0 ]
    run grep -v '^test ' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "a broken package inventory fails closed" {
    export BROKEN_DPKG=1
    run run_infra
    [ "$status" -ne 0 ]
    [ ! -s "$TRACE" ]
}

@test "wrong OS or unexpected arguments cannot trigger installation" {
    run run_infra --upgrade
    [ "$status" -ne 0 ]
    printf 'ID=ubuntu\nVERSION_ID=22.04\n' > "$BATS_TEST_TMPDIR/os-release"
    run run_infra
    [ "$status" -ne 0 ]
    [ ! -s "$TRACE" ]
}

@test "missing pinned package stops before daemon configuration or installation" {
    export NO_PACKAGE=1
    run run_infra
    [ "$status" -eq 100 ]
    [ ! -e "$BATS_TEST_TMPDIR/daemon.json" ]
    run grep -Eq 'apt-mark|systemctl|^apt-get install -y --no-remove docker-ce=' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "--check only inspects installed packages, daemon and plugins" {
    echo '{}' > "$BATS_TEST_TMPDIR/daemon.json"
    run run_infra --check
    [ "$status" -eq 0 ]
    [[ "$output" == *"Docker verified: 29.10.2"* ]]
    [[ "$output" == *"daemon.json differs"* ]]
    run grep -Ev '^(cmp -s|dockerd --validate|systemctl is-active|docker (--host|compose version|buildx version))' "$TRACE"
    [ "$status" -eq 1 ]
}

@test "verification rejects missing holds, invalid config, wrong version or storage" {
    export WANT=install
    run run_infra --check
    [ "$status" -ne 0 ]
    unset WANT
    export INVALID_CONFIG=1
    run run_infra --check
    [ "$status" -ne 0 ]
    unset INVALID_CONFIG
    for value in '27.5.1 overlayfs /var/lib/docker json-file' '29.10.2 overlay2 /var/lib/docker json-file'; do
        export SERVER="$value"
        run run_infra --check
        [ "$status" -ne 0 ]
        [[ "$output" == *"Unexpected Docker"* ]]
    done
}
