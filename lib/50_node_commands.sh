show_proxy_service_failure_logs() {
    local service_name="$1"
    local fallback_log="${2:-}"
    local output=""

    if [[ "$INIT_SYSTEM" == "openrc" ]]; then
        [[ -n "$fallback_log" ]] && output=$(tail -n 30 "$fallback_log" 2>/dev/null || true)
    else
        output=$(journalctl -u "$service_name" --no-pager -n 30 2>/dev/null || true)
    fi
    if [[ -n "$output" ]]; then
        printf '%s\n' "----- $service_name (last 30 lines) -----" >&2
        printf '%s\n' "$output" >&2
    fi
}

# Remove only the candidate node and prove that the previous core state can be
# rebuilt. A failed rollback remains a hard failure instead of being hidden.
rollback_candidate_node() {
    local protocol="$1"
    local node_name="$2"
    # 第三个参数是承载该节点的内核；省略时按协议的默认归属判断。
    local core="${3:-$(node_core_of "$1" "")}"
    local node_file
    node_file=$(get_node_file "$node_name")

    rm -f "$node_file" 2>/dev/null
    rm -f "$SINGBOX_CERT_DIR/${node_name}.crt" "$SINGBOX_CERT_DIR/${node_name}.key" 2>/dev/null

    # 候选节点可能带着端口跳跃范围；节点已删除，这里把 NAT 规则同步回去。
    [[ "$protocol" == "hysteria2" && "$core" == "xray" ]] && { hy2_hop_sync || true; }

    case "$core" in
        singbox)
            if ! singbox_sync; then
                log_error "Rollback failed while restoring sing-box state"
                return 1
            fi
            ;;
        *)
            if ! write_config; then
                log_error "Rollback failed while rebuilding Xray config"
                return 1
            fi
            if [[ "$(xray_node_count)" -gt 0 ]]; then
                if ! service_restart xray || ! service_is_active xray; then
                    log_error "Rollback failed while restoring Xray service"
                    return 1
                fi
            else
                service_stop xray
            fi
            ;;
    esac
}

# Open only the transports used by a node. Firewall tooling is best-effort
# because cloud security groups and host policy may be managed externally, but
# every active-backend failure is surfaced to the operator.
open_node_firewall_ports() {
    local protocol="$1"

    case "$protocol" in
        hysteria2)
            open_firewall_port "$PORT" udp || \
                log_warn "Could not automatically open UDP port $PORT"
            # ACME 挑战走 TCP：HTTP-01 用 80，TLS-ALPN-01 用 443（未被节点占用时）。
            if [[ -n "${HY2_DOMAIN:-}" ]]; then
                local acme_port
                for acme_port in 80 443; do
                    node_tcp_port_claimed "$acme_port" && continue
                    open_firewall_port "$acme_port" tcp || \
                        log_warn "Could not automatically open TCP port $acme_port for ACME"
                done
            fi
            ;;
        shadowsocks)
            open_firewall_port "$PORT" both || \
                log_warn "Could not automatically open TCP/UDP port $PORT"
            ;;
        anytls|anytls_reality|vision)
            if [[ -n "${PORT:-}" ]]; then
                open_firewall_port "$PORT" tcp || \
                    log_warn "Could not automatically open TCP port $PORT"
            fi
            ;;
        xhttp)
            if [[ -n "${XHTTP_PORT:-}" ]]; then
                open_firewall_port "$XHTTP_PORT" tcp || \
                    log_warn "Could not automatically open TCP port $XHTTP_PORT"
            fi
            ;;
        both)
            if [[ -n "${PORT:-}" ]]; then
                open_firewall_port "$PORT" tcp || \
                    log_warn "Could not automatically open TCP port $PORT"
            fi
            if [[ -n "${XHTTP_PORT:-}" ]]; then
                open_firewall_port "$XHTTP_PORT" tcp || \
                    log_warn "Could not automatically open TCP port $XHTTP_PORT"
            fi
            ;;
    esac

    return 0
}

cmd_install() {
    if ! is_root; then
        log_error "$(msg run_as_root)"
        return 1
    fi

    # Persist optional ipstack=dual|v4|v6 before SNI probing and IP detection,
    # and restore the previous mode if installation fails before completion.
    local prev_stack="" stack_changed=0
    if [[ -n "${ipstack:-}" ]]; then
        local requested_stack
        if ! requested_stack=$(netstack_normalize "$ipstack"); then
            log_error "Invalid ipstack value: $ipstack (expected dual, v4, or v6)"
            return 1
        fi
        prev_stack=$(netstack_mode)
        if [[ "$requested_stack" != "$prev_stack" ]]; then
            if ! netstack_save "$requested_stack"; then
                log_error "Failed to persist network stack setting"
                return 1
            fi
            stack_changed=1
            rm -f -- "$CACHE_FILE" 2>/dev/null || true
        fi
    fi

    _cmd_install_body() {
    log_info "$(msg installing)"

    # 清空上一次操作残留的节点变量。这些是进程级全局量：同一次菜单会话里连续安装
    # 或先查看再安装时，未重置的字段会把上一个节点的 UUID/密钥/端口带进新节点的 .env。
    reset_node_state

    log_info "Network stack: $(netstack_label "$(netstack_mode)")"

    # 仅安装通用依赖（curl/tar/jq/qrencode/openssl 等）。
    # 代理内核（Xray 或 sing-box）在选择协议类型之后按需安装；
    # GeoIP/GeoSite 数据库不再默认下载，仅在启用 WARP 分流时才按需获取。
    install_deps

    # 交互式输入节点名称（或使用环境变量 name=xxx）
    if [[ -n "${name:-}" ]]; then
        CURRENT_NODE_NAME=$(printf '%s' "$name" | tr -cd 'a-zA-Z0-9_-')
        if [[ -z "$CURRENT_NODE_NAME" || "$CURRENT_NODE_NAME" != "$name" ]]; then
            log_error "Node name may contain only letters, numbers, underscore, and dash"
            return 1
        fi
        # 如果名称已存在，添加后缀
        local base_name="$CURRENT_NODE_NAME"
        local counter=1
        while node_exists "$CURRENT_NODE_NAME"; do
            CURRENT_NODE_NAME="${base_name}_${counter}"
            ((++counter))
        done
    else
        CURRENT_NODE_NAME=$(prompt_node_name)
    fi
    log_info "Node name: $CURRENT_NODE_NAME"

    # 选择协议类型（除非通过环境变量指定）
    if [[ -n "${proto:-}" ]]; then
        # 支持环境变量 proto=vision/xhttp/both/shadowsocks/ss/anytls/anytls-reality/hysteria2
        case "$proto" in
            xhttp) PROTOCOL_TYPE="xhttp" ;;
            both) PROTOCOL_TYPE="both" ;;
            shadowsocks|ss) PROTOCOL_TYPE="shadowsocks" ;;
            anytls) PROTOCOL_TYPE="anytls" ;;
            anytls-reality|anytls_reality|anytlsreality) PROTOCOL_TYPE="anytls_reality" ;;
            hysteria2|hy2) PROTOCOL_TYPE="hysteria2" ;;
            *) PROTOCOL_TYPE="vision" ;;
        esac
        log_info "协议类型: $PROTOCOL_TYPE"
    elif [[ -n "${xhttp:-}" ]]; then
        # 向后兼容: xhttp=true 等同于 proto=both
        if [[ "$xhttp" == "true" ]] || [[ "$xhttp" == "1" ]] || [[ "$xhttp" == "y" ]]; then
            PROTOCOL_TYPE="both"
            log_info "协议类型: both (Vision + XHTTP)"
        fi
    else
        prompt_protocol_type
    fi

    # 按所选协议安装对应内核：VLESS / Shadowsocks 用 Xray；AnyTLS / Hysteria2 用 sing-box。
    case "$PROTOCOL_TYPE" in
        anytls|anytls_reality|hysteria2)
            : # sing-box 在对应协议分支中安装
            ;;
        *)
            install_xray || { log_error "Xray 安装失败"; return 1; }
            ;;
    esac

    # Shadowsocks 和 VLESS 的安装流程不同
    if [[ "$PROTOCOL_TYPE" == "shadowsocks" ]]; then
        # Shadowsocks 安装流程
        # 明确它的定位：全加密、无伪装的流量在跨境直连时最容易被识别，Xray 自
        # v26.1.23 起也对 Shadowsocks 打印弃用警告。这里只提示，不阻止安装。
        log_warn "$(t2 "Shadowsocks 没有流量伪装，建议只用于中转或落地链路；跨境直连请优先选 REALITY 系协议" \
            "Shadowsocks has no traffic disguise; use it for relay or landing hops and prefer a REALITY protocol for direct cross-border use")"
        # 选择加密方式（或使用环境变量 ssmethod=xxx）
        if [[ -n "${ssmethod:-}" ]]; then
            SS_METHOD="$ssmethod"
            log_info "加密方式: $SS_METHOD"
        else
            prompt_ss_method
        fi

        # 生成密码（或使用环境变量 sspwd=xxx）
        if [[ -n "${sspwd:-}" ]]; then
            SS_PASSWORD="$sspwd"
            log_info "使用指定密码"
        else
            gen_ss_password
        fi

        # 选择端口
        choose_ports

        # SS 不需要 SNI, UUID, Reality Keys
        SNI=""
        UUID=""
        PUBLIC_KEY=""
        PRIVATE_KEY=""
        SHORT_ID=""
        ANYTLS_PASSWORD=""
        ANYTLS_PADDING_B64=""
        HY2_PASSWORD=""
    elif [[ "$PROTOCOL_TYPE" == "hysteria2" ]]; then
        # 后端先定下来，才知道该装哪个内核；默认仍是 sing-box。
        resolve_hy2_core || return 1
        if [[ "$HY2_CORE" == "xray" ]]; then
            install_xray || { log_error "Xray 安装失败"; return 1; }
        else
            install_singbox || { log_error "sing-box 安装失败"; return 1; }
        fi
        gen_hy2_password || return 1
        SNI="${hy2sni:-www.bing.com}"
        if ! validate_tls_server_name "$SNI"; then
            log_error "Invalid Hysteria2 TLS SNI: $SNI"
            return 1
        fi
        choose_ports || return 1
        configure_hy2_options || return 1
        # ACME 节点的 TLS SNI 就是证书域名。
        [[ -n "$HY2_DOMAIN" ]] && SNI="$HY2_DOMAIN"

        UUID=""
        PUBLIC_KEY=""
        PRIVATE_KEY=""
        SHORT_ID=""
        SS_METHOD=""
        SS_PASSWORD=""
        ANYTLS_PASSWORD=""
        ANYTLS_PADDING_B64=""
    elif [[ "$PROTOCOL_TYPE" == "anytls" || "$PROTOCOL_TYPE" == "anytls_reality" ]]; then
        # AnyTLS 安装流程（基于 sing-box）
        install_singbox || { log_error "sing-box 安装失败"; return 1; }

        # SNI: REALITY 节点需要真实可达域名；plain 节点的 SNI 仅作伪装/证书 CN，
        # 但同样支持「测速选择 + 自定义」，与 REALITY 逻辑一致。
        if [[ -n "${reym:-}" ]]; then
            SNI="$reym"
            log_info "$(msg using_sni): $SNI"
            [[ "$PROTOCOL_TYPE" != "anytls" ]] && warn_discouraged_reality_target "$SNI"
        else
            rm -f "$CACHE_FILE" 2>/dev/null
            [[ "$PROTOCOL_TYPE" == "anytls" ]] && log_info "$(msg anytls_sni_note)"
            select_best_sni
        fi

        choose_ports

        # 生成密码与随机化 padding scheme
        gen_anytls_password || return 1
        ANYTLS_PADDING_B64="$(gen_anytls_padding | base64 -w0)"
        log_info "已生成随机化 AnyTLS padding scheme"

        # AnyTLS 两种变体都以密码认证，不使用 UUID；REALITY 变体额外需要密钥对。
        # UUID 必须在分支之外显式置空：gen_reality_keys 只产出 PUBLIC_KEY/PRIVATE_KEY/SHORT_ID，
        # 若把 UUID="" 留在 else 分支里，anytls_reality 路径就会带着未赋值的 UUID 走到
        # save_env，在 `set -u` 下直接以 "UUID: unbound variable" 终止安装。
        UUID=""
        if [[ "$PROTOCOL_TYPE" == "anytls_reality" ]]; then
            gen_reality_keys || return 1
            apply_extra_short_ids || return 1
        else
            PUBLIC_KEY=""
            PRIVATE_KEY=""
            SHORT_ID=""
        fi
        SS_METHOD=""
        SS_PASSWORD=""
        HY2_PASSWORD=""
    else
        # VLESS 安装流程
        # 安装时清除 SNI 缓存，强制重新测试
        rm -f "$CACHE_FILE" 2>/dev/null

        if [[ -n "${reym:-}" ]]; then
            SNI="$reym"
            log_info "$(msg using_sni): $SNI"
            [[ "$PROTOCOL_TYPE" != "anytls" ]] && warn_discouraged_reality_target "$SNI"
        else
            select_best_sni
        fi

        gen_uuid
        choose_ports
        gen_reality_keys
        apply_extra_short_ids || return 1
        # both 节点的两个 inbound 各用一套凭据，互不牵连。
        if [[ "$PROTOCOL_TYPE" == "both" ]]; then
            gen_xhttp_credentials || return 1
        fi
        configure_pq_options || return 1
        ANYTLS_PASSWORD=""
        ANYTLS_PADDING_B64=""
        HY2_PASSWORD=""
    fi

    # 检测双栈 IP
    detect_network_stack

    save_env

    # 承载这个节点的内核：决定走 sing-box 还是 Xray 的配置、重启与回滚路径。
    local install_core
    install_core=$(node_core_of "$PROTOCOL_TYPE" "$HY2_CORE")

    # plain AnyTLS 与 Hysteria2 使用各节点独立的自签名证书；ACME 节点不需要。
    # 证书与内核无关，两条路径共用。
    if [[ "$PROTOCOL_TYPE" == "anytls" || ( "$PROTOCOL_TYPE" == "hysteria2" && -z "$HY2_DOMAIN" ) ]]; then
        if ! gen_selfsigned_cert "$CURRENT_NODE_NAME" "$SNI"; then
            log_error "Failed to generate TLS certificate, rolling back..."
            rollback_candidate_node "$PROTOCOL_TYPE" "$CURRENT_NODE_NAME" "$install_core" || \
                log_error "Manual recovery may be required"
            return 1
        fi
    fi

    if [[ "$install_core" == "singbox" ]]; then
        if ! singbox_sync; then
            log_error "Failed to configure or start sing-box, rolling back..."
            show_proxy_service_failure_logs "$SINGBOX_SERVICE" /var/log/sing-box.log
            rollback_candidate_node "$PROTOCOL_TYPE" "$CURRENT_NODE_NAME" "$install_core" || \
                log_error "Manual recovery may be required for sing-box"
            return 1
        fi

        open_node_firewall_ports "$PROTOCOL_TYPE"
        # 服务已通过健康门后再加固：加固失败会自行撤销，不影响这次安装的结果。
        service_hardening_ensure "$SINGBOX_SERVICE" || true
    else
        # 生成 Xray 配置文件，如果失败则回滚
        if ! write_config; then
            log_error "Failed to generate Xray config, rolling back..."
            rollback_candidate_node "$PROTOCOL_TYPE" "$CURRENT_NODE_NAME" "$install_core" || \
                log_error "Manual recovery may be required for Xray"
            return 1
        fi

        # Xray 承载的 Hysteria2 节点同样需要下发端口跳跃的 NAT 规则。
        if [[ "$PROTOCOL_TYPE" == "hysteria2" ]] && ! hy2_hop_sync; then
            rollback_candidate_node "$PROTOCOL_TYPE" "$CURRENT_NODE_NAME" "$install_core" || \
                log_error "Manual recovery may be required for Xray"
            return 1
        fi

        service_enable xray
        if ! service_restart xray; then
            log_error "Xray service restart failed after install"
            show_proxy_service_failure_logs xray /var/log/xray/error.log
            rollback_candidate_node "$PROTOCOL_TYPE" "$CURRENT_NODE_NAME" "$install_core" || \
                log_error "Manual recovery may be required for Xray"
            return 1
        fi

        sleep 1
        if ! service_is_active xray; then
            log_error "Xray service failed to become active after install"
            show_proxy_service_failure_logs xray /var/log/xray/error.log
            rollback_candidate_node "$PROTOCOL_TYPE" "$CURRENT_NODE_NAME" "$install_core" || \
                log_error "Manual recovery may be required for Xray"
            return 1
        fi

        open_node_firewall_ports "$PROTOCOL_TYPE"
        service_hardening_ensure xray || true
    fi

    log_info "$(msg install_complete)"

    show_info

    show_node_qrcodes

    # 询问是否启用定时重启 Xray（仅首次创建节点时提示，或通过环境变量 restart= 指定）
    prompt_xray_restart_on_install

    # SS2022 安装完成后自动提示时间同步
    if [[ "$PROTOCOL_TYPE" == "shadowsocks" ]]; then
        prompt_timesync_for_ss2022
    fi
    }

    local install_rc=0
    _cmd_install_body "$@" || install_rc=$?
    unset -f _cmd_install_body
    if ((install_rc != 0 && stack_changed == 1)); then
        netstack_save "$prev_stack" >/dev/null 2>&1 || \
            log_error "Failed to restore previous network stack setting"
        rm -f -- "$CACHE_FILE" 2>/dev/null || true
    fi
    return "$install_rc"
}

cmd_info() {
    select_node || return 1
    show_info
}

cmd_qr() {
    select_node || return 1

    if ! command -v qrencode &>/dev/null; then
        log_info "$(msg install_deps)"
        $PKG_UPDATE >/dev/null 2>&1 || true
        $PKG_INSTALL qrencode >/dev/null 2>&1
    fi

    show_node_qrcodes
}

# 列出所有节点
cmd_list() {
    local nodes
    read -ra nodes <<< "$(list_nodes)"

    if [[ ${#nodes[@]} -eq 0 ]]; then
        log_error "$(msg config_not_found)"
        return 1
    fi

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${GREEN}                     All Nodes / 所有节点${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""

    local i=1
    for node in "${nodes[@]}"; do
        local node_file
        node_file=$(get_node_file "$node")
        # 使用安全的配置加载（防止命令注入）
        safe_load_node_config "$node_file"
        local secrets_ok=1
        decrypt_node_secrets 2>/dev/null || secrets_ok=0
        # 根据协议类型显示对应的端口
        local display_port=""
        local proto="${PROTOCOL_TYPE:-vision}"
        if [[ "$proto" == "shadowsocks" ]]; then
            display_port="${PORT:-N/A}"
        elif [[ "$proto" == "hysteria2" ]]; then
            display_port="${PORT:-N/A} (UDP)"
        elif [[ "$proto" == "xhttp" ]]; then
            display_port="${XHTTP_PORT:-N/A}"
        elif [[ "$proto" == "both" ]]; then
            display_port="${PORT:-}/${XHTTP_PORT:-}"
        else
            display_port="${PORT:-N/A}"
        fi
        echo -e "  ${GREEN}$i.${NC} ${BLUE}$node${NC}"
        if [[ "$proto" == "shadowsocks" ]]; then
            echo -e "     Port: $display_port | Method: ${SS_METHOD:-N/A}"
            if ((secrets_ok)); then
                echo -e "     Password: ${SS_PASSWORD:0:12}..."
            else
                echo -e "     Password: <encrypted/unreadable>"
            fi
        elif [[ "$proto" == "hysteria2" ]]; then
            echo -e "     Port: $display_port | Type: Hysteria2"
            if ((secrets_ok)); then
                echo -e "     Password: ${HY2_PASSWORD:0:12}..."
            else
                echo -e "     Password: <encrypted/unreadable>"
            fi
        elif [[ "$proto" == "anytls" || "$proto" == "anytls_reality" ]]; then
            local at_label="AnyTLS"
            [[ "$proto" == "anytls_reality" ]] && at_label="AnyTLS + REALITY"
            echo -e "     Port: $display_port | Type: $at_label"
            if ((secrets_ok)); then
                echo -e "     Password: ${ANYTLS_PASSWORD:0:12}..."
            else
                echo -e "     Password: <encrypted/unreadable>"
            fi
            [[ "$proto" == "anytls_reality" ]] && echo -e "     SNI: $SNI"
        else
            echo -e "     Port: $display_port | SNI: $SNI"
            if ((secrets_ok)); then
                echo -e "     UUID: ${UUID:0:8}..."
            else
                echo -e "     UUID: <encrypted/unreadable>"
            fi
            if [[ -n "$XHTTP_PORT" ]] && [[ "$proto" != "vision" ]]; then
                echo -e "     XHTTP: $XHTTP_PORT"
            fi
        fi
        echo ""
        ((++i))
    done

    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
}

cmd_status() {
    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${GREEN}                     $(msg service_status)${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""

    if [[ "$(xray_node_count)" -gt 0 ]]; then
        if service_is_active xray; then
            echo -e "  Xray: ${GREEN}● Running${NC}"
        else
            echo -e "  Xray: ${RED}○ Stopped${NC}"
        fi
    fi

    if [[ "$(singbox_node_count)" -gt 0 ]]; then
        if service_is_active "$SINGBOX_SERVICE"; then
            echo -e "  sing-box (AnyTLS/Hysteria2): ${GREEN}● Running${NC}"
        else
            echo -e "  sing-box (AnyTLS/Hysteria2): ${RED}○ Stopped${NC}"
        fi
    fi

    local node_count
    node_count=$(count_nodes)
    echo -e "  Nodes: ${GREEN}${node_count}${NC}"

    # 显示每个节点的连接数
    if [[ $node_count -gt 0 ]]; then
        echo ""
        echo -e "  ${BLUE}Active connections:${NC}"
        for node_file in "$NODES_DIR"/*.env; do
            [[ -f "$node_file" ]] || continue
            local n_name n_port n_xhttp_port n_proto
            n_name=$(basename "$node_file" .env)
            n_port=$(safe_read_config_value "$node_file" "PORT")
            n_xhttp_port=$(safe_read_config_value "$node_file" "XHTTP_PORT")
            n_proto=$(safe_read_config_value "$node_file" "PROTOCOL_TYPE")
            if [[ -z "$n_proto" ]]; then
                if [[ -n "$n_port" && -n "$n_xhttp_port" ]]; then
                    n_proto="both"
                elif [[ -n "$n_xhttp_port" ]]; then
                    n_proto="xhttp"
                else
                    n_proto="vision"
                fi
            fi
            if [[ "$n_proto" == "hysteria2" ]]; then
                echo -e "    $n_name (UDP $n_port): Hysteria2"
                continue
            fi
            if [[ "$n_proto" == "xhttp" ]]; then
                local xhttp_conns=0
                [[ -n "$n_xhttp_port" ]] && xhttp_conns=$(ss -tn state established "( sport = :${n_xhttp_port} )" 2>/dev/null | tail -n +2 | wc -l)
                echo -e "    $n_name (XHTTP Port ${n_xhttp_port:-N/A}): ${GREEN}${xhttp_conns}${NC}"
                continue
            fi
            if [[ "$n_proto" == "both" ]]; then
                local v_conns=0 x_conns=0
                [[ -n "$n_port" ]] && v_conns=$(ss -tn state established "( sport = :${n_port} )" 2>/dev/null | tail -n +2 | wc -l)
                [[ -n "$n_xhttp_port" ]] && x_conns=$(ss -tn state established "( sport = :${n_xhttp_port} )" 2>/dev/null | tail -n +2 | wc -l)
                echo -e "    $n_name (Vision $n_port: ${GREEN}${v_conns}${NC}, XHTTP $n_xhttp_port: ${GREEN}${x_conns}${NC})"
                continue
            fi
            local conn_count=0
            [[ -n "$n_port" ]] && conn_count=$(ss -tn state established "( sport = :${n_port} )" 2>/dev/null | tail -n +2 | wc -l)
            echo -e "    $n_name (Port ${n_port:-N/A}): ${GREEN}${conn_count}${NC}"
        done
    fi

    echo ""
    [[ "$(xray_node_count)" -gt 0 ]] && service_status xray
    [[ "$(singbox_node_count)" -gt 0 ]] && service_status "$SINGBOX_SERVICE"
    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
}

cmd_restart() {
    local restarted=false
    if [[ "$(xray_node_count)" -gt 0 ]]; then
        service_restart xray || return 1
        restarted=true
    fi
    if [[ "$(singbox_node_count)" -gt 0 ]]; then
        service_restart "$SINGBOX_SERVICE" || return 1
        restarted=true
    fi
    if ! $restarted; then
        log_error "No configured proxy nodes"
        return 1
    fi
    log_info "$(msg service_restarted)"
}

# 重新生成配置文件（用于修复配置问题）
cmd_regenerate() {
    log_info "Regenerating proxy configs from node files..."

    local xray_count
    xray_count=$(xray_node_count)

    # 仅在存在 Xray 节点时重建并验证 Xray；Hysteria2-only 不应依赖 Xray。
    if [[ "$xray_count" -gt 0 && -f "$XRAY_CONF" ]]; then
        cp "$XRAY_CONF" "${XRAY_CONF}.bak"
        log_info "Backed up current config to ${XRAY_CONF}.bak"
    fi

    if [[ "$xray_count" -gt 0 ]]; then
        if write_config; then
            log_info "Xray config regenerated successfully"
            if ! service_restart xray; then
                log_error "Xray service restart failed. Restoring backup..."
                [[ -f "${XRAY_CONF}.bak" ]] && mv "${XRAY_CONF}.bak" "$XRAY_CONF"
                service_restart xray >/dev/null 2>&1 || true
                return 1
            fi
            sleep 1
            if ! service_is_active xray; then
                log_error "Xray service failed to start. Restoring backup..."
                if [[ -f "${XRAY_CONF}.bak" ]]; then
                    mv "${XRAY_CONF}.bak" "$XRAY_CONF"
                    service_restart xray >/dev/null 2>&1 || true
                fi
                return 1
            fi
        else
            log_error "Failed to regenerate Xray config"
            if [[ -f "${XRAY_CONF}.bak" ]]; then
                log_info "Restoring backup config..."
                mv "${XRAY_CONF}.bak" "$XRAY_CONF"
            fi
            return 1
        fi
    else
        service_stop xray
    fi

    # 同步 sing-box（AnyTLS / Hysteria2）配置。
    if ! singbox_sync; then
        log_error "sing-box config sync failed"
        return 1
    fi

    # 清理备份
    rm -f "${XRAY_CONF}.bak" 2>/dev/null
    return 0
}

# 删除单个节点
cmd_remove() {
    select_node || return 1

    local node_file
    node_file=$(get_node_file "$CURRENT_NODE_NAME")

    {
    echo ""
    echo -e "${YELLOW}About to remove node: $CURRENT_NODE_NAME${NC}"
    echo -n "Confirm? [y/N]: "
    } >/dev/tty
    read -r confirm </dev/tty

    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        log_info "Cancelled"
        return 0
    fi

    rm -f "$node_file"
    # 清理可能存在的 AnyTLS / Hysteria2 自签名证书
    rm -f "$SINGBOX_CERT_DIR/${CURRENT_NODE_NAME}.crt" "$SINGBOX_CERT_DIR/${CURRENT_NODE_NAME}.key" 2>/dev/null
    log_info "Node '$CURRENT_NODE_NAME' removed"

    if ! cmd_regenerate; then
        log_error "Node removed, but the remaining proxy configuration could not be applied"
        return 1
    fi

    log_info "Config updated"
}

# 编辑已有节点的参数（端口 / SNI / 密码 / 密钥 / padding 等）
# 把 CURRENT_NODE_NAME 指向的节点完整装入全局变量，供"修改后再 save_env"的流程使用。
# safe_load 不含 padding；敏感值在这里解密，save_env 重存时才能正确再加密（明文配置下
# 为 no-op）。节点编辑与升级向导共用这一份，避免两处各自维护字段清单。
load_node_for_edit() {
    local node_file
    node_file=$(get_node_file "$CURRENT_NODE_NAME")
    safe_load_node_config "$node_file" || return 1

    ANYTLS_PADDING_B64=$(safe_read_config_value "$node_file" "ANYTLS_PADDING_B64")
    decrypt_node_secrets
}

# 把 Hysteria2 节点按当前 HY2_CORE 落到对应内核上（节点文件已由 save_env 写好）。
# 同一个 UDP 端口不能被两个内核同时监听，所以顺序是"旧内核先放下端口，新内核再
# 启动"：切到 Xray 时先同步 sing-box（节点已不归它；没有别的 sing-box 节点时它会被
# 停掉），再由 cmd_regenerate 重建并重启 Xray；切回 sing-box 时 cmd_regenerate 本身
# 就是先重建 Xray、后同步 sing-box。
hy2_apply_core() {
    if [[ "${HY2_CORE:-}" == "xray" ]]; then
        install_xray || return 1
        hy2_core_allowed xray || return 1
        singbox_sync || return 1
    fi
    cmd_regenerate
}

# 切换承载内核；失败时把节点退回原内核并重新应用，保证节点文件与实际运行的内核
# 一致，节点继续由原内核提供服务。恢复是尽力而为的：失败的往往正是其中一个内核，
# 它的故障不能妨碍另一个内核重新接回本节点。cmd_regenerate 在 Xray 起不来时已把
# Xray 配置恢复为不含本节点的备份，不会占着这个端口。
# Usage: hy2_switch_core OLD_CORE   （HY2_CORE 已是新值，节点文件已保存）
hy2_switch_core() {
    local old_core="$1" restored=0
    hy2_apply_core && return 0
    log_error "$(t2 "切换承载内核失败，正在恢复到原内核" "Switching cores failed; restoring the previous core")"
    HY2_CORE="$old_core"
    save_env
    if [[ "$old_core" == "xray" ]]; then
        # 先让 sing-box 放下端口；它若起不来，端口本来也没被占着。
        singbox_sync || true
        cmd_regenerate && restored=1
    else
        cmd_regenerate && restored=1
        (( restored )) || { singbox_sync && restored=1; }
    fi
    if (( restored )); then
        log_info "$(t2 "节点已由原内核继续承载" "The node is served by its previous core again")"
    else
        log_error "$(t2 "恢复原内核也失败了，请检查服务状态后执行 regen" \
            "Restoring the previous core also failed; check the services, then run regen")"
    fi
    return 1
}

cmd_edit() {
    select_node || return 1
    load_node_for_edit || return 1

    local proto_type="${PROTOCOL_TYPE:-vision}"
    local changed=false
    local sni_changed=false
    # 与进入编辑时的内核比较，而不是记"切换过"：连按两次 6 等于没有切换。
    local hy2_core_before="${HY2_CORE:-}"

    while true; do
        {
        echo ""
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo -e "${GREEN}        编辑节点 / Edit Node: ${CURRENT_NODE_NAME} [${proto_type}]${NC}"
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo ""
        case "$proto_type" in
            vision)
                echo -e "  ${GREEN}1.${NC} 修改端口 / Port            ${GRAY}(${PORT})${NC}"
                echo -e "  ${GREEN}2.${NC} 修改 SNI / dest            ${GRAY}(${SNI})${NC}"
                echo -e "  ${GREEN}3.${NC} 重新生成 UUID              ${GRAY}(${UUID:0:8}...)${NC}"
                echo -e "  ${GREEN}4.${NC} 重新生成 Reality 密钥对"
                ;;
            xhttp)
                echo -e "  ${GREEN}1.${NC} 修改端口 / XHTTP Port      ${GRAY}(${XHTTP_PORT})${NC}"
                echo -e "  ${GREEN}2.${NC} 修改 SNI / dest            ${GRAY}(${SNI})${NC}"
                echo -e "  ${GREEN}3.${NC} 重新生成 UUID              ${GRAY}(${UUID:0:8}...)${NC}"
                echo -e "  ${GREEN}4.${NC} 重新生成 Reality 密钥对"
                echo -e "  ${GREEN}5.${NC} 重新生成 XHTTP path        ${GRAY}(${XHTTP_PATH})${NC}"
                ;;
            both)
                echo -e "  ${GREEN}1.${NC} 修改 Vision 端口           ${GRAY}(${PORT})${NC}"
                echo -e "  ${GREEN}2.${NC} 修改 XHTTP 端口            ${GRAY}(${XHTTP_PORT})${NC}"
                echo -e "  ${GREEN}3.${NC} 修改 SNI / dest            ${GRAY}(${SNI})${NC}"
                echo -e "  ${GREEN}4.${NC} 重新生成 UUID              ${GRAY}(${UUID:0:8}...)${NC}"
                echo -e "  ${GREEN}5.${NC} 重新生成 Reality 密钥对"
                ;;
            shadowsocks)
                echo -e "  ${GREEN}1.${NC} 修改端口 / Port            ${GRAY}(${PORT})${NC}"
                echo -e "  ${GREEN}2.${NC} 修改加密方式 / Method      ${GRAY}(${SS_METHOD})${NC}"
                echo -e "  ${GREEN}3.${NC} 重新生成密码 / Password"
                ;;
            anytls|anytls_reality)
                echo -e "  ${GREEN}1.${NC} 修改端口 / Port            ${GRAY}(${PORT})${NC}"
                echo -e "  ${GREEN}2.${NC} 修改 SNI                   ${GRAY}(${SNI})${NC}"
                echo -e "  ${GREEN}3.${NC} 重新生成密码 / Password"
                echo -e "  ${GREEN}4.${NC} 重新生成 padding scheme"
                [[ "$proto_type" == "anytls_reality" ]] && echo -e "  ${GREEN}5.${NC} 重新生成 Reality 密钥对"
                ;;
            hysteria2)
                echo -e "  ${GREEN}1.${NC} 修改 UDP 端口 / UDP Port    ${GRAY}(${PORT})${NC}"
                echo -e "  ${GREEN}2.${NC} 修改 TLS SNI               ${GRAY}(${SNI})${NC}"
                echo -e "  ${GREEN}3.${NC} 重新生成密码 / Password"
                echo -e "  ${GREEN}4.${NC} 切换 Salamander 混淆 / Toggle obfs  ${GRAY}($([[ -n "$HY2_OBFS_PASSWORD" ]] && echo on || echo off))${NC}"
                echo -e "  ${GREEN}5.${NC} 端口跳跃范围 / Port hopping   ${GRAY}(${HY2_HOP_PORTS:-off})${NC}"
                echo -e "  ${GREEN}6.${NC} 切换承载内核 / Switch core    ${GRAY}($([[ "$HY2_CORE" == "xray" ]] && echo Xray || echo sing-box))${NC}"
                menu_note "$(t2 "sing-box 与 Xray 都能承载 Hysteria2，切换不改变分享链接。机器上只有 Xray 节点时，切到 Xray 可以少维护一个内核。" \
                    "Both sing-box and Xray can host Hysteria2 and switching keeps the share link. With only Xray nodes otherwise, Xray means one core less to maintain.")"
                ;;
            *)
                log_error "未知协议类型: $proto_type"
                return 1
                ;;
        esac
        echo -e "  ${GREEN}0.${NC} 完成并应用 / Save & apply"
        echo ""
        echo -n "  选择要修改的项 / Select [0-6]: "
        } >/dev/tty

        local c
        read -r c </dev/tty

        case "${proto_type}:${c}" in
            *:0) break ;;

            # ---- 端口 ----
            xhttp:1)
                XHTTP_PORT=$(prompt_port "新 XHTTP 端口 / New port" "${XHTTP_PORT}")
                changed=true ;;
            both:1)
                PORT=$(prompt_port "新 Vision 端口 / New port" "${PORT}" "${XHTTP_PORT:-0}")
                changed=true ;;
            both:2)
                XHTTP_PORT=$(prompt_port "新 XHTTP 端口 / New port" "${XHTTP_PORT}" "${PORT:-0}")
                changed=true ;;
            vision:1|anytls:1|anytls_reality:1)
                PORT=$(prompt_port "新端口 / New port" "${PORT}")
                changed=true ;;
            shadowsocks:1)
                local new_ss_port
                new_ss_port=$(prompt_port "新端口 / New port" "${PORT}")
                if hy2_hop_range_conflicts "${new_ss_port}-${new_ss_port}" "${CURRENT_NODE_NAME:-}"; then
                    log_error "$(t2 "该端口与另一个 Hysteria2 节点的端口跳跃范围冲突" \
                        "Port collides with another Hysteria2 node's port-hopping range"): $new_ss_port"
                else
                    PORT="$new_ss_port"
                    changed=true
                fi ;;
            hysteria2:1)
                local new_hy2_port
                new_hy2_port=$(prompt_port "新 UDP 端口 / New UDP port" "${PORT}" 0 udp)
                if hy2_hop_range_conflicts "${new_hy2_port}-${new_hy2_port}" "${CURRENT_NODE_NAME:-}"; then
                    log_error "$(t2 "该 UDP 端口与另一个 Hysteria2 节点的端口跳跃范围冲突" \
                        "UDP port collides with another Hysteria2 node's port-hopping range"): $new_hy2_port"
                else
                    PORT="$new_hy2_port"
                    changed=true
                fi ;;

            # ---- SNI（测速 + 自定义）----
            vision:2|xhttp:2|both:3|anytls:2|anytls_reality:2)
                rm -f "$CACHE_FILE" 2>/dev/null
                [[ "$proto_type" == "anytls" ]] && log_info "$(msg anytls_sni_note)"
                select_best_sni
                sni_changed=true
                changed=true ;;
            hysteria2:2)
                local new_hy2_sni
                echo -n "  TLS SNI [${SNI:-www.bing.com}]: " >/dev/tty
                read -r new_hy2_sni </dev/tty
                new_hy2_sni="${new_hy2_sni:-${SNI:-www.bing.com}}"
                if [[ -n "$HY2_DOMAIN" ]]; then
                    if apply_hy2_acme_domain "$new_hy2_sni" "${HY2_EMAIL:-}"; then
                        sni_changed=true
                        changed=true
                    fi
                elif validate_tls_server_name "$new_hy2_sni"; then
                    SNI="$new_hy2_sni"
                    sni_changed=true
                    changed=true
                else
                    log_warn "Invalid TLS SNI"
                fi ;;

            # ---- UUID ----
            vision:3|xhttp:3|both:4)
                UUID=$(cat /proc/sys/kernel/random/uuid)
                log_info "新 UUID: $UUID"
                # 已拆分凭据的 both 节点同时轮换 XHTTP 的 UUID。
                [[ -n "$XHTTP_UUID" ]] && XHTTP_UUID=$(cat /proc/sys/kernel/random/uuid)
                changed=true ;;

            # ---- Reality 密钥对 ----
            vision:4|xhttp:4|both:5|anytls_reality:5)
                if gen_reality_keys; then
                    # 已拆分凭据的 both 节点同时轮换 XHTTP 的密钥对，保留它自己的 UUID。
                    if [[ -n "$XHTTP_PRIVATE_KEY" ]]; then
                        local keep_xhttp_uuid="$XHTTP_UUID"
                        gen_xhttp_credentials && XHTTP_UUID="$keep_xhttp_uuid"
                    fi
                    log_warn "Reality 密钥已更新，客户端需同步新的 PublicKey/ShortID"
                    changed=true
                fi ;;

            # ---- XHTTP path ----
            xhttp:5)
                XHTTP_PATH="/$(openssl rand -hex 4)"
                log_info "新 path: $XHTTP_PATH"
                changed=true ;;

            # ---- Shadowsocks 加密方式（同时重新生成匹配长度的密码）----
            shadowsocks:2)
                prompt_ss_method
                gen_ss_password
                log_warn "加密方式已变更，密码已随之重新生成"
                changed=true ;;

            # ---- 密码（SS / AnyTLS）----
            shadowsocks:3)
                gen_ss_password
                log_info "密码已重新生成"
                changed=true ;;
            anytls:3|anytls_reality:3)
                unset atpwd
                gen_anytls_password
                changed=true ;;
            hysteria2:3)
                unset hy2pwd
                gen_hy2_password
                changed=true ;;
            hysteria2:4)
                if [[ -n "$HY2_OBFS_PASSWORD" ]]; then
                    HY2_OBFS_PASSWORD=""
                    log_warn "$(t2 "已关闭 Salamander 混淆，客户端需同步去掉混淆设置" \
                        "Salamander obfuscation disabled; clients must drop their obfs setting")"
                else
                    HY2_OBFS_PASSWORD=$(openssl rand -hex 16)
                    log_warn "$(t2 "已启用 Salamander 混淆，客户端需重新导入链接" \
                        "Salamander obfuscation enabled; clients must re-import the link")"
                fi
                changed=true ;;

            hysteria2:5)
                local new_hop
                echo -n "  $(t2 "UDP 范围（如 20000-20100，留空关闭）" "UDP range (e.g. 20000-20100, empty to disable)"): " >/dev/tty
                read -r new_hop </dev/tty
                if hy2_edit_hop_range "$new_hop"; then
                    changed=true
                fi ;;

            hysteria2:6)
                local target_core="xray"
                [[ "$HY2_CORE" == "xray" ]] && target_core="singbox"
                if hy2_core_allowed "$target_core"; then
                    [[ "$target_core" == "xray" ]] && HY2_CORE="xray" || HY2_CORE=""
                    changed=true
                    log_info "$(t2 "应用后将由 $target_core 承载" "Will be hosted by $target_core once applied")"
                    [[ "$target_core" == "xray" && ! -x "$XRAY_BIN" ]] && \
                        log_info "$(t2 "Xray 尚未安装，应用时会先安装" "Xray is not installed yet; it will be installed when applying")"
                fi ;;

            # ---- AnyTLS padding ----
            anytls:4|anytls_reality:4)
                ANYTLS_PADDING_B64="$(gen_anytls_padding | base64 -w0)"
                log_info "padding scheme 已重新随机生成"
                changed=true ;;

            *)
                log_warn "无效选择 / invalid choice"
                sleep 1 ;;
        esac
    done

    if ! $changed; then
        log_info "未做任何修改 / No changes"
        return 0
    fi

    # Snapshot existing .env and self-signed cert/key so any apply failure
    # leaves the previous node state and running service intact.
    local node_file="$NODES_DIR/${CURRENT_NODE_NAME}.env"
    local cert_file="$SINGBOX_CERT_DIR/${CURRENT_NODE_NAME}.crt"
    local key_file="$SINGBOX_CERT_DIR/${CURRENT_NODE_NAME}.key"
    local edit_snap_dir=""
    edit_snap_dir=$(mktemp -d) || return 1
    cp -p -- "$node_file" "$edit_snap_dir/node.env" || { rm -rf -- "$edit_snap_dir"; return 1; }
    [[ -f "$cert_file" ]] && cp -p -- "$cert_file" "$edit_snap_dir/node.crt"
    [[ -f "$key_file" ]] && cp -p -- "$key_file" "$edit_snap_dir/node.key"

    _cmd_edit_rollback() {
        local core_to_restore="$1"
        cp -p -- "$edit_snap_dir/node.env" "$node_file" 2>/dev/null || true
        [[ -f "$edit_snap_dir/node.crt" ]] && cp -p -- "$edit_snap_dir/node.crt" "$cert_file" 2>/dev/null || true
        [[ -f "$edit_snap_dir/node.key" ]] && cp -p -- "$edit_snap_dir/node.key" "$key_file" 2>/dev/null || true
        if [[ "$core_to_restore" == "singbox" ]]; then
            singbox_sync >/dev/null 2>&1 || log_error "Rollback of sing-box failed; run regen manually"
        else
            write_config >/dev/null 2>&1 && { [[ "$proto_type" != "hysteria2" ]] || hy2_hop_sync >/dev/null 2>&1; } && \
                service_restart xray >/dev/null 2>&1 || log_error "Rollback of Xray failed; run regen manually"
        fi
        rm -rf -- "$edit_snap_dir"
    }

    # 写回 .env（save_env 会按当前全局变量重写该节点配置）
    save_env

    # 自签名 TLS 协议改了 SNI：重新生成证书（CN 跟随新 SNI）。与承载内核无关。
    if [[ "$proto_type" == "anytls" || ( "$proto_type" == "hysteria2" && -z "$HY2_DOMAIN" ) ]] && $sni_changed; then
        rm -f "$cert_file" "$key_file" 2>/dev/null
        if ! gen_selfsigned_cert "$CURRENT_NODE_NAME" "$SNI"; then
            log_error "Failed to regenerate self-signed certificate; restoring previous node state"
            _cmd_edit_rollback "$(node_core_of "$proto_type" "$hy2_core_before")"
            return 1
        fi
    fi

    # 重新生成对应内核配置并重启
    if [[ "$proto_type" == "hysteria2" && "${HY2_CORE:-}" != "$hy2_core_before" ]]; then
        if ! hy2_switch_core "$hy2_core_before"; then
            # Restore any other fields edited in the same session alongside core switch.
            cp -p -- "$edit_snap_dir/node.env" "$node_file" 2>/dev/null || true
            [[ -f "$edit_snap_dir/node.crt" ]] && cp -p -- "$edit_snap_dir/node.crt" "$cert_file" 2>/dev/null || true
            [[ -f "$edit_snap_dir/node.key" ]] && cp -p -- "$edit_snap_dir/node.key" "$key_file" 2>/dev/null || true
            rm -rf -- "$edit_snap_dir"
            log_error "$(t2 "应用失败：未能切换承载内核，节点仍由原内核承载" \
                "Apply failed: the node could not be moved and stays on its previous core")"
            return 1
        fi
        open_node_firewall_ports "$proto_type"
    elif [[ "$(node_core_of "$proto_type" "$HY2_CORE")" == "singbox" ]]; then
        if ! singbox_sync; then
            log_error "应用失败：sing-box 配置无效，正在回滚"
            show_proxy_service_failure_logs "$SINGBOX_SERVICE" /var/log/sing-box.log
            _cmd_edit_rollback "singbox"
            return 1
        fi
        open_node_firewall_ports "$proto_type"
    else
        if ! write_config; then
            log_error "应用失败：Xray 配置无效，正在回滚"
            _cmd_edit_rollback "xray"
            return 1
        fi
        if [[ "$proto_type" == "hysteria2" ]] && ! hy2_hop_sync; then
            log_error "应用失败：端口跳跃规则同步失败，正在回滚"
            _cmd_edit_rollback "xray"
            return 1
        fi
        if ! service_restart xray; then
            log_error "Xray service restart failed after edit; rolling back"
            show_proxy_service_failure_logs xray /var/log/xray/error.log
            _cmd_edit_rollback "xray"
            return 1
        fi
        sleep 1
        if ! service_is_active xray; then
            log_error "Xray service failed to become active after edit; rolling back"
            show_proxy_service_failure_logs xray /var/log/xray/error.log
            _cmd_edit_rollback "xray"
            return 1
        fi
        open_node_firewall_ports "$proto_type"
    fi

    rm -rf -- "$edit_snap_dir"
    log_info "节点已更新 / Node updated"
    show_info
}

cmd_uninstall() {
    log_info "$(msg uninstalling)"
    # 清理定时重启计划（service/timer 或 crontab 条目）
    remove_xray_restart_schedule
    service_stop xray
    service_disable xray

    # 清除 Hysteria2 端口跳跃的 NAT 规则与 helper
    hy2_hop_remove
    # 移除服务沙箱加固的 drop-in 与跳过标记
    service_hardening_remove xray
    service_hardening_remove "$SINGBOX_SERVICE"
    rm -f -- "$(service_hardening_skip_marker xray)" "$(service_hardening_skip_marker "$SINGBOX_SERVICE")"

    # Remove Xray directly without downloading/running any remote uninstall script.
    rm -f -- "$XRAY_BIN" "${XRAY_BIN}".bak-*
    rm -f -- "$XRAY_CONF"
    rm -rf -- "$(dirname "$XRAY_CONF")" /usr/local/share/xray /var/log/xray
    rm -f -- /etc/systemd/system/xray.service /etc/systemd/system/xray@.service /etc/init.d/xray
    rm -rf -- /etc/systemd/system/xray.service.d

    # Remove sing-box (AnyTLS / Hysteria2) binary, backups, config, and unit files.
    if [[ -f "$SINGBOX_BIN" ]] || [[ -d "$SINGBOX_DIR" ]] || [[ -f /etc/systemd/system/sing-box.service ]] || [[ -f /etc/init.d/sing-box ]]; then
        service_stop "$SINGBOX_SERVICE"
        service_disable "$SINGBOX_SERVICE"
        rm -f -- "$SINGBOX_BIN" "${SINGBOX_BIN}".bak-*
        rm -rf -- "$SINGBOX_DIR"
        rm -f -- /etc/systemd/system/sing-box.service /etc/init.d/sing-box /var/log/sing-box.log
        rm -rf -- /etc/systemd/system/sing-box.service.d
    fi

    # Remove geodata helper and scheduled cron job.
    rm -f -- "$GEODATA_HELPER"
    if command -v crontab &>/dev/null; then
        local existing_cron filtered_cron
        if existing_cron=$(crontab -l 2>/dev/null); then
            filtered_cron=$(printf '%s\n' "$existing_cron" | grep -vF "$GEODATA_CRON_MARKER" || true)
            if [[ "$filtered_cron" != "$existing_cron" ]]; then
                printf '%s\n' "$filtered_cron" | crontab - 2>/dev/null || true
            fi
        fi
    fi

    # Remove standalone tool wrappers installed by install_standalone_tools.
    local tool_name
    for tool_name in xray-info xray-ports xray-logs xray-bbr xray-swap xray-warp xray-f2b xray-timesync; do
        rm -f -- "/usr/local/bin/${tool_name}"
    done

    # Clean up proxy-hub state, node configs, cache, key, and metadata directories.
    rm -f -- "$LANG_FILE" "$NETSTACK_FILE" "$CACHE_FILE" "$ENCRYPTION_KEY_FILE" "$UPGRADE_STATE_FILE" "$XRAY_RESTART_CONF"
    rm -rf -- "$NODES_DIR" "$SERVICE_HARDENING_STATE_DIR"
    rmdir -- "$(dirname "$XRAY_RESTART_CONF")" 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true

    log_info "$(msg uninstall_complete)"
}

cmd_test_sni() {
    local total=${#SNI_LIST[@]}
    log_info "$(msg testing_sni) ($(msg total_domains): $total)"
    echo ""

    declare -A latency_map

    # 使用并行测试（带详细输出）
    test_domains_parallel_verbose latency_map

    echo ""

    # 显示排序结果（前10名）
    if [[ ${#latency_map[@]} -gt 0 ]]; then
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo -e "${GREEN}                     Top 10 $(msg best_latency)${NC}"
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo ""

        # 排序并显示前10
        for domain in "${!latency_map[@]}"; do
            echo "${latency_map[$domain]} $domain"
        done | sort -n | head -10 | while read -r lat dom; do
            printf "  ${GREEN}%4dms${NC}  %s\n" "$lat" "$dom"
        done

        echo ""
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    fi

    log_info "$(msg test_complete)"
}

cmd_health() {
    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${GREEN}                     $(msg health_check)${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""

    local all_ok=true

    # 1. 仅检查实际被节点使用的代理内核。
    if [[ "$(xray_node_count)" -gt 0 ]]; then
        if service_is_active xray; then
            echo -e "  ${GREEN}✓${NC} Xray service is running"
        else
            echo -e "  ${RED}✗${NC} Xray service is not running"
            all_ok=false
        fi
    fi

    if [[ "$(singbox_node_count)" -gt 0 ]]; then
        if service_is_active "$SINGBOX_SERVICE"; then
            echo -e "  ${GREEN}✓${NC} sing-box service is running (AnyTLS/Hysteria2)"
        else
            echo -e "  ${RED}✗${NC} sing-box service is not running (AnyTLS/Hysteria2)"
            all_ok=false
        fi
    fi

    # 内核安全基线：服务在跑不代表版本安全。这里只告警，不计入"检查失败"——
    # 节点本身是可用的，只是应该尽快更新。
    local gap_name gap_installed gap_baseline gap_command
    while read -r gap_name gap_installed gap_baseline; do
        [[ -n "$gap_name" ]] || continue
        gap_command="xray-update"
        [[ "$gap_name" == "sing-box" ]] && gap_command="singbox-update"
        echo -e "  ${YELLOW}!${NC} $gap_name v$gap_installed $(t2 "低于安全基线" "is below the security baseline") v$gap_baseline  ${GRAY}→ bash $0 $gap_command${NC}"
    done < <(core_baseline_gaps)

    # 2. 检查节点数量
    local node_count
    node_count=$(count_nodes)
    if [[ $node_count -gt 0 ]]; then
        echo -e "  ${GREEN}✓${NC} $node_count node(s) configured"
    else
        echo -e "  ${RED}✗${NC} No nodes configured"
        all_ok=false
    fi

    # 3. 检查每个节点的端口和 SNI
    for node_file in "$NODES_DIR"/*.env; do
        [[ -f "$node_file" ]] || continue
        local n_name n_port n_sni n_xhttp_port n_protocol_type
        n_name=$(basename "$node_file" .env)
        n_port=$(safe_read_config_value "$node_file" "PORT")
        n_sni=$(safe_read_config_value "$node_file" "SNI")
        n_xhttp_port=$(safe_read_config_value "$node_file" "XHTTP_PORT")
        n_protocol_type=$(safe_read_config_value "$node_file" "PROTOCOL_TYPE")

        # 向后兼容：旧配置没有 PROTOCOL_TYPE，根据端口判断
        if [[ -z "$n_protocol_type" ]]; then
            if [[ -n "$n_port" ]] && [[ -n "$n_xhttp_port" ]]; then
                n_protocol_type="both"
            elif [[ -n "$n_xhttp_port" ]]; then
                n_protocol_type="xhttp"
            else
                n_protocol_type="vision"
            fi
        fi

        echo ""
        echo -e "  ${BLUE}Node: $n_name${NC} (${n_protocol_type})"

        # 根据协议类型检查端口
        if [[ "$n_protocol_type" == "vision" || "$n_protocol_type" == "both" ]] && [[ -n "$n_port" ]]; then
            if ss -lnt | grep -qE ":${n_port}\s"; then
                echo -e "    ${GREEN}✓${NC} Vision port $n_port is listening"
            else
                echo -e "    ${RED}✗${NC} Vision port $n_port is not listening"
                all_ok=false
            fi
        fi

        if [[ "$n_protocol_type" == "xhttp" || "$n_protocol_type" == "both" ]] && [[ -n "$n_xhttp_port" ]]; then
            if ss -lnt | grep -qE ":${n_xhttp_port}\s"; then
                echo -e "    ${GREEN}✓${NC} XHTTP port $n_xhttp_port is listening"
            else
                echo -e "    ${RED}✗${NC} XHTTP port $n_xhttp_port is not listening"
                all_ok=false
            fi
        fi

        if [[ "$n_protocol_type" == "anytls" || "$n_protocol_type" == "anytls_reality" ]] && [[ -n "$n_port" ]]; then
            if ss -lnt | grep -qE ":${n_port}\s"; then
                echo -e "    ${GREEN}✓${NC} AnyTLS port $n_port is listening"
            else
                echo -e "    ${RED}✗${NC} AnyTLS port $n_port is not listening"
                all_ok=false
            fi
        fi

        if [[ "$n_protocol_type" == "shadowsocks" ]] && [[ -n "$n_port" ]]; then
            if ss -lnt 2>/dev/null | grep -qE ":${n_port}([[:space:]]|$)"; then
                echo -e "    ${GREEN}✓${NC} Shadowsocks TCP port $n_port is listening"
            else
                echo -e "    ${RED}✗${NC} Shadowsocks TCP port $n_port is not listening"
                all_ok=false
            fi
            if ss -lnu 2>/dev/null | grep -qE ":${n_port}([[:space:]]|$)"; then
                echo -e "    ${GREEN}✓${NC} Shadowsocks UDP port $n_port is listening"
            else
                echo -e "    ${RED}✗${NC} Shadowsocks UDP port $n_port is not listening"
                all_ok=false
            fi
            continue
        fi

        if [[ "$n_protocol_type" == "hysteria2" ]] && [[ -n "$n_port" ]]; then
            if ss -lnu 2>/dev/null | grep -qE ":${n_port}([[:space:]]|$)"; then
                echo -e "    ${GREEN}✓${NC} Hysteria2 UDP port $n_port is listening"
            else
                echo -e "    ${RED}✗${NC} Hysteria2 UDP port $n_port is not listening"
                all_ok=false
            fi
            continue
        fi

        # Probe SNI respecting the configured network stack and TLS 1.3 support.
        if [[ -n "$n_sni" ]]; then
            local health_family_flag health_tls_flag
            local -a health_probe_args=()
            health_family_flag=$(netstack_openssl_family)
            [[ -n "$health_family_flag" ]] && health_probe_args+=("$health_family_flag")
            health_tls_flag=$(sni_tls13_flag)
            [[ -n "$health_tls_flag" ]] && health_probe_args+=("$health_tls_flag")
            if timeout 3 openssl s_client ${health_probe_args[@]+"${health_probe_args[@]}"} -connect "${n_sni}:443" -servername "$n_sni" </dev/null &>/dev/null; then
                echo -e "    ${GREEN}✓${NC} SNI ($n_sni) is reachable"
            else
                echo -e "    ${YELLOW}!${NC} SNI ($n_sni) connection timeout"
            fi
        fi
    done

    echo ""
    if $all_ok; then
        echo -e "  ${GREEN}All checks passed! Nodes are healthy.${NC}"
    else
        echo -e "  ${RED}Some checks failed. Please review above.${NC}"
    fi
    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
}

# ============== IP 变更检测与更新 ==============

cmd_update_ip() {
    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${GREEN}                     $(msg update_ip)${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""

    # 检查是否有节点
    local node_count
    node_count=$(count_nodes)
    if [[ $node_count -eq 0 ]]; then
        log_error "$(msg update_ip_no_nodes)"
        return 1
    fi

    # 检测当前公网 IP。探测范围与网络栈设置一致：未被选中的协议族不再探测，
    # 因此也不会把它写回节点文件（节点里已有的旧值原样保留，不做删除）。
    log_info "$(msg update_ip_detecting)"
    local current_ipv4="" current_ipv6="" netstack
    netstack=$(netstack_mode)
    [[ "$netstack" != "v6" ]] && current_ipv4=$(get_ipv4)
    [[ "$netstack" != "v4" ]] && current_ipv6=$(get_ipv6)

    if [[ -z "$current_ipv4" ]] && [[ -z "$current_ipv6" ]]; then
        log_error "$(msg update_ip_detect_fail)"
        return 1
    fi

    [[ -n "$current_ipv4" ]] && echo -e "  ${BLUE}$(msg update_ip_current) IPv4:${NC} $current_ipv4"
    [[ -n "$current_ipv6" ]] && echo -e "  ${BLUE}$(msg update_ip_current) IPv6:${NC} $current_ipv6"
    echo ""

    # 逐节点对比并更新各自存储的 IP。
    #
    # 旧实现以"第一个节点"的存储 IP 作为全局基准来判断是否变更：当基准节点
    # 恰好已经是新 IP（例如在换 IP 之后才新增的节点排在最前）时，会被误判为
    # "无变化"而提前返回，导致换 IP 之前就存在的旧节点不会被同步，其分享链接
    # 仍显示旧 IP。这里改为对每个节点用其自身存储的 IP 单独比较与更新。
    log_info "$(msg update_ip_updating)"
    local updated_count=0

    for node_file in "$NODES_DIR"/*.env; do
        [[ -f "$node_file" ]] || continue
        local n_name n_v4 n_v6 n_changed detail
        n_name=$(basename "$node_file" .env)
        n_v4=$(safe_read_config_value "$node_file" "SERVER_IPV4")
        # 向后兼容：没有 SERVER_IPV4 时回退到 SERVER_IP
        [[ -z "$n_v4" ]] && n_v4=$(safe_read_config_value "$node_file" "SERVER_IP")
        n_v6=$(safe_read_config_value "$node_file" "SERVER_IPV6")
        n_changed=false
        detail=""

        # IPv4：仅当检测到当前 IPv4 且与该节点存储值不同时才更新
        if [[ -n "$current_ipv4" ]] && [[ "$current_ipv4" != "$n_v4" ]]; then
            if grep -q "^SERVER_IP=" "$node_file"; then
                sed -i "s|^SERVER_IP=.*|SERVER_IP=${current_ipv4}|" "$node_file"
            else
                echo "SERVER_IP=${current_ipv4}" >> "$node_file"
            fi
            if grep -q "^SERVER_IPV4=" "$node_file"; then
                sed -i "s|^SERVER_IPV4=.*|SERVER_IPV4=${current_ipv4}|" "$node_file"
            else
                echo "SERVER_IPV4=${current_ipv4}" >> "$node_file"
            fi
            detail+="\n    IPv4: ${RED}${n_v4:-N/A}${NC} → ${GREEN}${current_ipv4}${NC}"
            n_changed=true
        fi

        # IPv6：同理
        if [[ -n "$current_ipv6" ]] && [[ "$current_ipv6" != "$n_v6" ]]; then
            if grep -q "^SERVER_IPV6=" "$node_file"; then
                sed -i "s|^SERVER_IPV6=.*|SERVER_IPV6=${current_ipv6}|" "$node_file"
            else
                echo "SERVER_IPV6=${current_ipv6}" >> "$node_file"
            fi
            detail+="\n    IPv6: ${RED}${n_v6:-N/A}${NC} → ${GREEN}${current_ipv6}${NC}"
            n_changed=true
        fi

        if $n_changed; then
            echo -e "  ${GREEN}✓${NC} $(msg update_ip_node_updated): ${n_name}${detail}"
            updated_count=$((updated_count + 1))
        fi
    done

    # 所有节点的 IP 均已是最新，无需任何更新
    if [[ $updated_count -eq 0 ]]; then
        echo ""
        echo -e "  ${GREEN}✓${NC} $(msg update_ip_no_change)"
        echo ""
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        return 0
    fi

    echo ""
    log_info "$(msg update_ip_done) ($updated_count)"

    # 更新全局变量。IPv6 Only 主机上 current_ipv4 为空，此时保留原值；
    # SERVER_IP 没有独立的探测来源，必须按 `set -u` 安全的方式展开。
    [[ -n "$current_ipv4" ]] && SERVER_IPV4="$current_ipv4"
    [[ -n "$current_ipv6" ]] && SERVER_IPV6="$current_ipv6"
    SERVER_IP="${current_ipv4:-${SERVER_IP:-}}"

    # 重新同步所有实际使用的代理内核。
    log_info "$(msg update_ip_regen)"
    if cmd_regenerate; then
        echo ""
        echo -e "  ${GREEN}✓${NC} $(msg update_ip_complete)"
    else
        log_error "Failed to synchronize proxy config after IP update"
        return 1
    fi

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
}

# ============== 网络栈（IPv4 / IPv6）设置 ==============
#
# 这是实例级设置，一次决定四件事：Xray/sing-box inbound 的监听地址与
# sockopt.v6only、Xray freedom 出站的 domainStrategy、SNI 测速使用的协议族，
# 以及分享链接/二维码输出哪一族地址。因此切换后必须重建两个内核的配置并重启。

# 三档的展示名。纯标签使用中英同排的固定文案，不再为它们各占一对 msg() 映射；
# 带语义的提示语仍然走 msg()。
netstack_label() {
    case "${1:-}" in
        v4) printf '%s' "IPv4 only / 仅 IPv4" ;;
        v6) printf '%s' "IPv6 only / 仅 IPv6" ;;
        *)  printf '%s' "IPv4 & IPv6 / 双栈" ;;
    esac
}

# 所选协议族当前是否真的有公网地址；dual 只要求至少有一个。
netstack_address_available() {
    case "${1:-}" in
        v4) [[ -n "$(get_ipv4)" ]] ;;
        v6) [[ -n "$(get_ipv6)" ]] ;;
        *) [[ -n "$(get_ipv4)" || -n "$(get_ipv6)" ]] ;;
    esac
}

# 保存并让新设置生效。任何一步失败都恢复原设置并再次重建配置，避免留下
# "文件里写着新档、运行中的内核却是旧配置"的不一致状态。
netstack_apply() {
    local mode="$1"
    local previous
    previous=$(netstack_mode)

    if [[ "$mode" == "$previous" ]]; then
        log_info "$(msg netstack_current): $(netstack_label "$mode")"
        return 0
    fi

    if ! netstack_save "$mode"; then
        log_error "$(msg netstack_apply_failed)"
        return 1
    fi
    rm -f -- "$CACHE_FILE" 2>/dev/null || true

    # 还没有任何节点时没有配置可重建，保存即可。
    if [[ "$(count_nodes)" -eq 0 ]]; then
        log_info "$(msg netstack_applied): $(netstack_label "$mode")"
        return 0
    fi

    if cmd_regenerate; then
        log_info "$(msg netstack_applied): $(netstack_label "$mode")"
        return 0
    fi

    log_error "$(msg netstack_apply_failed)"
    netstack_save "$previous" || log_error "Failed to restore previous network stack setting"
    cmd_regenerate >/dev/null 2>&1 || \
        log_error "Manual recovery may be required: run the regenerate command"
    return 1
}

cmd_netstack() {
    if ! is_root; then
        log_error "$(msg run_as_root)"
        return 1
    fi

    # 非交互入口：ipstack=dual|v4|v6（同时接受 both / ipv4 / ipv6 / 4 / 6）。
    # 这条路径不提问，地址缺失只告警，避免脚本化调用被卡住。
    if [[ -n "${ipstack:-}" ]]; then
        local env_mode
        if ! env_mode=$(netstack_normalize "$ipstack"); then
            log_error "Invalid ipstack value: $ipstack (expected dual, v4, or v6)"
            return 1
        fi
        netstack_address_available "$env_mode" || log_warn "$(msg netstack_no_address)"
        netstack_apply "$env_mode"
        return
    fi

    local choice current mode answer
    while true; do
        current=$(netstack_mode)
        echo ""
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo -e "${GREEN}                     $(msg netstack_title)${NC}"
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        echo ""
        echo -e "  $(msg netstack_current): ${YELLOW}$(netstack_label "$current")${NC}"
        echo ""
        echo -e "  ${GREEN}1.${NC} $(netstack_label dual)  ${GRAY}(default)${NC}"
        echo -e "  ${GREEN}2.${NC} $(netstack_label v4)"
        echo -e "  ${GREEN}3.${NC} $(netstack_label v6)"
        echo ""
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        echo -e "  ${RED}0.${NC} $(msg xray_release_back)"
        echo ""
        echo -n "  $(msg menu_choice) [0-3]: "
        read -r choice

        case "$choice" in
            1) mode="dual" ;;
            2) mode="v4" ;;
            3) mode="v6" ;;
            0|"") return 0 ;;
            *) continue ;;
        esac

        # 选了某一族却探测不到对应地址时先拦一道。这道确认放在选择时刻，而不是放在
        # detect_network_stack：安装流程里那是裸调用，返回非零会被 `set -e` 变成
        # 整个进程退出。
        if ! netstack_address_available "$mode"; then
            log_warn "$(msg netstack_no_address)"
            echo -n "  $(msg netstack_confirm) [y/N]: "
            read -r answer
            if [[ "$answer" != "y" && "$answer" != "Y" ]]; then
                continue
            fi
        fi

        netstack_apply "$mode"
        return
    done
}
