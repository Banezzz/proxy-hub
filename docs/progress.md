# 变更记录

## 2026-12-26 — 全面审查修复、结构债务清理与 CI 接入

对全仓 11 个模块、loader 与测试套进行系统审查并按细粒度提交逐项修复：

- **结构与测试基础设施**：退役 10 层 9,200+ 行历史单体基线 `.patch` 链，单模块行数上限调整为 1800 行，并新增 `.github/workflows/ci.yml` 在 push / PR 上运行语法检查、bundle 一致性校验与全量沙箱测试。
- **Loader 与 Xray 事务回归修复**：
  - `proxy-hub.sh` 被 `source` 调用时保存并恢复调用方的 `HUP` trap（修复 `test_loader.sh` 回归）。
  - `xray_preserve_transaction_target` 适配 GNU coreutils >= 9.3 下 `mv -n` 目标冲突返回非零的行为，正确置位 `XRAY_RECOVERY_EXTERNAL_CONFLICT=1`（修复 `test_xray_transaction.sh`）。
- **配置读写与安全性**：
  - `safe_read_config_value` 白名单补齐 `~`（与 `validate_hy2_password` 对齐），`safe_load_node_config` 补读 `ANYTLS_PADDING_B64`。
  - `encrypt_value` / `decrypt_value` 改为 `openssl -pass file:<keyfile>` 并在 `umask 077` 下创建密钥文件，避免密钥出现在 `/proc/<pid>/cmdline`。
  - `write_config` / `write_singbox_config` 改为同目录临时文件渲染校验后再原子 `mv -f` 替换线上配置；`validate_xray_config` 优先使用 `xray run -test -config` 并兼容旧版 `-test`。
  - `singbox_sync` 在剩余 0 节点时不再吞掉 `hy2_hop_sync` 失败。
- **安装、编辑、端口、日志、卸载与升级加固**：
  - `cmd_install` 中 `ipstack=` 变更在安装失败时回滚至原网络栈并清理过期的 SNI 缓存；`save_latency_cache`/`load_latency_cache` 按网络栈隔离；并行 SNI 测速改为等待 worker PID 并对自定义域名去重，避免重复域名死循环。
  - `gen_anytls_password` 增加 URI/配置安全字符校验；`swap_create` 校验正整数与合法范围。
  - `cmd_edit` 修改前快照 `.env` 与自签名证书，任一步失败自动回滚；Xray 编辑路径补齐 `service_is_active` 健康检查，ACME 节点修改 SNI 经 `apply_hy2_acme_domain` 校验，UDP 端口变更校验跳跃范围冲突。
  - `cmd_list` 解密敏感字段展示、`cmd_status` 支持 `xhttp`/`both` 端口、`cmd_health` 补齐 Shadowsocks TCP+UDP 监听检查与协议族/TLS 1.3 SNI 探测；`show_menu` 按双内核运行状态显示指示灯，`main_menu`/`cmd_tools` 在 `set -e` 下捕获命令非零退出并修正工具菜单序号。
  - `cmd_ports` 改写为多协议按节点安全改端口并保留 SSH 事务回滚；`cmd_logs` 新增 `sing-box` 日志查看；`install_standalone_tools` 指向 `proxy-hub.sh` / `proxy-hub`。
  - `cmd_uninstall` 移除未校验远程卸载脚本下载，改为本地彻底清理二进制、备份、state、cron、wrapper 与缓存；`singbox_install_release` 回滚改用 `mktemp` 暂存；`upgrade_apply` 清除固定版本环境变量覆盖并尊重服务加固 `.skip` 标记。

验证方式：新增 `tests/test_audit_fixes.sh`，并全量通过全部 13 个测试套与 `git diff --check`。

## 2026-12-10 — SNI 测速全部失败时不再无声退出

移植 7 月留在 `claude/vless-tcp-reality-panel-2uz461` 分支上、一直没有合并的修复。

- **现象**：SNI 候选域名全部测速失败（出口被墙、DNS 被拦、`openssl s_client` 超时）
  时，安装或编辑节点在打印"all test domains timed out"之后直接以状态 1 退出，没有
  任何提示。`vision`、`xhttp`、`both`、`anytls`、`anytls_reality` 未指定 `reym=` 时都会
  走到这里。
- **根因**：`select_best_sni` 以 `prompt_sni_choice "" ""` 调用，后者用 `local -n` 绑定
  两个数组名；空名使绑定失败，随后展开未定义的 nameref 在 `set -u` 下终止进程，而
  两处 `2>/dev/null` 把 bash 的报错一并吞掉。
- **修复**：传入真实的空数组；`prompt_sni_choice` 对空名退化为空列表，不再屏蔽错误。
  菜单照常出现，手动输入与默认域名仍可用。

影响范围：`lib/30_provision_network.sh` 的 `select_best_sni` 与 `prompt_sni_choice`。
测速有结果时的行为不变。

验证方式：`tests/test_remote_branch_features.sh` 新增 `sni-zero-results-contract`，在
pty 下驱动 `select_best_sni`、让全部测速失败，断言进入菜单并选中默认域名；该场景在
未修复的代码上以"exit 1"失败。基线补丁新增 `tests/fixtures/sni-zero-results.patch`。

## 2026-11-18 — 协议刷新的后续：Xray 承载 Hysteria2、shortId 升级项

叠在同日的配置加密修复（见下一条）之上。

- **Hysteria2 可由 Xray 承载**。`hy2core=xray`（安装）或节点编辑里的"切换承载内核"。
  默认仍是 sing-box；两个后端对客户端等价，分享链接不变。节点归属的判断收拢到
  `node_core_of` 一处。Xray 不支持的组合（ACME、OpenRC 上的端口跳跃、低于 v26.3.27）
  在写入任何东西之前被拒绝。端口跳跃的 NAT 规则同时挂到 xray 服务。
- **升级向导新增 `node.<name>.shortid`**（可选、会改链接、默认不勾选），说明里写明
  收益有限。
- `help` 补上协议刷新时新增却没有列出的 Hysteria2 / REALITY / VLESS 安装参数。
- **合并前的审查修复（2026-12-10）**：
  - 从 sing-box 切到 Xray 原先必然失败：`cmd_regenerate` 先用新配置重启 Xray，而
    sing-box 仍占着同一个 UDP 端口；节点文件此时已写成 `HY2_CORE=xray`，每次重试都
    失败。现在由 `hy2_apply_core` 先让 sing-box 放下端口；失败时 `hy2_switch_core`
    把节点退回原内核，即使失败的那个内核起不来也能恢复。
  - 编辑菜单设置端口跳跃范围时补上 OpenRC + Xray 的拒绝，与安装、切换一致
    （`hy2_edit_hop_range`），此前可绕过，重启后规则丢失。
  - 未安装 Xray 时切换不再误报"Xray 版本过低"；改为应用时安装、装好后核对版本。

影响范围：Hysteria2 的安装、编辑、回滚、两个内核的配置渲染与节点计数、端口跳跃
drop-in；升级扫描与执行；`help`。节点 env 新增可选字段 `HY2_CORE`。

兼容性：

- `HY2_CORE` 缺失即 sing-box，既有 Hysteria2 节点的归属、配置与链接都不变。
- `rollback_candidate_node` 增加可选的第三个参数（内核），省略时按协议的默认归属，
  既有调用方式不变。
- Xray 承载的 Hysteria2 沿用配置加密修复后的约定：密文解不开时整次渲染失败。

验证方式：`bash tests/test_protocol_refresh.sh`（27 个场景）与
`bash tests/test_upgrade.sh`。Hysteria2 的两个后端在提供真实内核时由
`hysteria2-interop` 场景做回环互通：真实 Xray 26.11.9 / sing-box 1.14.4 作服务端、
真实 sing-box 作客户端，每个后端 6 次探测（明文、错误密码、多余混淆、匹配的
Salamander、缺混淆、错误混淆密码）加 1 个无入站对照，共 13 次，全部符合预期。这同时
是 sing-box 后端 Salamander 选项的首次端到端证据。`xray -test` 不能替代这一步：实测
它接受了传输键写错的 Hysteria2 入站，也接受了没有 TLS 的版本。

审查修复的验证：`hysteria2-core-switch` 场景用模拟服务建模"两个内核不能监听同一个
UDP 端口"，覆盖双向切换、Xray 或 sing-box 起不来时的恢复、Xray 未安装与版本过低、
OpenRC 上的跳跃范围；原来的"先重启 Xray"顺序在该模型下失败，四处修复逐一撤掉时场景
都会失败。

未验证：Xray 承载的 Hysteria2 在 IPv6 上的行为（验证环境没有 IPv6），以及切换内核在
真实 Xray / sing-box 上的端口释放（审查环境无法运行真实内核，端口冲突由模拟服务
建模），前者见 `docs/audits.md`。菜单的读终端部分本身没有自动化测试，它调用的
`hy2_switch_core` 与 `hy2_edit_hop_range` 有。`tests/test_loader.sh` 与
`tests/test_xray_transaction.sh` 在该环境中仍各有一个与本轮无关、改动前就存在的失败
用例。

## 2026-11-18 — 修复可选配置加密写出多行密文

`ENABLE_CONFIG_ENCRYPTION=true` 且密钥文件存在时，节点文件里的敏感字段会被写坏。
这个开关没有文档、默认关闭，缺陷早于协议刷新；协议刷新新增的五个敏感字段沿用了同一
函数，同样受影响。

- **根因**：`encrypt_value` 用 `openssl enc -a`，base64 每 64 个字符换行。明文达到
  32 字节（UUID、REALITY 私钥、ML-DSA-65 种子、VLESS decryption、SS2022 的 256 位
  密钥等）时密文是两行，`save_env` 把第二行写成没有键的裸行，逐行读取时被丢弃。
- **修复**：加密与解密都加 `-A`，密文恒为单行。解密必须同时加：不加时 OpenSSL 3.0
  拒绝超过约 1KB 的单行 base64。
- **失败语义**：`decrypt_value` 解不开时原先回显密文，而 openssl 在报错前已经输出了
  解开的前几个分组，实际流进配置的是"前 16 字节明文 + 密文"。现在 stdout 为空并返回
  非零，stderr 指明节点与字段；密钥文件缺失也按失败处理。`write_config`、
  `write_singbox_config`、`load_node_for_edit` 及展示路径遇到这种节点时整体失败，
  不替换现有配置、不改写节点文件。
- **展示路径**：`get_share_link`、`show_node_qrcodes`、`show_info` 原先只解密
  Hysteria2 与 AnyTLS 的密码，Vision/XHTTP/Shadowsocks 节点在启用加密时会把密文当作
  UUID 或密码印进分享链接。四条"装入全局变量"的路径现在统一经过新增的
  `decrypt_node_secrets`，`load_node_for_edit` 里逐字段的解密随之收敛到同一份清单。

影响范围：`lib/00_security_state.sh`（`encrypt_value`、`decrypt_value`、新增
`decrypt_node_secrets`）、`lib/40_config_share.sh`（两个渲染函数与三个展示函数）、
`lib/50_node_commands.sh`（`load_node_for_edit`）。未启用加密的安装只多了一次对明文的
原样透传，节点文件格式、渲染结果与链接不变。

兼容性：

- 旧版本写出的**短**密文（明文不超过 31 字节，本来就是单行）继续可读。
- 旧版本写出的**长**密文不可恢复，涉及的节点现在在渲染、编辑和展示时报错而不是产出
  无效凭据；该节点会阻塞 `write_config`，需恢复密钥文件或删除并重建。节点文件自写入后
  若未被 `save_env` 重写，被丢弃的第二行仍以裸行留在对应 `KEY=` 行之后，可手工拼回
  同一行；被重写过的文件里只剩半截密文。
- `decrypt_value` 不再在失败时返回密文，直接调用它的代码必须检查返回值。

验证方式：`tests/test_protocol_refresh.sh` 新增 `config-encryption-round-trip`
场景——带全部十个敏感字段（真实长度）的节点在加密下保存、经 `load_node_for_edit`
读回两轮逐字段比对，关闭加密后重存与原文件逐行一致；断言节点文件每行都是
`KEY=VALUE`、渲染出的 Xray/sing-box 配置与各协议链接只含明文；覆盖 1500 字节值、
旧格式短密文、旧格式截断密文与密钥文件缺失。该场景在修复前的代码上失败。随后重建
manifest/dist，新增 fixture `tests/fixtures/config-encryption.patch` 并登记到
`tests/test_structure.sh`，运行 `docs/dev.md` 的完整验证清单。

## 2026-11-18 — 协议刷新、引导菜单与升级向导

对照上游截至 2026-11 的状态（Xray v26.11.9、sing-box 1.14.4）更新协议层，并为旧版
脚本留下的节点与内核提供迁移路径。

- **升级向导**：`upgrade_scan` 离线扫描内核版本、Xray 配置字段、服务加固、cron、
  sysctl 与每个节点，产出按"对客户端的代价"分类的可升级项（safe / relink / info）。
  打开交互菜单时若有未看过的项会提示一次；向导逐项给出"为什么 / 代价"，推荐项默认
  勾选、回车即执行，会改链接的项需主动勾选并二次确认。执行顺序固定为内核 → 节点与
  配置 → 系统项，节点改动先快照、失败整体恢复。新增 `upgrade`、`upgrade check`、
  `upgrade apply recommended|all|ID`，主菜单新增 `P`。
- **引导菜单**：协议选择、Hysteria2 加固、后量子选项、BBR 菜单都加了逐项说明；复杂
  功能提供回车即用的推荐方案，密码、端口范围、密钥随机生成。脚本化安装不被提问。
- **REALITY**：按内核能力写 `target`（旧内核仍写 `dest`），去掉服务端无效的
  `fingerprint`；默认端口优先 443；shortId 加长为 16 位并支持附加 shortId；候选域名
  移除 Apple/iCloud 系（117 → 102），测速要求 TLS 1.3 并按 ASN/CDN 重排。
- **VLESS**：`both` 节点的 XHTTP 使用独立 UUID/密钥/shortId；可选 VLESS Encryption
  （启用后 XHTTP 也使用 Vision 流控）与 REALITY ML-DSA-65；XHTTP 链接带 `mode=auto`。
- **Hysteria2**：分享链接加入 `pinSHA256`；可选 Salamander 混淆、端口跳跃（专用 NAT
  链 + 随服务启动重下发）与 ACME 证书（按 sing-box 版本选择 provider 或内联写法）。
- **sing-box**：安装与更新强制校验 release 元数据里的 SHA-256，候选 binary 须可执行、
  版本匹配并通过现有配置检查，rename 原子替换，启动失败回滚。新增
  `singbox-version`、`singbox-update`。
- **加固**：服务沙箱 drop-in（健康门之后下发，起不来自动撤销）；GeoData 对照
  `.sha256sum` 校验后原子替换，cron 改走同一 helper；WARP 第三方脚本执行前显示摘要
  并可固定，移除"执行当前目录 menu.sh"的回退；健康检查提示低于安全基线的内核；
  sysctl 模板去掉失效的 `tcp_low_latency`。
- **Shadowsocks 2022** 在菜单与文档中重新定位为中转/落地用途，功能不变。

影响范围：协议选择与安装流程、节点 env schema（新增字段全部可选）、Xray/sing-box
配置渲染、分享链接与二维码、sing-box 安装路径、GeoData 与 WARP 的下载路径、systemd
drop-in、sysctl 调优文件、健康检查输出、主菜单与工具菜单、`help`、卸载清理。

兼容性：

- 既有节点文件无需迁移。缺少新字段的节点在**同一个内核**上渲染结果不变；内核支持
  `target` 时，重建配置会把 `dest` 换成 `target` 并去掉 `fingerprint`，这两处对客户端
  没有影响。
- 既有分享链接继续有效，例外只有用户在向导里主动勾选的 relink 项。Hysteria2 的新
  链接多了 `pinSHA256`，XHTTP 的新链接多了 `mode=auto`，旧链接不受影响。
- 用 `proto=` 等变量驱动的无人值守安装不出现新提问，增强项默认关闭。**完全交互**地
  安装 Hysteria2 时默认选择变为"Salamander 混淆"，这是有意的行为变化。
- 新装的 REALITY 节点默认端口变为 443（空闲时）、shortId 变为 16 位；显式指定的
  端口不受影响。
- sing-box 的安装从"下载即用"变为"摘要缺失即拒绝"，见 `docs/audits.md` 中关于该
  字段未对真实 API 验证的条目。

验证方式：`bash tests/test_protocol_refresh.sh`（23 个场景）与
`bash tests/test_upgrade.sh`（4 个场景）；前者在设置 `PROXY_HUB_TEST_XRAY_BIN` /
`PROXY_HUB_TEST_SINGBOX_BIN` 时用真实的 Xray 26.11.9 与 sing-box 1.14.4 校验渲染出的
配置（REALITY target、多 shortId、拆分凭据、ML-DSA-65、两种认证的 VLESS
Encryption、Salamander、ACME provider）。加固指令集经 systemd 255 的
`systemd-analyze verify`。另在 PTY 下跑过真实的零参数菜单、`help`、`upgrade check`
与 bundle 的 `singbox-version`。随后运行 `bash scripts/build-bundle.sh`、全量语法检查、
仓库完整测试与 `git diff --check`。

未验证的部分记录在 `docs/audits.md`：真实 GitHub API 的摘要字段、ACME 实际签发、
加固下的真实服务启动、客户端对 `mport` 的支持。实现本轮改动的环境中
`tests/test_loader.sh` 与 `tests/test_xray_transaction.sh` 在改动前后都各有一个用例
失败（失败点相同，分别是 `sourced loader caller-state preservation` 与
`late stage arrival is classified as conflict`），其后的用例因此没有执行。

## 2026-07-28 — 网络栈（IPv4 / IPv6）选择

- 新增实例级网络栈设置（`/root/.proxy_hub_netstack`，取值 `dual`/`v4`/`v6`，默认
  `dual`），主菜单 `N`、`netstack`/`ipstack` 命令和 `ipstack=` 环境变量三条入口共用
  同一套规范化、校验与应用逻辑；`netstack` 属于写操作，沿用单实例写锁。
- 三档语义：`dual` 保持通配监听与 Xray 默认 `AsIs` 出站；`v4` 收敛为
  `domainStrategy=UseIPv4`、只测 IPv4 可达 SNI、只探测并输出 IPv4；`v6` 额外写
  `streamSettings.sockopt.v6only`（Xray 转成 `IPV6_V6ONLY`）、`UseIPv6`、只测 IPv6
  可达 SNI、只输出 IPv6。
- `dual` 档产物与本次改动前逐字段一致：通配监听在 Linux 上本就是双栈 socket，
  Xray 文档亦说明 `"0.0.0.0"` 与 `"::"` 等价，因此默认档刻意不改写监听地址——以
  `ipv6.disable=1` 启动的内核上绑定 `"::"` 会让服务无法启动。两个内核在该档也各自
  保留历史写法（Xray `"0.0.0.0"`、sing-box `"::"`）。
- 出站只使用 `UseIPv4`/`UseIPv6` 这类长期存在的枚举值，避免较新的 `UseIPv4v6` 让
  未升级的既有 Xray binary 在 `xray -test` 阶段拒绝配置，把装节点变成安装失败。
- SNI 测速与自定义 SNI 连通性检查按档位附加 `openssl s_client -4/-6`：REALITY 的
  dest 握手由服务器自己发起，v6 Only 主机上只有 A 记录的域名会被测成"可用"，
  从而装出握手必然失败的节点。
- 设置文件按不可信输入处理（缺失/空/符号链接/非法内容一律回退 `dual`，原始内容不
  进入配置也不被求值）；切换按"保存 → 重建两个内核配置 → 重启"执行，任一步失败
  都恢复原设置并再次重建，尚无节点时只保存。

影响范围：Xray/sing-box inbound 监听、Xray freedom 出站、SNI 测速、服务器 IP 探测、
`update-ip`、分享链接与二维码的协议族范围，以及主菜单、`help` 和卸载清理。节点
`.env` schema、UUID、REALITY 密钥、端口与密码均不变。

兼容性：默认 `dual` 与升级前行为一致，既有节点无需重装。切到 `v6` 后查看只记录了
IPv4 的旧节点仍会回退输出单条链接，不会出现"一条链接都没有"。`v4` 档不做 socket
级强制（边界见 `docs/audits.md`）；sing-box 无 `v6only` 等价字段，`v6` 档下
AnyTLS / Hysteria2 仍为双栈绑定。

验证方式：`bash tests/test_netstack.sh` 覆盖三档的监听地址、sockopt 有无与
streamSettings 合并完整性、出站 `domainStrategy`、sing-box 监听、SNI 测速参数、
IP 探测与链接协议族、地址族不匹配旧节点的回退、非法设置回退与切换失败回滚；
另以真实 Xray binary 对三档产物执行 `xray -test -config`；随后运行
`bash scripts/build-bundle.sh`、`bash -n` 全量语法检查、仓库完整测试与
`git diff --check`。

## 2026-07-21 — Xray Release Management

- 新增 `xray-version` 与 `xray-update` CLI，并在中英文系统工具菜单和 `help` 中加入
  Xray Version / Update。版本 resolver 支持 stable、包括 prerelease 的最新非 draft
  release 与固定版本，优先级为 `XRAY_VERSION > XRAY_CHANNEL > stable`，同时兼容
  `xray_version`/`xray_channel` 小写别名。
- 普通节点安装检测到可运行且能报告版本的现有 Xray 时只显示并保留该版本，不再因
  stable 默认值覆盖、升级或降级；全新安装和显式更新复用同一 release 下载/验证路径。
- Xray release zip 必须通过同一官方 release 的 SHA-256 digest；随后继续验证 zip、
  新 binary 可执行且版本匹配，并以新 binary 对现有配置执行现代/旧 CLI 双形式预检。
- 更新在 `/usr/local/bin` 同目录准备 `0755` binary，检查空间后备份；cutover 先把实际
  target 移入 transaction staging 并核对 digest，再以 no-clobber hardlink 发布新 binary；服务
  操作复用 systemd/OpenRC adapter，保留更新前的运行/停止语义，并以服务状态与
  主进程 binary identity 作为完成门。失败会恢复旧 binary 与原服务状态。
- release archive 的成员列表、元数据、成员数、输出、执行时间和解压空间均有上限；
  服务定义通过同目录临时文件原子发布，并以 marker 区分脚本管理内容与用户自定义内容。
- 持久 journal 要求私有 root-owned 目录与 `0600` 单链接文件；首次创建目录会同步其
  父目录。实际停服边界重新核对 PID、binary inode 与 digest，定时重启则由固定
  root-owned helper append-open 同一 lifecycle lock。
- 更新临时目录的完整 canonical ancestor chain 只允许可信 owner/权限或 root-owned sticky
  目录，并记录 leaf 的 device/inode；
  artifact 操作和清理前均拒绝 identity replacement。激活前再次协调服务状态，避免
  原本 inactive 的 Xray 在下载期间被外部启动后仍替换磁盘 binary。激活和恢复都只接受
  journal 记录的旧/新 digest；cutover 并发出现或崩溃恢复时遇到的外部 binary 会原样保留，
  不会被覆盖或删除，且 transaction evidence 保留供人工判定。
- 每个恢复源会在 no-clobber 发布前核对 digest，损坏的 restore stage 可跳过并回退到
  已验证的 displaced/backup；symlink、目录、hash 失败都按外部冲突处理。即使 journal
  已是 committed/rolled-back，清理前仍须证明 canonical target 与该终态一致，并绑定
  已加载 journal 的 inode。备份保留数在任何算术和 recovery cleanup 前严格验证。
- `ordinary-install`、`channel-update`、`fixed-update` 作为操作意图传入事务，lock 内恢复
  pending state 后重新执行 preserve/no-op/refuse/upgrade/reinstall/downgrade/repair 策略。
  named backup 使用独立 inode；所有 live/recovery 终态清理走同一 finalizer，stage 先
  全量预检，dangling journal symlink 与 runtime identity 冲突均保留现场并失败关闭。
  journal rename 后立即更新 transaction inode binding，commit file/directory sync 的单次
  失败仍可完整回滚；恢复源和 terminal target 同时绑定 digest、owner 与记录 mode。
  `/proc` process-set 检查要求 service MainPID 是唯一 Xray 进程，额外 PID 形成 sticky
  conflict，跨后续 recovery 仍阻止 terminal cleanup；OpenRC 无 pidfile fallback 也复用
  该枚举器，不再依赖 `pgrep`。journal pre-rename payload 改为唯一 `mktemp` 并按 inode
  清理，单次写入失败不会阻塞同 token 的下一次 recovery。
- 脚本创建的 `xray.bak-v*-YYYYMMDD-HHMMSS` 默认保留最近 3 份，不触碰其他备份。
  `Ctrl+C` 等可捕获信号在当前进程内回滚；commit journal 发布窗口会先完成 durable
  commit 再重放信号，避免已提交更新被误回滚。`SIGKILL`/断电留下的持久 transaction
  由下一次 Xray 写操作先恢复和验证，自动恢复失败时保留证据并给出人工恢复命令。

影响范围：Xray 的首次安装、显式版本查询/更新、系统工具菜单、CLI help 和 binary
备份；不改变节点配置、UUID、Reality 密钥、SNI、端口、SS 密码或 sing-box 节点。

兼容性：默认通道仍为 stable；prerelease 仅在用户明确选择时使用。已有健康 Xray
不会在普通节点安装中自动变更；systemd 与 Alpine/OpenRC 均经现有 service adapter。

验证方式：运行 `bash tests/test_xray_release.sh` 覆盖 tag/版本选择、API 完整性、架构
映射与更新决策；运行 `bash tests/test_xray_transaction.sh` 覆盖配置预检、运行/停止两种
初始状态、成功替换、启动健康检查失败后的自动恢复、停服后 TERM 回滚，以及持久
journal 的下一次写操作恢复；并覆盖 commit 信号窗口、状态目录父级同步、旧 binary
竞态、不可信 journal 权限、unsafe/replaced TMPDIR、inactive-to-active 服务竞态、
fresh/update 的 no-clobber cutover、损坏恢复源 fallback、算术型 retention 输入、
锁内意图重验、独立 backup、late stage、live finalizer、dangling journal、commit sync
故障注入、pre-rename payload 重试、OpenRC 无 pidfile fallback、恢复源 mode fallback 与额外 Xray PID，
以及 active/terminal 恢复时遇到外部或非普通 target 的保留行为；随后运行
`bash scripts/build-bundle.sh`、`bash -n proxy-hub.sh`、全部模块与 bundle 语法检查、
仓库完整测试和 `git diff --check`。

## 2026-07-21 — 整合远端节点与安装可靠性改进

- 将远端 Hysteria2 功能适配到模块化架构，并改为复用现有 sing-box，而不是安装
  独立 hysteria 二进制或创建每节点 service。新增 `hysteria2`/`hy2` 协议选择、
  `hy2pt`/`hy2pwd` 参数、安全节点 schema、UDP 端口选择、sing-box inbound、
  IPv4/IPv6 信息、分享链接、二维码、列表、状态、健康检查和删除/卸载同步。
- 修复 `both` 节点仅显示 Vision 二维码：安装完成和 `qr` 命令共用安全二维码分派，
  分别输出 Vision 与 XHTTP，且不恢复旧分支直接 source 节点 env 的注入风险。
- 将 SS2022 安装后的 y/n 提示改为“安装时间同步、只检查准确度、跳过”菜单；
  无时钟权限的容器仅提供检查和跳过，并保留明确的权限说明。
- 安装完成语义收紧为服务健康门：Xray 或 sing-box 配置通过校验并成功启动后，才按
  协议 transport 放行本机端口并显示成功信息。Vision/XHTTP/AnyTLS 用 TCP，
  Hysteria2 用 UDP，Shadowsocks 用 TCP+UDP；服务失败会输出诊断、移除本次节点并
  重建原有配置，避免留下“已安装但不可用”的节点。

影响范围：协议选择、节点 env schema、Xray/sing-box 配置聚合、安装成功/回滚语义、
本机防火墙、二维码与 SS2022 安装后交互。既有 VLESS、Shadowsocks、AnyTLS 节点文件
保持兼容；Hysteria2 新增 `HY2_PASSWORD` 键。

兼容性：`get_share_link` 继续返回单链接，`both` 的双输出只发生在二维码入口；
Hysteria2 使用自签名证书，客户端需接受 `insecure=1`。本机放行不能替代云厂商
安全组，Hysteria2 必须额外开放 UDP 而非同号 TCP。

验证方式：协议/节点 schema 单元测试，sing-box 混合 AnyTLS+Hysteria2 配置测试，
二维码协议矩阵，SS2022 主机/容器菜单矩阵，TCP/UDP 防火墙分派与 Xray/sing-box
启动失败回滚测试；随后重建 manifest/dist，运行仓库完整测试、`bash -n` 和
`git diff --check`。

## 2026-07-20 — 拆分单文件入口

- 将约 7,000 行的单文件实现按安全状态、运行平台、安装器、网络配置、节点命令
  和系统工具等变化维度拆分到有序 `lib/` 模块。
- 保留 `proxy-hub.sh` 作为稳定入口：完整仓库加载本地模块，远程进程替换加载
  经过 manifest、trailer 和 SHA-256 校验的 dist bundle。
- 保留原一行远程命令、CLI 命令、环境变量、节点 env schema 与交互方式。
- 加固临时文件和锁清理：清理范围限定为当前进程拥有且目录 identity 未变化的
  资源；新版入口共享私有 `mkdir` 锁路径，并增加 owner token、目录 identity 与
  锁发布阶段延迟信号；终止时按 PID/start time 冻结、强杀、reap 后台进程树，
  并完成 SSH 安全回滚后才解锁。新旧版本切换要求 quiescent window，禁止在线混跑。
- 为后台任务增加受约束的 PGID + leader start time 边界，持续捕获 TERM handler
  fork 后立即退出留下的 reparent child；成员 scan 后与 signal 前再次复核 leader，
  无法证明归属或 PGID 复用时零误杀并保留锁。
- 将 SSH rollback 迁入私有随机状态目录，恢复、validation、restart、结果持久化
  全成功且同步落盘后才删除 backup；确认/回滚使用原子 phase claim，迟到确认等待
  已开始的回滚而不杀 timer。直接回滚删除 state 后同步清空内存态，避免 cleanup
  误留写锁；退出 cleanup 先等待已 claim 的回滚完成，不把 timer 交给通用进程树
  termination；已进入 critical transaction 的 worker 抵抗整个 PGID 的 TERM/HUP，只有本次
  phase claim 成功者执行恢复。失败状态可幂等重试且阻止提前解锁。
- manifest 与 bundle 改为目标文件系统内双产物可回滚事务；任一步替换失败或 cutover
  收到 HUP/INT/TERM 时恢复两件旧 artifact，避免发布混合 build。
- 增加跨进程 release lock，从源快照到事务清理串行化并发 builder；不可证明的
  rollback/disposal 保留 `uncertain` lock 和 backup，后续构建失败关闭。
- loader/builder 的未发布私有目录加入 identity-bound child EXIT cleanup，验证失败
  不残留本进程创建的目录，路径被替换时也不误删替代物。
- loader 对本地组装、远程语法重建的所有写入显式检查，用 bytes/SHA 拒绝部分
  写入和静默整模块遗漏；最终从只读 FD 执行前再验该 FD 的精确字节。
- 在解析本地 manifest 前校验原始 NUL 与末尾 LF，并把 HUP 纳入 bootstrap 临时目录
  发布窗口的延迟、恢复和重新投递，避免 Bash 解析吞字节或信号打断造成临时目录泄漏。
- 增加本地/远程等价性、bundle 完整性、loader 故障注入、锁并发与 SSH rollback
  事务回归测试，并加入真实 PTY、PGID 复用、整 PGID active rollback TERM/HUP、
  runtime 写失败/静默遗漏、双 generation 并发与双产物发布故障注入。

影响范围：启动与代码装载路径；代理功能和持久化格式不变。

兼容性：只下载根 loader 后运行需要 GitHub 网络；离线运行需要完整 clone，不能
只复制部分模块。

验证方式：仓库测试套件、`bash -n`、bundle 可复现构建、`git diff --check`，以及
固定 commit SHA 与移动 `main` 两阶段远程 smoke test。
