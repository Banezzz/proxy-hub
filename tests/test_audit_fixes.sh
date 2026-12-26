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
    SINGBOX_DIR=/srv/singbox
    SINGBOX_CONF=/srv/singbox/config.json
    SINGBOX_CERT_DIR=/srv/singbox/certs
    NETSTACK_FILE=/srv/state/netstack
    ENCRYPTION_KEY_FILE=/srv/root/.reality_vision_key
    CACHE_FILE=/srv/root/.sni_latency_cache
    UPGRADE_STATE_FILE=/srv/root/.proxy_hub_upgrade
    PROXY_HUB_STATE_DIR=/srv/state/proxy-hub
    PROXY_HUB_STATE_CONFIG_DIR=/srv/state/etc-proxy-hub
    mkdir -p -- "$NODES_DIR" "$(dirname "$XRAY_CONF")" "$SINGBOX_DIR" "$SINGBOX_CERT_DIR"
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

run_scenario atomic-config-validation <<'SCENARIO'
load_modules

# Seed known-good live configs.
printf '{"live":"xray-good"}\n' >"$XRAY_CONF"
printf '{"live":"singbox-good"}\n' >"$SINGBOX_CONF"

# Fake xray supporting `run -test -config` and rejecting when FAKE_XRAY_FAIL=1.
cat >/srv/bin/fake-xray <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /srv/xray-validate.log
if [[ "$1" == "run" && "$2" == "-test" && "$3" == "-config" ]]; then
    [[ "${FAKE_XRAY_FAIL:-0}" == "1" ]] && { echo "bad xray config" >&2; exit 1; }
    exit 0
fi
if [[ "$1" == "help" ]]; then
    exit 0
fi
exit 1
EOF
chmod 755 /srv/bin/fake-xray
XRAY_BIN=/srv/bin/fake-xray

cat >/srv/bin/fake-singbox <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /srv/singbox-validate.log
if [[ "$1" == "check" && "$2" == "-c" ]]; then
    [[ "${FAKE_SB_FAIL:-0}" == "1" ]] && { echo "bad singbox config" >&2; exit 1; }
    exit 0
fi
exit 0
EOF
chmod 755 /srv/bin/fake-singbox
SINGBOX_BIN=/srv/bin/fake-singbox

cat >"$NODES_DIR/v1.env" <<'EOF'
NODE_NAME=v1
PROTOCOL_TYPE=vision
PORT=443
UUID=11111111-1111-1111-1111-111111111111
SNI=www.microsoft.com
PRIVATE_KEY=privkey123
PUBLIC_KEY=pubkey123
SHORT_ID=abcd1234
EOF

cat >"$NODES_DIR/at1.env" <<'EOF'
NODE_NAME=at1
PROTOCOL_TYPE=anytls
PORT=8443
SNI=example.com
ANYTLS_PASSWORD=anytls_secret
EOF
printf 'cert' >"$SINGBOX_CERT_DIR/at1.crt"
printf 'key' >"$SINGBOX_CERT_DIR/at1.key"

# Validation failure must not overwrite live XRAY_CONF or SINGBOX_CONF.
if FAKE_XRAY_FAIL=1 write_config; then
    fail "write_config should fail when xray validation fails"
fi
assert_eq '{"live":"xray-good"}' "$(cat "$XRAY_CONF")" "live XRAY_CONF preserved on validation failure"

if FAKE_SB_FAIL=1 write_singbox_config; then
    fail "write_singbox_config should fail when sing-box check fails"
fi
assert_eq '{"live":"singbox-good"}' "$(cat "$SINGBOX_CONF")" "live SINGBOX_CONF preserved on validation failure"

# Successful validation uses `xray run -test -config` and atomically replaces live configs.
FAKE_XRAY_FAIL=0 write_config
assert_contains "$(cat /srv/xray-validate.log)" "run -test -config" "validate_xray_config prefers run -test"
assert_eq "443" "$(jq -r '.inbounds[0].port' "$XRAY_CONF")" "XRAY_CONF replaced atomically on success"

FAKE_SB_FAIL=0 write_singbox_config
assert_eq "8443" "$(jq -r '.inbounds[0].listen_port' "$SINGBOX_CONF")" "SINGBOX_CONF replaced atomically on success"
SCENARIO

run_scenario singbox-sync-zero-hop-failure <<'SCENARIO'
load_modules
SINGBOX_BIN=/srv/bin/nonexistent-singbox
hy2_hop_sync() { return 1; }
if singbox_sync; then
    fail "singbox_sync should fail when hy2_hop_sync fails with zero sing-box nodes"
fi
SCENARIO

run_scenario install-ipstack-rollback <<'SCENARIO'
load_modules
is_root() { return 0; }
install_deps() { :; }
netstack_save "dual"
printf '# timestamp: %s\nwww.example.com 25\n' "$(date +%s)" >"$CACHE_FILE"

# Invalid node name fails mid-install; previous netstack must be restored.
if ipstack=v6 name='bad name!' cmd_install; then
    fail "cmd_install should fail on invalid node name"
fi
assert_eq "dual" "$(netstack_mode)" "failed cmd_install restores previous netstack mode"
assert_not_exists "$CACHE_FILE" "netstack change clears stale SNI cache"

# netstack_apply clears stale SNI cache when changing mode.
printf '# timestamp: %s\nwww.example.com 25\n' "$(date +%s)" >"$CACHE_FILE"
netstack_apply "v4"
assert_eq "v4" "$(netstack_mode)" "netstack_apply switches to v4"
assert_not_exists "$CACHE_FILE" "netstack_apply clears stale SNI cache"
SCENARIO

run_scenario sni-cache-netstack-and-duplicates <<'SCENARIO'
load_modules

# 1. Cache tagged with v4 must not load when mode is v6.
netstack_save "v4"
declare -A save_map=(["example.com"]=42)
save_latency_cache save_map

declare -A loaded_v4=()
load_latency_cache loaded_v4
assert_eq "42" "${loaded_v4[example.com]:-}" "cache loads under matching netstack mode"

netstack_save "v6"
declare -A loaded_v6=()
if load_latency_cache loaded_v6; then
    fail "load_latency_cache should reject cache from a different netstack mode"
fi

# 2. Duplicate domains in SNI_LIST must finish promptly instead of looping forever.
test_domain_to_file() {
    local domain="$1" dir="$2"
    printf '18\n' > "${dir}/${domain}"
}
SNI_LIST=("dup.example.com" "dup.example.com" "other.example.com")
declare -A dup_lat=()
test_domains_parallel dup_lat
assert_eq "18" "${dup_lat[dup.example.com]:-}" "duplicate domain result recorded without hanging"
assert_eq "18" "${dup_lat[other.example.com]:-}" "distinct domain result recorded"
SCENARIO

run_scenario input-validation-anytls-and-swap <<'SCENARIO'
load_modules

# AnyTLS password validation rejects short or URI/config-unsafe characters.
if atpwd="short" gen_anytls_password; then
    fail "gen_anytls_password should reject password shorter than 8 chars"
fi
if atpwd="bad@pass#word!" gen_anytls_password; then
    fail "gen_anytls_password should reject URI/config-unsafe characters"
fi
atpwd="Valid_Pass~2026" gen_anytls_password
assert_eq "Valid_Pass~2026" "$ANYTLS_PASSWORD" "gen_anytls_password accepts valid URI-safe password"

# swap_create rejects non-numeric and out-of-range sizes before running swapoff/fallocate.
swapoff() { fail "swapoff should not be called for invalid swap size"; }
if printf 'abc\n' | swap_create; then
    fail "swap_create should reject non-numeric input"
fi
if printf '0\n' | swap_create; then
    fail "swap_create should reject zero size"
fi
if printf '999999\n' | swap_create; then
    fail "swap_create should reject oversized swap"
fi
SCENARIO

run_scenario cmd-edit-xray-rollback <<'SCENARIO'
load_modules
cat >"$NODES_DIR/v1.env" <<'EOF'
NODE_NAME=v1
PROTOCOL_TYPE=vision
PORT=443
UUID=11111111-1111-1111-1111-111111111111
SNI=www.microsoft.com
PRIVATE_KEY=privkey123
PUBLIC_KEY=pubkey123
SHORT_ID=abcd1234
EOF
XRAY_BIN=/srv/bin/nonexistent-xray
write_config
assert_eq "443" "$(jq -r '.inbounds[0].port' "$XRAY_CONF")" "initial XRAY_CONF has port 443"

cat >/srv/run_edit.sh <<'INNER'
#!/usr/bin/env bash
set -euo pipefail
export PROXY_HUB_TESTING=1 CURRENT_LANG=en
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
SINGBOX_DIR=/srv/singbox
SINGBOX_CONF=/srv/singbox/config.json
SINGBOX_CERT_DIR=/srv/singbox/certs
XRAY_BIN=/srv/bin/nonexistent-xray
is_root() { return 0; }
select_node() { CURRENT_NODE_NAME=v1; return 0; }
prompt_port() { printf '8443\n'; }
sleep() { :; }
show_proxy_service_failure_logs() { :; }
service_restart() { printf 'restart:%s\n' "$1" >> /srv/edit.log; return 0; }
service_is_active() { return 1; }
cmd_edit
INNER
chmod 755 /srv/run_edit.sh

# Choose option 1 (change port -> 8443), then 0 (save & apply).
edit_rc=0
printf '1\n0\n' | script -qefc '/srv/run_edit.sh' /dev/null >/srv/edit.out 2>&1 || edit_rc=$?
if [[ "$edit_rc" -eq 0 ]]; then
    fail "cmd_edit should return non-zero when xray fails active check"
fi
assert_eq "443" "$(safe_read_config_value "$NODES_DIR/v1.env" "PORT")" "failed cmd_edit restores .env PORT"
assert_eq "443" "$(jq -r '.inbounds[0].port' "$XRAY_CONF")" "failed cmd_edit restores XRAY_CONF port"
SCENARIO

run_scenario status-health-list-fixes <<'SCENARIO'
load_modules

# 1. cmd_list decrypts encrypted secrets instead of printing U2FsdGVk...
setup_encryption_key
enc_uuid=$(encrypt_value "12345678-1111-2222-3333-444444444444")
cat >"$NODES_DIR/enc_v.env" <<EOF
NODE_NAME=enc_v
PROTOCOL_TYPE=vision
PORT=443
UUID=$enc_uuid
SNI=www.microsoft.com
EOF
cat >"$NODES_DIR/xonly.env" <<'EOF'
NODE_NAME=xonly
PROTOCOL_TYPE=xhttp
XHTTP_PORT=8443
XHTTP_PATH=/x1
UUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
SNI=www.apple.com
EOF
cat >"$NODES_DIR/ss1.env" <<'EOF'
NODE_NAME=ss1
PROTOCOL_TYPE=shadowsocks
PORT=9000
SS_METHOD=2022-blake3-aes-128-gcm
SS_PASSWORD=plain_ss_secret_123
EOF

list_out=$(cmd_list)
assert_contains "$list_out" "12345678..." "cmd_list shows decrypted UUID prefix"
if [[ "$list_out" == *"U2FsdGVk"* ]]; then
    fail "cmd_list must not print raw ciphertext"
fi

# 2. cmd_status shows XHTTP port for xhttp-only nodes.
service_is_active() { return 0; }
service_status() { :; }
ss() {
    case "$*" in
        *"-tn state established"*)
            printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\n'
            ;;
        *"-lnt"*)
            printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n'
            printf 'LISTEN 0 128 0.0.0.0:8443 0.0.0.0:*\n'
            printf 'LISTEN 0 128 0.0.0.0:9000 0.0.0.0:*\n'
            ;;
        *"-lnu"*)
            printf 'UNCONN 0 0 0.0.0.0:9000 0.0.0.0:*\n'
            ;;
    esac
}
status_out=$(cmd_status)
assert_contains "$status_out" "xonly (XHTTP Port 8443):" "cmd_status displays XHTTP_PORT for xhttp-only node"

# 3. cmd_health verifies Shadowsocks TCP and UDP listeners and passes netstack family to openssl.
netstack_save "v4"
core_baseline_gaps() { :; }
cat >/srv/bin/openssl <<'WRAP'
#!/usr/bin/env bash
if [[ "$1" == "s_client" && "$2" == "-help" ]]; then
    printf '%s\n' "-tls1_3"
    exit 0
fi
printf '%s\n' "$*" >> /srv/health-openssl.log
exit 0
WRAP
chmod 755 /srv/bin/openssl
health_out=$(cmd_health)
assert_contains "$health_out" "Shadowsocks TCP port 9000 is listening" "cmd_health checks Shadowsocks TCP"
assert_contains "$health_out" "Shadowsocks UDP port 9000 is listening" "cmd_health checks Shadowsocks UDP"
assert_contains "$(cat /srv/health-openssl.log)" "-4" "cmd_health passes netstack family flag"
assert_contains "$(cat /srv/health-openssl.log)" "-tls1_3" "cmd_health passes TLS 1.3 flag"
SCENARIO

run_scenario main-menu-resilience-and-multicore <<'SCENARIO'
load_modules
# Load only show_menu/main_menu/cmd_tools definitions from 90_main.sh without running dispatch.
source <(sed '/^# ============== 主入口 ==============/,$d' /mnt/lib/90_main.sh)

clear() { :; }
upgrade_startup_prompt() { :; }

# 1. With only a sing-box node running and xray stopped, menu status must show green ●.
cat >"$NODES_DIR/hy1.env" <<'EOF'
NODE_NAME=hy1
PROTOCOL_TYPE=hysteria2
PORT=8443
SNI=example.com
HY2_PASSWORD=secret_password_123
EOF
service_is_active() { [[ "$1" == "$SINGBOX_SERVICE" ]]; }
menu_out=$(show_menu)
assert_contains "$menu_out" "●" "show_menu shows active green indicator for sing-box-only setup"

# 2. Under set -e, a failing command (cmd_list returning 1) must return to main_menu instead of exiting.
cmd_list() { echo "LIST_FAILED"; return 1; }
loop_out=$(printf '5\n\n0\n' | main_menu)
assert_contains "$loop_out" "LIST_FAILED" "main_menu invokes failing command"
assert_contains "$loop_out" "Bye!" "main_menu survives non-zero command under set -e and reaches exit 0"
SCENARIO

run_scenario multi-protocol-port-manager-and-singbox-logs <<'SCENARIO'
load_modules

cat >"$NODES_DIR/v1.env" <<'EOF'
NODE_NAME=v1
PROTOCOL_TYPE=vision
PORT=443
UUID=11111111-1111-1111-1111-111111111111
SNI=www.microsoft.com
PRIVATE_KEY=privkey123
PUBLIC_KEY=pubkey123
SHORT_ID=abcd1234
EOF
cat >"$NODES_DIR/ss1.env" <<'EOF'
NODE_NAME=ss1
PROTOCOL_TYPE=shadowsocks
PORT=9000
SS_METHOD=2022-blake3-aes-128-gcm
SS_PASSWORD=plain_ss_secret_123
EOF
XRAY_BIN=/srv/bin/nonexistent-xray
is_port_free() { return 0; }
sleep() { :; }
service_restart() { printf 'restart:%s\n' "$1" >> /srv/ports.log; return 0; }
service_is_active() { return 0; }
open_firewall_port() { printf 'fw:%s:%s\n' "$1" "${2:-both}" >> /srv/ports.log; }

# 1. Updating v1 port must leave ss1 untouched, update XRAY_CONF, and open TCP only.
change_node_port v1 2443
assert_eq "2443" "$(safe_read_config_value "$NODES_DIR/v1.env" "PORT")" "v1 PORT updated"
assert_eq "9000" "$(safe_read_config_value "$NODES_DIR/ss1.env" "PORT")" "ss1 PORT untouched"
assert_eq "2443" "$(jq -r '.inbounds[] | select(.protocol=="vless") | .port' "$XRAY_CONF")" "XRAY_CONF v1 port updated"
assert_eq "9000" "$(jq -r '.inbounds[] | select(.protocol=="shadowsocks") | .port' "$XRAY_CONF")" "XRAY_CONF ss1 port preserved"
assert_contains "$(cat /srv/ports.log)" "fw:2443:tcp" "Vision node opens TCP-only firewall rule"

# 2. Failed xray active check rolls back v1 PORT and XRAY_CONF.
service_is_active() { return 1; }
if change_node_port v1 3443; then
    fail "change_node_port should fail when xray does not become active"
fi
assert_eq "2443" "$(safe_read_config_value "$NODES_DIR/v1.env" "PORT")" "failed port change restores v1 PORT"
assert_eq "2443" "$(jq -r '.inbounds[] | select(.protocol=="vless") | .port' "$XRAY_CONF")" "failed port change restores XRAY_CONF"

# 3. cmd_logs exposes sing-box logs (option 3).
clear() { :; }
INIT_SYSTEM=systemd
journalctl() { printf 'journal:%s\n' "$*"; }
logs_out=$(printf '3\n\n0\n' | cmd_logs)
assert_contains "$logs_out" "sing-box" "cmd_logs menu includes sing-box"
assert_contains "$logs_out" "journal:-u sing-box" "cmd_logs reads sing-box journal"
SCENARIO

run_scenario standalone-tools-dispatch <<'SCENARIO'
load_modules

cat >/srv/root/proxy-hub.sh <<'EOF'
#!/usr/bin/env bash
printf 'DISPATCH:%s\n' "$*"
EOF
chmod 755 /srv/root/proxy-hub.sh

install_standalone_tools /srv/tools-bin /srv/root/proxy-hub.sh
assert_eq "DISPATCH:info" "$(/srv/tools-bin/xray-info)" "xray-info dispatches to proxy-hub.sh info"
assert_eq "DISPATCH:ports" "$(/srv/tools-bin/xray-ports)" "xray-ports dispatches to proxy-hub.sh ports"
assert_eq "DISPATCH:logs" "$(/srv/tools-bin/xray-logs)" "xray-logs dispatches to proxy-hub.sh logs"
assert_eq "DISPATCH:fail2ban" "$(/srv/tools-bin/xray-f2b)" "xray-f2b dispatches to proxy-hub.sh fail2ban"
assert_eq "DISPATCH:timesync" "$(/srv/tools-bin/xray-timesync)" "xray-timesync dispatches to proxy-hub.sh timesync"
[[ -L /srv/tools-bin/proxy-hub ]] || fail "proxy-hub symlink should be created"
SCENARIO

run_scenario uninstall-local-only-and-complete-cleanup <<'SCENARIO'
load_modules
XRAY_BIN=/srv/bin/xray
SINGBOX_BIN=/srv/bin/sing-box
LANG_FILE=/srv/root/.lang
GEODATA_HELPER=/srv/bin/proxy-hub-geodata-update
XRAY_RESTART_CONF=/srv/state/etc-proxy-hub/xray-restart.conf
SERVICE_HARDENING_STATE_DIR=/srv/state/proxy-hub
mkdir -p -- "$SERVICE_HARDENING_STATE_DIR" "$(dirname "$XRAY_RESTART_CONF")"

touch "$XRAY_BIN" "${XRAY_BIN}.bak-v1.0.0-20260101-000000" "$XRAY_CONF" \
    "$SINGBOX_BIN" "${SINGBOX_BIN}.bak-v1.0.0-20260101-000000" "$SINGBOX_CONF" \
    "$NODES_DIR/n1.env" "$LANG_FILE" "$NETSTACK_FILE" "$CACHE_FILE" \
    "$ENCRYPTION_KEY_FILE" "$UPGRADE_STATE_FILE" "$GEODATA_HELPER" "$XRAY_RESTART_CONF"

remove_xray_restart_schedule() { :; }
service_stop() { :; }
service_disable() { :; }
hy2_hop_remove() { :; }
service_hardening_remove() { :; }
systemctl() { :; }
secure_curl() { fail "cmd_uninstall must never fetch or run remote uninstall scripts"; }
curl() { fail "cmd_uninstall must never call curl"; }

cmd_uninstall

for p in "$XRAY_BIN" "${XRAY_BIN}.bak-v1.0.0-20260101-000000" "$XRAY_CONF" \
    "$SINGBOX_BIN" "${SINGBOX_BIN}.bak-v1.0.0-20260101-000000" "$SINGBOX_DIR" \
    "$NODES_DIR" "$LANG_FILE" "$NETSTACK_FILE" "$CACHE_FILE" \
    "$ENCRYPTION_KEY_FILE" "$UPGRADE_STATE_FILE" "$GEODATA_HELPER" \
    "$XRAY_RESTART_CONF" "$SERVICE_HARDENING_STATE_DIR"; do
    assert_not_exists "$p"
done
SCENARIO

run_scenario upgrade-apply-env-and-skip-marker <<'SCENARIO'
load_modules
SERVICE_HARDENING_STATE_DIR=/srv/state/proxy-hub
mkdir -p -- "$SERVICE_HARDENING_STATE_DIR"

cmd_xray_update() { printf 'xray:%s:%s:%s\n' "${XRAY_CHANNEL:-}" "${XRAY_VERSION:-}" "${xray_version:-}" >> /srv/upg.log; }
singbox_install_release() { printf 'sb:%s:%s:%s\n' "$1" "${SINGBOX_VERSION:-}" "${singbox_version:-}" >> /srv/upg.log; }
service_hardening_ensure() { printf 'harden:%s\n' "$1" >> /srv/upg.log; return 0; }

# 1. Pinned version env vars in caller shell must not hijack upgrade_apply core updates.
XRAY_VERSION=v1.0.0 xray_version=v1.0.0 SINGBOX_VERSION=1.0.0 singbox_version=1.0.0 \
    upgrade_apply core.xray core.singbox
assert_contains "$(cat /srv/upg.log)" "xray:stable::" "upgrade_apply clears XRAY_VERSION overrides"
assert_contains "$(cat /srv/upg.log)" "sb:update::" "upgrade_apply clears SINGBOX_VERSION overrides"

# 2. A service with a .skip marker must not be re-attempted during svc.hardening.
: >"$(service_hardening_skip_marker "$SINGBOX_SERVICE")"
upgrade_apply svc.hardening
assert_contains "$(cat /srv/upg.log)" "harden:xray" "unskipped service is hardened"
if grep -Fq "harden:sing-box" /srv/upg.log; then
    fail "service with .skip marker must not be re-attempted by upgrade_apply"
fi
SCENARIO

echo "All audit-fix contract tests passed."
