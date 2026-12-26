# ============== 系统工具菜单 ==============

cmd_tools() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo -e "${GREEN}                     $(msg tools_menu)${NC}"
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo ""
        echo -e "  ${BLUE}[网络优化]${NC}"
        echo -e "  ${GREEN}1.${NC} $(msg menu_warp)"
        echo -e "  ${GREEN}2.${NC} $(msg menu_bbr)"
        echo ""
        echo -e "  ${BLUE}[系统管理]${NC}"
        echo -e "  ${GREEN}3.${NC} $(msg menu_swap)"
        echo -e "  ${GREEN}4.${NC} $(msg menu_fail2ban)"
        echo -e "  ${GREEN}5.${NC} $(msg menu_timesync)"
        echo ""
        echo -e "  ${BLUE}[服务管理]${NC}"
        echo -e "  ${GREEN}6.${NC} 端口管理 (Ports)"
        echo -e "  ${GREEN}7.${NC} 日志查看 (Logs)"
        echo -e "  ${GREEN}8.${NC} $(msg xray_restart_title)"
        echo -e "  ${GREEN}9.${NC} $(msg xray_release_title)"
        echo -e "  ${GREEN}10.${NC} sing-box $(t2 "版本 / 更新" "Version / Update")"
        echo ""
        echo -e "  ${BLUE}[其他]${NC}"
        echo -e "  ${GREEN}11.${NC} 安装独立工具命令"
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        echo -e "  ${RED}0.${NC} Back / 返回"
        echo ""
        echo -n "  $(msg menu_choice) [0-11]: "
        read -r choice || return

        case "$choice" in
            1) cmd_warp || true ;;
            2) cmd_bbr || true ;;
            3) cmd_swap || true ;;
            4) cmd_fail2ban || true ;;
            5) cmd_timesync || true ;;
            6) cmd_ports || true ;;
            7) cmd_logs || true ;;
            8) cmd_xray_restart || true ;;
            9) cmd_xray_release_menu || true ;;
            10) cmd_singbox_release_menu || true ;;
            11)
                install_standalone_tools || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            0) return ;;
            *) ;;
        esac
    done
}

# ============== 主菜单 ==============

show_menu() {
    clear
    local status_icon node_count x_nodes s_nodes x_up=0 s_up=0
    node_count=$(count_nodes)
    x_nodes=$(xray_node_count)
    s_nodes=$(singbox_node_count)
    service_is_active xray && x_up=1
    service_is_active "$SINGBOX_SERVICE" && s_up=1
    if ((x_nodes == 0 && s_nodes == 0)); then
        if ((x_up || s_up)); then
            status_icon="${GREEN}●${NC}"
        else
            status_icon="${RED}○${NC}"
        fi
    elif (((x_nodes == 0 || x_up) && (s_nodes == 0 || s_up))); then
        status_icon="${GREEN}●${NC}"
    elif (((x_nodes > 0 && x_up) || (s_nodes > 0 && s_up))); then
        status_icon="${YELLOW}◐${NC}"
    else
        status_icon="${RED}○${NC}"
    fi

    echo ""
    echo -e "${CYAN}╔═══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}         ${YELLOW}$(msg menu_title)${NC}              ${CYAN}║${NC}"
    echo -e "${CYAN}╠═══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${CYAN}║${NC}                                                               ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}1.${NC} $(msg menu_install) (Add Node)                                  ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}2.${NC} $(msg menu_info)                                          ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}3.${NC} $(msg menu_qr)                                            ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}4.${NC} $(msg menu_status)  [$status_icon] (${node_count} nodes)                         ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}5.${NC} List Nodes / 列出节点                                     ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}6.${NC} Remove Node / 删除节点                                    ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}E.${NC} Edit Node / 编辑节点                                      ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}7.${NC} $(msg menu_restart)                                            ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}8.${NC} $(msg menu_test_sni)                                      ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${GREEN}9.${NC} $(msg menu_health)                                             ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}                                                               ${CYAN}║${NC}"
    echo -e "${CYAN}╠═══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${CYAN}║${NC}   ${BLUE}I.${NC} $(msg update_ip) / 更新节点 IP                                ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${BLUE}N.${NC} $(msg netstack_title)                                     ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${BLUE}T.${NC} $(msg menu_tools) (WARP/BBR/Swap/Fail2ban/TimeSync)          ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${BLUE}P.${NC} $(t2 "协议 / 内核升级向导                                      " \
        "Protocol / core upgrade wizard                           ")${CYAN}║${NC}"
    echo -e "${CYAN}╠═══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${CYAN}║${NC}                                                               ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${MAGENTA}L.${NC} $(msg menu_lang)                                            ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${YELLOW}U.${NC} $(msg menu_uninstall) (All)                                     ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${RED}0.${NC} $(msg menu_exit)                                                ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}                                                               ${CYAN}║${NC}"
    echo -e "${CYAN}╚═══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

main_menu() {
    # 旧版脚本留下的节点或内核有可升级项时，进菜单前先提示一次。
    upgrade_startup_prompt

    while true; do
        show_menu
        echo -n "   $(msg menu_choice) [0-9,E,I,N,T,P,L,U]: "
        read -r choice
        echo ""

        case "$choice" in
            1)
                cmd_install || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            2)
                cmd_info || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            3)
                cmd_qr || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            4)
                cmd_status || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            5)
                cmd_list || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            6)
                cmd_remove || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            7)
                cmd_restart || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            8)
                cmd_test_sni || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            9)
                cmd_health || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            [Ee])
                cmd_edit || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            [Ii])
                cmd_update_ip || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            [Nn])
                cmd_netstack || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            [Tt])
                cmd_tools || true
                ;;
            [Pp])
                cmd_upgrade || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            [Ll])
                select_language || true
                ;;
            [Uu])
                cmd_uninstall || true
                echo ""
                read -rp "$(msg menu_press_enter)" || true
                ;;
            0)
                echo -e "${GREEN}Bye!${NC}"
                exit 0
                ;;
            *)
                log_error "$(msg menu_invalid)"
                sleep 1
                ;;
        esac
    done
}

show_help() {
    echo ""
    echo -e "${CYAN}VLESS TCP REALITY Vision (Enhanced Edition)${NC}"
    echo ""
    echo "Usage: bash $0 [command]"
    echo ""
    echo "Commands:"
    echo "  (none)      Show interactive menu"
    echo "  install     Add a new node"
    echo "  list        List all nodes"
    echo "  info        Show node information"
    echo "  qr          Show QR code"
    echo "  status      Show service status"
    echo "  health      Run health check"
    echo "  remove      Remove a node"
    echo "  edit        Edit an existing node (port/SNI/password/keys...)"
    echo "  restart     Restart service"
    echo "  regenerate  Regenerate config from node files (fix config issues)"
    echo "  update-ip   Detect IP change and update all node configs"
    echo "  netstack    Select the IPv4/IPv6 network stack (listen, outbound, SNI, links)"
    echo "  upgrade     Upgrade wizard for nodes and cores set up by an older script"
    echo "              upgrade check                 list what can be upgraded (read-only)"
    echo "              upgrade apply recommended     apply items that change nothing for clients"
    echo "              upgrade apply all|ID,ID       apply everything, or the listed items"
    echo "  uninstall   Uninstall all nodes and Xray"
    echo "  test-sni    Test all SNI latency"
    echo ""
    echo "System Tools:"
    echo "  tools       System tools menu (WARP/BBR/Swap/Fail2ban/TimeSync/Ports/Logs)"
    echo "  ports       Port management (SSH/Vision/XHTTP)"
    echo "  logs        Log viewer"
    echo "  warp        WARP routing management"
    echo "  bbr         BBR/TCP optimization"
    echo "  swap        Swap management"
    echo "  fail2ban    Fail2ban management"
    echo "  timesync    System time synchronization (NTP/Chrony)"
    echo "  xray-restart  Schedule periodic Xray restart (systemd timer or cron)"
    echo "  xray-version  Show installed/stable/prerelease Xray versions"
    echo "  xray-update   Safely update Xray with config test and rollback"
    echo "  singbox-version  Show installed/stable sing-box versions and the security baseline"
    echo "  singbox-update   Update sing-box with SHA-256 verification, config check and rollback"
    echo ""
    echo "Other:"
    echo "  menu        Show interactive menu"
    echo "  help        Show this help"
    echo ""
    echo "Optional parameters (for install):"
    echo "  name=xxx      Specify node name"
    echo "  reym=xxx      Specify SNI domain (VLESS / AnyTLS+REALITY)"
    echo "  proto=xxx     Protocol type: vision, xhttp, both, shadowsocks,"
    echo "                anytls, anytls-reality, or hysteria2 (hy2)"
    echo "  vlpt=xxx      Specify Vision port (for vision/both)"
    echo "  xhpt=xxx      Specify XHTTP port (for xhttp/both)"
    echo "  uuid=xxx      Specify UUID (VLESS only)"
    echo "  ipstack=xxx   Network stack: dual (default), v4, or v6"
    echo ""
    echo "Network stack (applies to every node, both cores):"
    echo "  dual  Listen on the wildcard address (IPv4 + IPv6), no outbound domainStrategy,"
    echo "        probe and publish both families"
    echo "  v4    Wildcard listen, freedom domainStrategy=UseIPv4, IPv4-only SNI probe and links"
    echo "  v6    Listen on :: with sockopt.v6only, freedom domainStrategy=UseIPv6,"
    echo "        IPv6-only SNI probe and links"
    echo ""
    echo "  bash $0 netstack              # Interactive selection"
    echo "  ipstack=v6 bash $0 netstack   # Non-interactive"
    echo ""
    echo "Shadowsocks parameters:"
    echo "  ssmethod=xxx  Encryption: 2022-blake3-aes-256-gcm (default),"
    echo "                2022-blake3-chacha20-poly1305, chacha20-ietf-poly1305, aes-256-gcm"
    echo "  sspwd=xxx     Specify password (auto-generated if not set)"
    echo "  sspt=xxx      Specify Shadowsocks port"
    echo "  xhttp=true    (deprecated) Same as proto=both"
    echo ""
    echo "AnyTLS parameters (powered by sing-box; Xray does not support AnyTLS):"
    echo "  atpt=xxx      Specify AnyTLS port"
    echo "  atpwd=xxx     Specify AnyTLS password (auto-generated if not set)"
    echo "                Padding scheme is randomized per node and auto-pushed to clients"
    echo ""
    echo "Hysteria2 parameters (powered by sing-box):"
    echo "  hy2pt=xxx     Specify Hysteria2 UDP port"
    echo "  hy2pwd=xxx    Specify 8-128 character URI-safe password"
    echo "  hy2sni=xxx    Specify TLS SNI (default: www.bing.com)"
    echo "  hy2obfs=true  Salamander obfuscation with a random password (or hy2obfs=<password>)"
    echo "  hy2hop=auto   Port hopping over a random 200-port UDP range (or hy2hop=START-END)"
    echo "  hy2domain=xxx Obtain an ACME certificate for this domain (hy2email=xxx optional)"
    echo "  hy2core=xray  Host the node on Xray instead of sing-box (same share link)"
    echo ""
    echo "REALITY / VLESS options (all off by default):"
    echo "  sids=a1,b2    Extra REALITY short IDs for the server allow-list"
    echo "  vlessenc=true VLESS Encryption (x25519 authentication; vlessenc=mlkem for ML-KEM)"
    echo "  mldsa65=true  REALITY ML-DSA-65 certificate signature"
    echo ""
    echo "Periodic Xray restart (optional, non-interactive):"
    echo "  restart=daily   Daily restart (04:00)"
    echo "  restart=12h     Every 12 hours"
    echo "  restart=6h      Every 6 hours"
    echo "  restart=weekly  Weekly restart (Sun 04:00)"
    echo "  restart=no      Skip the restart schedule prompt"
    echo ""
    echo "Xray release management:"
    echo "  XRAY_CHANNEL=stable|prerelease  Select the release channel (default: stable)"
    echo "  XRAY_VERSION=v26.7.11           Install an explicit Xray version (highest priority)"
    echo "  xray_channel=stable|prerelease  Lowercase compatibility alias"
    echo "  xray_version=v26.7.11           Lowercase compatibility alias"
    echo ""
    echo "sing-box release management:"
    echo "  SINGBOX_VERSION=v1.14.4         Install an explicit sing-box version with singbox-update"
    echo "  SINGBOX_SHA256=<hex>            Expected archive digest when the release metadata has none"
    echo "  SINGBOX_BACKUP_KEEP=3           Number of script-created binary backups to keep"
    echo ""
    echo "Examples:"
    echo "  bash $0                                    # Interactive menu"
    echo "  bash $0 install                            # Add node (interactive)"
    echo "  name=hk1 bash $0 install                   # Add Vision node with name"
    echo "  name=jp1 proto=xhttp bash $0 install       # Add XHTTP only node"
    echo "  name=sg1 proto=both bash $0 install        # Add Vision + XHTTP node"
    echo "  name=at1 proto=anytls bash $0 install      # Add AnyTLS node (self-signed)"
    echo "  name=ar1 proto=anytls-reality bash $0 install  # Add AnyTLS + REALITY node"
    echo "  name=hy2 proto=hysteria2 bash $0 install   # Add Hysteria2 UDP node"
    echo "  bash $0 tools                              # System tools menu"
    echo "  bash $0 ports                              # Port management"
    echo "  bash $0 logs                               # Log viewer"
    echo "  XRAY_CHANNEL=prerelease bash $0 xray-update  # Update including prereleases"
    echo "  XRAY_VERSION=v26.7.11 bash $0 xray-update    # Install a specified Xray version"
    echo ""
}

# ============== 主入口 ==============

# 加载语言设置
load_lang

# 如果没有语言设置且是交互模式，先选择语言
init_language_if_needed() {
    if [[ -z "$CURRENT_LANG" ]]; then
        select_language
    fi
}

# 单实例锁检查（对于可能冲突的操作）
check_lock_for_write_ops() {
    if lock_acquire_smart; then
        return 0
    fi
    local lock_path="${LOCK_FILE:-${LOCK_DIR:-unknown}}"
    local owner_pid="" owner_start="" owner_boot="" liveness=0
    owner_pid=$(lock_recorded_pid) || owner_pid=""
    owner_start=$(lock_recorded_start) || owner_start=""
    owner_boot=$(lock_recorded_boot_id) || owner_boot=""
    log_error "$(msg script_running)"
    log_error "Lock path: $lock_path"
    if [[ -n "$owner_pid" ]]; then
        lock_pid_liveness "$owner_pid" "$owner_start" "$owner_boot" || liveness=$?
        if ((liveness == 1)); then
            if lock_pid_present "$owner_pid"; then
                log_warn "$(msg lock_stale_recycled) (PID $owner_pid)"
            else
                log_warn "$(msg lock_stale_hint) (PID $owner_pid)"
            fi
            log_warn "$(msg lock_stale_action) rm -rf -- $lock_path"
        else
            if ((liveness == 0)); then
                log_error "$(msg lock_owner_alive) (PID $owner_pid)"
            else
                log_error "$(msg lock_owner_unknown) (PID $owner_pid)"
            fi
            log_warn "$(msg lock_owner_inspect) ps -p $owner_pid -o pid,ppid,lstart,cmd"
            log_warn "$(msg lock_owner_stop) kill $owner_pid"
        fi
    fi
    exit 1
}

case "${1:-}" in
    install)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_install
        ;;
    list)
        init_language_if_needed
        cmd_list
        ;;
    info)
        init_language_if_needed
        cmd_info
        ;;
    qr)
        init_language_if_needed
        cmd_qr
        ;;
    status)
        init_language_if_needed
        cmd_status
        ;;
    health)
        init_language_if_needed
        cmd_health
        ;;
    remove)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_remove
        ;;
    edit)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_edit
        ;;
    restart)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_restart
        ;;
    regenerate|regen)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_regenerate
        ;;
    update-ip)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_update_ip
        ;;
    netstack|ipstack)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_netstack
        ;;
    uninstall)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_uninstall
        ;;
    test-sni)
        init_language_if_needed
        cmd_test_sni
        ;;
    tools)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_tools
        ;;
    warp)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_warp
        ;;
    bbr)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_bbr
        ;;
    swap)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_swap
        ;;
    fail2ban)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_fail2ban
        ;;
    timesync)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_timesync
        ;;
    xray-restart|restart-schedule)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_xray_restart
        ;;
    xray-version)
        cmd_xray_version
        ;;
    xray-update)
        check_lock_for_write_ops
        cmd_xray_update
        ;;
    singbox-version)
        cmd_singbox_version
        ;;
    singbox-update)
        check_lock_for_write_ops
        cmd_singbox_update
        ;;
    upgrade|migrate)
        # check 是只读的，不占用写锁；其余形式会修改节点与内核。
        if [[ "${2:-}" != "check" && "${2:-}" != "--check" ]]; then
            check_lock_for_write_ops
        fi
        init_language_if_needed
        cmd_upgrade "${@:2}"
        ;;
    ports)
        check_lock_for_write_ops
        init_language_if_needed
        cmd_ports
        ;;
    logs)
        init_language_if_needed
        cmd_logs
        ;;
    menu|"")
        check_lock_for_write_ops
        init_language_if_needed
        main_menu
        ;;
    help|--help|-h)
        show_help
        ;;
    *)
        show_help
        ;;
esac
