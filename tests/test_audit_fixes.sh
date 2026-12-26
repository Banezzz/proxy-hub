#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

require_bwrap
require_command jq
require_command openssl

SANDBOX_BASE="$TEST_DIR/.tmp"
mkdir -p -- "$SANDBOX_BASE"

run_scenario() {
    local name="$1"
    local tmp
    tmp=$(mktemp -d "$SANDBOX_BASE/proxy-hub-test.audit.${name}.XXXXXXXX")
    register_cleanup_dir "$tmp"
    mkdir -p -- "$tmp/nodes" "$tmp/xray" "$tmp/singbox" "$tmp/state" "$tmp/bin" "$tmp/root"
    local script="$tmp/scenario.sh"
    {
        cat <<'HEADER'
#!/usr/bin/env bash
set -euo pipefail
export PROXY_HUB_TESTING=1
export CURRENT_LANG=en
export HOME=/srv/root
export PATH="/srv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
source /mnt/tests/lib/common.sh
load_modules() {
    source /mnt/lib/00_security_state.sh
    source /mnt/lib/10_runtime_platform_ui.sh
    source /mnt/lib/15_xray_release.sh
    source /mnt/lib/20_installers_restart.sh
    source /mnt/lib/30_provision_network.sh
    source /mnt/lib/40_config_share.sh
    source /mnt/lib/50_node_commands.sh
    source /mnt/lib/60_system_tools.sh
    source /mnt/lib/70_ports_logs.sh
    source /mnt/lib/80_timesync.sh
    trap - EXIT INT TERM HUP
    NODES_DIR=/srv/nodes
    XRAY_CONF=/srv/xray/config.json
    SINGBOX_CONF=/srv/singbox/config.json
    NETSTACK_FILE=/srv/state/netstack
    ENCRYPTION_KEY_FILE=/srv/root/.reality_vision_key
    CACHE_FILE=/srv/root/.sni_latency_cache
    UPGRADE_STATE_FILE=/srv/root/.proxy_hub_upgrade
    HY2_CERT_DIR=/srv/state/hy2_certs
    ANYTLS_CERT_DIR=/srv/state/anytls_certs
    PROXY_HUB_STATE_DIR=/srv/state/proxy-hub
    PROXY_HUB_STATE_CONFIG_DIR=/srv/state/etc-proxy-hub
    mkdir -p -- "$NODES_DIR" "$(dirname "$XRAY_CONF")" "$(dirname "$SINGBOX_CONF")" "$HY2_CERT_DIR" "$ANYTLS_CERT_DIR"
}
HEADER
        cat
    } >"$script"
    chmod +x "$script"

    if ! bwrap \
        --ro-bind / / \
        --dev-bind /dev /dev \
        --proc /proc \
        --tmpfs /tmp \
        --tmpfs /root \
        --tmpfs /run \
        --unshare-net \
        --die-with-parent \
        --ro-bind "$REPO_ROOT" /mnt \
        --bind "$tmp" /srv \
        -- bash /srv/scenario.sh; then
        fail "audit fix scenario failed: $name"
    fi
    pass "$name"
}

run_scenario safe-read-tilde-password <<'SCENARIO'
load_modules
cat >"$NODES_DIR/hy2_tilde.env" <<'EOF'
NODE_NAME=hy2_tilde
PROTOCOL_TYPE=hysteria2
PORT=8443
SNI=example.com
HY2_PASSWORD=pass~with~tilde_123
EOF
assert_eq "pass~with~tilde_123" "$(safe_read_config_value "$NODES_DIR/hy2_tilde.env" "HY2_PASSWORD")" \
    "safe_read_config_value preserves tilde characters"
safe_load_node_config "$NODES_DIR/hy2_tilde.env"
assert_eq "pass~with~tilde_123" "$HY2_PASSWORD" "safe_load_node_config loads tilde password"
assert_eq "" "$(safe_read_config_value "$NODES_DIR/hy2_tilde.env" "MISSING_KEY")" "missing key reads empty"
printf 'BAD_VAL=foo;bar\n' >>"$NODES_DIR/hy2_tilde.env"
assert_eq "" "$(safe_read_config_value "$NODES_DIR/hy2_tilde.env" "BAD_VAL")" "semicolon remains rejected"
SCENARIO

run_scenario safe-load-anytls-padding <<'SCENARIO'
load_modules
cat >"$NODES_DIR/anytls_pad.env" <<'EOF'
NODE_NAME=anytls_pad
PROTOCOL_TYPE=anytls
PORT=9443
SNI=example.com
ANYTLS_PASSWORD=anytls_secret_123
ANYTLS_PADDING_B64=c3RvcD04CjA9MzAtMzAK
EOF
safe_load_node_config "$NODES_DIR/anytls_pad.env"
assert_eq "c3RvcD04CjA9MzAtMzAK" "$ANYTLS_PADDING_B64" "safe_load_node_config loads ANYTLS_PADDING_B64"
SCENARIO

run_scenario encryption-key-not-in-argv <<'SCENARIO'
load_modules
setup_encryption_key
assert_eq "600" "$(stat -c %a "$ENCRYPTION_KEY_FILE")" "key file has 0600 permissions"
key_val=$(cat "$ENCRYPTION_KEY_FILE")

# Legacy ciphertext encrypted with -pass pass:$key must still decrypt cleanly.
legacy_ct=$(printf '%s' "legacy-secret-value" | openssl enc -aes-256-cbc -pbkdf2 -a -A -pass "pass:$key_val" 2>/dev/null)
assert_eq "legacy-secret-value" "$(decrypt_value "$legacy_ct")" "decrypt_value stays compatible with existing ciphertexts"

# Wrap openssl to verify no argv entry contains the raw key.
cat >/srv/bin/openssl <<'WRAP'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /srv/openssl.argv.log
exec /usr/bin/openssl "$@"
WRAP
chmod 755 /srv/bin/openssl

ct=$(encrypt_value "-n-leading-flag-secret")
assert_eq "-n-leading-flag-secret" "$(decrypt_value "$ct")" "leading-flag plaintext round-trips"
if grep -Fq -- "$key_val" /srv/openssl.argv.log; then
    fail "raw encryption key leaked into openssl argv"
fi
assert_contains "$(cat /srv/openssl.argv.log)" "file:$ENCRYPTION_KEY_FILE" "openssl receives key via file: source"
SCENARIO

echo "All audit-fix contract tests passed."
