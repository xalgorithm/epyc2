#!/usr/bin/env bash
# Lets containerd pull from the in-cluster HTTP registry (NodePort 30500).
# Run as root on every Kubernetes node. Safe to re-run.
#
#   sudo ./containerd-trust-registry.sh [registry] [test-image]
#   sudo ./containerd-trust-registry.sh 192.168.0.32:30500 netscan-postgres:16.6-3
#
# It writes /etc/containerd/certs.d/<registry>/hosts.toml and sets the CRI
# registry config_path to exactly /etc/containerd/certs.d, then restarts
# containerd if that changed (running containers are not affected).
#
# Why exactly one directory: the containerd 2.x default is
# '/etc/containerd/certs.d:/etc/docker/certs.d'. With /etc/docker/certs.d
# absent, containerd 2.2.1's CRI image pulls ignored hosts.toml and kept
# using HTTPS ("server gave HTTP response to HTTPS client"), while
# `ctr --hosts-dir /etc/containerd/certs.d` pulled fine.

REGISTRY="${1:-192.168.0.32:30500}"
TEST_IMAGE="${2:-}"
CONFIG=/etc/containerd/config.toml
CERTS_DIR=/etc/containerd/certs.d

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        fail "run as root (sudo)"
    fi
}

ensure_config_path() {
    if [ ! -f "$CONFIG" ]; then
        fail "$CONFIG not found"
    fi
    # Line number of config_path inside the CRI registry table (v2 or v3 config).
    local line
    line="$(awk '
        /^[[:space:]]*\[/ { in_reg = ($0 ~ /cri.*\.registry\]/) }
        in_reg && /^[[:space:]]*config_path[[:space:]]*=/ { print NR; exit }
    ' "$CONFIG")"
    if [ -z "$line" ]; then
        fail "no config_path in the CRI registry table of $CONFIG; add config_path = '$CERTS_DIR' there by hand"
    fi
    if sed -n "${line}p" "$CONFIG" | grep -Eq "=[[:space:]]*[\"']$CERTS_DIR[\"'][[:space:]]*$"; then
        echo "CRI registry config_path already $CERTS_DIR (line $line)"
        CHANGED=0
        return 0
    fi
    echo "CRI registry config_path was: $(sed -n "${line}p" "$CONFIG" | sed 's/^[[:space:]]*//')"
    if ! cp -p "$CONFIG" "$CONFIG.bak.$(date +%Y%m%d%H%M%S)"; then
        fail "could not back up $CONFIG"
    fi
    if ! sed -i "${line}s#=.*#= '$CERTS_DIR'#" "$CONFIG"; then
        fail "could not set config_path in $CONFIG"
    fi
    echo "set CRI registry config_path = '$CERTS_DIR' (backup kept next to $CONFIG)"
    CHANGED=1
}

write_hosts_toml() {
    if ! mkdir -p "$CERTS_DIR/$REGISTRY"; then
        fail "could not create $CERTS_DIR/$REGISTRY"
    fi
    if ! cat > "$CERTS_DIR/$REGISTRY/hosts.toml" <<EOF
server = "http://$REGISTRY"

[host."http://$REGISTRY"]
  capabilities = ["pull", "resolve"]
EOF
    then
        fail "could not write $CERTS_DIR/$REGISTRY/hosts.toml"
    fi
    echo "wrote $CERTS_DIR/$REGISTRY/hosts.toml"
}

restart_containerd() {
    if [ "$CHANGED" -ne 1 ]; then
        return 0
    fi
    if ! systemctl restart containerd; then
        fail "containerd restart failed; restore the newest $CONFIG.bak.* and restart"
    fi
    sleep 3
    if ! systemctl is-active --quiet containerd; then
        fail "containerd is not active after restart; restore the newest $CONFIG.bak.*"
    fi
    echo "containerd restarted"
}

verify_pull() {
    if [ -z "$TEST_IMAGE" ]; then
        echo "no test image given; skipping pull check"
        return 0
    fi
    if ! command -v crictl >/dev/null 2>&1; then
        echo "crictl not found; skipping pull check"
        return 0
    fi
    if ! crictl --runtime-endpoint unix:///run/containerd/containerd.sock pull "$REGISTRY/$TEST_IMAGE"; then
        fail "test pull of $REGISTRY/$TEST_IMAGE failed"
    fi
    echo "OK: pulled $REGISTRY/$TEST_IMAGE"
}

CHANGED=0
check_root
ensure_config_path
write_hosts_toml
restart_containerd
verify_pull
