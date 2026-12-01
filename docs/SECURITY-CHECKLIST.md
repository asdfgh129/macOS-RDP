# NFR-07 安全自查清单（渗透自查）

适用范围：VeilRD 主机（Tahoe 26.5.2）× 客户端（Sequoia 15.5）WAN 直连形态。
本表既是设计对照，也是渗透/自查的执行清单：每项给出机制、代码位置、验证方式与当前状态。

状态口径：✅ 已实现且有单测/真机证据；🟡 已实现、待真机逐项验收；❌ 已知缺口（M3 收口项）；◻️ M4 设计已定、待实现（非当前缺口，见 D-26..D-30）。

## A. 身份与传输

| # | 检查项 | 机制 | 位置 | 验证 | 状态 |
|---|---|---|---|---|---|
| A1 | 传输加密 | QUIC(TLS 1.3) datagram，ALPN `rdp1` | `M1QuicTransport.m` | 真机 WAN 会话 `transportIsQUIC=1` | ✅ |
| A2 | 服务端身份钉死 | 客户端按 SHA-256 指纹校验 Host 叶子证书（`verifyPeer` + `expectedPeerFingerprint`） | `M1QuicTransport.m:456` | 指纹不符时握手失败（真机 + 单测 `ctl-hello-fingerprint-mismatch`） | ✅ |
| A3 | 客户端身份钉死 | Host `--allow-fingerprint HEX` 校验 hello `certFingerprint`；客户端以 `.state/rdp-identity.p12` 持久身份接入 | `Apps/HostAgent/Sources/main.m`（`--allow-fingerprint`）、`M1ControlSession.m:262` | 单测 `ctl-host-pins-client-fingerprint` + **真机 PASS（RESULTS §5.50 A）**：正向接入成功；无身份客户端被拒（`hello 未上报指纹`）；错身份在 TLS 层被钉死拦下 | ✅ |
| A4 | 未配置钉死时的行为 | Host 启动横幅告警「任何客户端都可接入」；不静默放行 | `main.m` banner | 启动日志 | ✅ |
| A5 | 私钥/证书不入库 | `.gitignore` 忽略 `M1-Skeleton/.state/`、`.state/` | `.gitignore` | `git status` 无 p12/key | ✅ |

## B. 配对认证

| # | 检查项 | 机制 | 位置 | 验证 | 状态 |
|---|---|---|---|---|---|
| B1 | 首次配对码 | 6 位码，Host 静态比对，Client 发 `pair-request`/Host 回 `pair-confirm` | `M1ControlSession.m` | 单测 `ctl-pair-code-*` | ✅ |
| B2 | 配对码时效与试错锁定 | TTL 5min、连续 5 次失败锁定 10min（默认值） | `M1Pairing.h:75-78` | 单测（配对状态机用例） | ✅ |
| B3 | TOFU 指纹变更检测 | 已配对后指纹不一致 → `M1PairingErrorFingerprintChanged` | `M1Pairing.m` | 单测 `fp-change-rejected` | ✅ |
| B4 | 持久化 | Keychain `M1KeychainPairingStore`（service `com.veilrd.pairing`，account 区分 client/host）；首次 `--fingerprint`/`--allow-fingerprint`，STREAMING 后写入，之后启动自动复用；`--forget-pairing` 清除；管理 UI 归 M5（D-30） | `M1Pairing.h:100`、`M1Pairing.m` | 单测 `keychain_store_test`（保存/跨实例读取/upsert/非法拒绝/清除幂等） | ✅（CLI 层；UI 待 M5） |

## C. 输入注入边界（最高风险面）

| # | 检查项 | 机制 | 位置 | 验证 | 状态 |
|---|---|---|---|---|---|
| C1 | 仅已配对会话可注入 | 注入回调只在控制会话进入 STREAMING（即已完成配对/认证）后触发 | `M1ControlSession.h` 注释、`P1SessionState.m:65` | 单测 `in-host-received` 前置 `both-streaming` | ✅ |
| C2 | 非 STREAMING 拒绝 | 状态机对 `input` 事件返回 `InputNotAllowed`；节点层静默丢弃并计数 | `P1SessionState.m:65-68`、`M1StreamSession` | 单测 | ✅ |
| C3 | 事件校验 | kind/坐标 [0,1]/键码/flags 白名单，畸形拒绝并计数 | `M1ControlSession.m`（P1InputCodec） | 单测 `in-reject-bad-coord` 等 | ✅ |
| C4 | 速率限制 | ≤1000 event/s，超限丢 move/scroll | `M1ControlSession.m:77` | 单测 | ✅ |
| C5 | 记录模式默认 | `--inject` 默认 `record`，不真注入 | `main.m` | 启动日志 | ✅ |
| C6 | 注入落在当前 GUI 会话 | `CGEventPost(kCGHIDEventTap)` 只作用于本机 Aqua 会话（agent 必须以登录用户身份运行） | `M1InputInjector.m:21` | 真机 | ✅ |

## D. 资源滥用与 DoS 面（单对端范围内）

| # | 检查项 | 机制 | 位置 | 验证 | 状态 |
|---|---|---|---|---|---|
| D1 | 关键帧请求限流 | 300ms/屏 | `M1ControlSession.m:552` | 单测 RATE_LIMITED | ✅ |
| D2 | 补片请求限流 | 5ms/屏（定向/整帧独立桶），indices ≤64 且 < fragCount | `M1ControlSession.m:616,654` | 单测 | ✅ |
| D3 | 控制面重传上限 | 250ms × 20 次后判死，本地转 Closed，不无限重传 | `M1ControlLink` + `abortWithReason:` | FR-08 断网实测 | ✅ |
| D4 | 控制面静默熔断 | 8s 无心跳判死（看门狗） | `M1StreamSession.m` watchdog | FR-07 实测 | ✅ |
| D5 | 显示 SPI 挂起熔断 | 8s 软死线 → 12s 状态收敛观察期，仍未收敛则置 `WindowServerHung`，此后拒绝一切显示事务；收敛判据本身改为「WS 探活 + verify 同一个 1s 有界窗口」，真挂起时不会卡死反而漏熔断 | `P0VDisplayIsolation/src/P0VDisplayControl.m`、`M1RDPDriver.m` | 单测（事务超时用例）+ **真机故障注入 PASS（`Scripts/tests/tx-breaker/`）**：`wsfreeze` 8.3–9.3s 熔断、`hang` 20.2s 熔断、熔断后新事务 code 10 即时拒绝（<200ms），Tahoe 26 / Sonoma 14 / Ventura 13 三机一致（RESULTS §5.49 A） | ✅ |
| D6 | 半开连接 | QUIC idle 30s、单次接入失败不掀常驻进程（连续 5 次放弃） | `M1QuicTransport.m:434`、`main.m` | 真机 | ✅ |

## E. 凭据与日志

| # | 检查项 | 机制 | 位置 | 验证 | 状态 |
|---|---|---|---|---|---|
| E1 | 日志不含凭据 | 控制面诊断仅计数/时序；口令、配对码、解锁凭据都不进日志 | 全仓 `printf`/`NSLog`/`fprintf` 审计（2026-11-27） | 命中项只有两处**非日志**输出：`veild-host-agent pairing` 自检子命令打印自签发的配对码（该码本来就要交给用户，且不在 serve 路径）、客户端 `demoPairing()` 演示函数 | ✅ |
| E2 | p12 口令来源 | `M1ResolveIdentityPassphrase`：显式 `--pass` > 环境变量 `VEILRD_IDENTITY_PASS` > 钥匙串（`veild-identity` / `$USER`）> 开发默认 `rdpdev`（走最后一档会打印告警） | `M1QuicTransport.m`、`Apps/HostAgent/Sources/main.m`、`Apps/Client/Sources/main.swift`、`M1StreamSession.m` | 生产部署用 env 或钥匙串，`ps -ef` 里看不到口令；命令行 `--pass` 保留给联调 | ✅ |
| E3 | 身份文件权限 | `.state/` 0700、p12 0600 | `gen_quic_identity.sh` | `ls -l` | ✅ |
| E4 | 诊断包不含凭据 | `--out` JSON 仅统计指标 | `main.m` 汇总段 | 抽查 JSON | ✅ |

## F. 主机侧物理安全

| # | 检查项 | 机制 | 位置 | 验证 | 状态 |
|---|---|---|---|---|---|
| F1 | 禁屏前必须有兜底 | 无快照/无守护进程时拒绝禁屏 | `M1RDPDriver.m:366` | 单测 `无兜底时拒绝启动守护` | ✅ |
| F2 | 有序收尾 | SIGTERM/SIGINT → 停管线 → 还物理屏 → 销毁 VD → 摘 guardian | `Apps/HostAgent/Sources/main.m`（`handleTermination`） | **真机 PASS（§5.50 B）**：推流中 SIGTERM → 收尾取证完整、物理屏 ~1s 恢复、虚拟屏销毁、退出码 0；首测暴露「信号默认处置与 dispatch 事件竞争」缺陷，已用 SIG_IGN 修（`main.m`） | ✅ |
| F3 | 崩溃兜底 | guardian 外部进程按快照恢复（Tahoe 上存在恢复失败边界，见 RESULTS-BY-OS §5.44） | `P0VStartGuardian` | **真机 PASS（§5.53）**：26 keep-main，推流中 SIGKILL 与收尾窗口崩溃两轮均 `ok=true`、~14s 内物理屏恢复、孤儿虚拟屏清理、进程无残留；独占档与 WindowServer 真挂起未覆盖 | ✅ |
| F4 | 无人值守加固 | 自动登录 + LaunchAgent + 禁止闲置锁屏 + 输入钉死 | `Scripts/host-deploy/` | **真机 PASS（§5.50 C）**：安装脚本改写 plist 路径、`repo=` 自报正确、`.state/allow-fingerprint` 钉死生效、重启后 32s agent 自动就绪并可接入 | ✅ |

## G. M4 子通道（光标/音频/剪贴板，◻️ 设计已定、待实现）

| # | 检查项 | 机制 | 位置 | 验证 | 状态 |
|---|---|---|---|---|---|
| G1 | 子通道门控 | 音频/剪贴板/光标数据只在已钉死指纹 + STREAMING + `features` 协商成功时收发；失败只发 `feature-status` 降级。**协商与 feature-status 已落地（M4.0，单测 25 项）；光标位置数据面已落地（M4.1）；音频数据面已落地（M4.2，未协商时 HostAgent 拒绝 C1 子连接并 `cancel`）；剪贴板数据面已落地（M4.3，未协商时同样拒绝 C2 子连接）** | PROTOCOL §3.3、§6（D-26）；`M1ControlSession.m`、`Apps/HostAgent/Sources/main.m`（`onAuxConnection` 门控） | 单测：未协商不收发；越权/畸形状态被拒（`feat-*`）；回环：协商关闭时 C1 不建立音频通道 | 🟡（协商+光标+音频+剪贴板均已落地；音频/剪贴板真机门控待 WAN 验收） |
| G2 | 光标位置包校验 | `P` 包 24B、坐标钳 [0,1]、未协商不上报；`seq` 未前进的乱序/重复包丢弃计数；主机 100Hz 上限 | PROTOCOL §4.1（D-27） | 单测：畸形/越界（`cur-*` 12 项）；回环：sent/received 一致、`cursorRejected=0` | ✅（M4.1；未知 `displayID` 由客户端路由丢弃，未单独计数） |
| G3 | 光标形状防 DoS | `cursor-shape` PNG ≤128×128、≤64 KB、热点界内；解码失败即丢弃；客户端缓存 ≤32 项 | PROTOCOL §3/§6（D-27） | 单测：超限/畸形 PNG/热点越界 | ✅（M4.1b：`P1CursorShapeValidate` 只查签名+IHDR、热点界内；畸形丢弃计数不掀会话；缓存 32 项 FIFO，单测 19 项） |
| G4 | 音频包上限 | 单包 ≤1180 B、`codec` 白名单、抖动缓冲硬上限 120 ms、seq 缺口只计数 | PROTOCOL §4.2（D-28）；`M1AudioJitterBuffer.m`、`M1AudioChannel.m` | 单测：超长包/未知 codec/缓冲上限（`audio jitter` 23 项 + `audio_codec_selftest` 15 项，实际包长 63–120 B）；回环：decode 10/10、packetsLost=0 | ✅（M4.2 编解码/缓冲边界；未知 codec/超长/截断由 `P1PackAudioPacket`/`P1UnpackAudioPacket` 拒绝） |
| G5 | 剪贴板内容边界 | concealed/transient/auto-generated 与文件类型不同步；≤8 MiB、≤4 条/s、≤8 MiB/s；`K` 分片 ≤1180 B/8192 片；哈希防环；不落盘 | PROTOCOL §4.3（D-29/D-31）；`M1ClipboardMonitor.m`、`M1ClipTransfer.m` | 单测：敏感/文件类型过滤（`clipboard_selftest` 7 项）、8 MiB/分片/ACK 边界、丢包重传与 latest-wins；真机：密码管理器复制不外流、防环（A-11 待验） | 🟡（过滤/限速/防环单测已过；13/14 冻结至 12-02 20:48，真机复测待排） |
| G6 | 子通道资源上限 | 每会话 C1/C2 各一条；重试 1s/2s/4s 三次后停；断线即释放 | `docs/M4-DESIGN.md` §3（D-26）；`M1ClipboardChannel.m` | 真机：拔网/重建无句柄累积 | 🟡（C2 重拨/释放已落地，未实机拔网） |

## 渗透自查执行步骤（每次发布前）

1. **未配对接入**：不核对指纹直接用 VeilRD 连接主机 → 必须被 hello 指纹校验拒绝（A3 开启时）。
2. **配对码暴破**：连续 6 次错误码 → 第 6 次报锁定，10min 内正确码也应被拒（B2）。
3. **伪造输入**：非 STREAMING 阶段构造 input 包 → 主机不得注入（C1/C2）。
4. **坐标越界/畸形事件**：`x=2.0`、缺 kind、fragCount 越界 → 拒绝且会话不断（C3）。
5. **洪泛**：1001 event/s、连环 keyframe-request → 限流生效、会话不断（C4/D1）。
6. **断网重连**：pf 双向阻断 12s → 会话对端判死并重连，不留僵尸会话（D3/D4）。
7. **日志抽查**：`grep -rEi "password|passphrase|pass=|pair-?code|credential" /tmp/veild-*.log /tmp/veilrd-soak/*.log .state/*.log` → 除自检子命令外零命中（E1）。
8. **主机收尾**：`kill -TERM $(pgrep veild-host-agent)` → 物理屏 5s 内恢复、无 WindowServer 脏态（F2）。
9. **口令来源**：`ps -ef | grep -i veild` → 命令行里不应出现 `--pass`（E2）。生产部署用：
   `security add-generic-password -U -s veild-identity -a "$USER" -w '<口令>'`，或导出 `VEILRD_IDENTITY_PASS`。
