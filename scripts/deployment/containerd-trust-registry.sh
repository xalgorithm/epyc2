#!/usr/bin/env bash
# Lets containerd pull from the in-cluster HTTP registry (NodePort 30500).
# Run as root on every Kubernetes node. Safe to re-run.
#
#   sudo ./containerd-trust-registry.sh [registry] [test-image]
#   sudo ./containerd-trust-registry.sh 192.168.0.32:30500 netscan-postgres:16.6-2
#
# It writes /etc/containerd/certs.d/<registry>/hosts.toml and, only if the
# CRI registry config_path is empty, points it at /etc/containerd/certs.d and
# restarts containerd (running containers are not affected).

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
    if grep -Eq '^\s*config_path\s*=\s*["'\''][^"'\'']+["'\'']' "$CONFIG"; then
        echo "config_path already set:"
        grep -En '^\s*config_path\s*=' "$CONFIG"
        CHANGED=0
        return 0
    fi
    if ! grep -Eq '^\s*config_path\s*=\s*(""|'\'''\'')' "$CONFIG"; then
        fail "no config_path line in $CONFIG; add config_path = \"$CERTS_DIR\" under the CRI registry section by hand"
    fi
    if ! cp -p "$CONFIG" "$CONFIG.bak.$(date +%Y%m%d%H%M%S)"; then
        fail "could not back up $CONFIG"
    fi
    if ! sed -Ei "s#^(\s*config_path\s*=\s*)(\"\"|'')#\1\"$CERTS_DIR\"#" "$CONFIG"; then
        fail "could not set config_path in $CONFIG"
    fi
    echo "set config_path = \"$CERTS_DIR\" (backup kept next to $CONFIG)"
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
