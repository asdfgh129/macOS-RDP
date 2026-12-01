# M4 设计草案：光标独立通道 / 音频 / 剪贴板 / 配对管理

| 项 | 值 |
|---|---|
| 状态 | **已冻结（2026-11-30）**：Q-05..Q-09 按推荐项采纳，落 D-26..D-30；协议 v2 增量已并入 `docs/PROTOCOL.md`（v2-draft）。本文为实现与验收基线 |
| 上位文档 | `docs/DESIGN.md` §2（FR/NFR）、`docs/PROTOCOL.md` v1（已冻结）、`docs/DECISIONS.md` D-13/D-14/D-24/D-25 |
| 协议目标 | protocol v2-draft（增量，JSON `v` 仍为 1，帧头仍 v3；新 ALPN 只在协商后开启）——已并入 `docs/PROTOCOL.md` §1/§3.3/§4.1–4.3 |
| 实现锚点 | `M1CapturePipeline.h:29-30`（`showsCursor`/`capturesAudio` 钩子）、`M1StreamSession.m:24-25`（datagram 首字节分流）、`M1ControlSession.m:220-239`（控制消息分发）、`M1ControlSession.m:321-333`（capabilities 载荷）、`PROTOCOL.md:167`（`type:"cursor"` 预留） |

---

## 1. 范围

| 项 | 内容 | 本草案结论 |
|---|---|---|
| FR-10 光标 | 位置通道 + 客户端叠加渲染；形状通道分两步 | 位置必做；形状先内置表、私有 SPI 试验（Q-05） |
| FR-11 音频 | 系统播放音频下行（不做麦克风上行） | AAC-ELD + 独立 QUIC 连接（Q-07） |
| FR-11 剪贴板 | 文本双向同步，排除密码管理器 | 默认双向、仅 `text/plain`（Q-08） |
| B4b | 配对管理 UI | **建议移出 M4**，归 M5 产品化（Q-06） |

**不做**：文件传输、麦克风/语音、光标形状动画（I-beam 闪烁等）、剪贴板富文本/图片（M5 候选）、音频 FEC（先 PLC 兜底）、多会话并发音频。

---

## 2. 现状与约束

### 2.1 已存在的钩子（不需要重构）

- `M1CapturePipelineConfig.showsCursor` 默认 NO，注释即写明「光标走独立通道（FR-10）」，已灌入 `SCStreamConfiguration`（`M1CapturePipeline.m:675-676`，CGDisplayStream 旧路径 `:767`）。
- `capturesAudio` 默认 NO，注释「音频为 M4」，同样已进 SCK 配置。**M4 音频 = 打开开关 + 新增 audio output 处理**，采集层不重写。
- 帧/控制共用一条 QUIC 连接，datagram 首字节分流：`0x43 'C'` 控制、`0x4D 'M'` 帧（`M1StreamSession.m:24-25`）。新增一个首字节即可挂光标位置包，不需新握手。
- 控制消息分发对未知 type **静默忽略**（`M1ControlSession.m:239`），新消息天然向后兼容。
- `capabilities` 载荷目前固定（`M1ControlSession.m:321-333`），M4 追加字段即可。
- `time-sync`/`clockOffsetUs` 已可用，音频 A/V 同步直接复用。

### 2.2 文档与实现的偏差（v2 一并修正）

`PROTOCOL.md` §1 写「控制通道 TLS 1.3 over TCP 47990」，实际实现自 D-14 起是**控制消息走 QUIC datagram 自建可靠性，与帧共用一条连接**。v2 修正 §1 表格，并把 ALPN 注册表写全（`rdp1` / `rdp1-audio` / `rdp1-clip`）。

### 2.3 并发与线程

- 三条连接（控制+视频 / 音频 / 剪贴板）可能同时活跃，HostAgent 的 listener 必须能同时接受多条 QUIC 连接并按 ALPN 归类到同一会话。现有 listener 的 accept 重臂在 soak 修过（`befed0b`），但**多连接同时保持**是 M4 新增压力，列为风险 A-14 的姊妹项（R-2）。
- 客户端主动拨三条连接，Host 不反拨 → NAT 只需一条端口映射（D-25），这是选「客户端拨、同端口」的直接原因。

---

## 3. 总体架构

### 3.1 连接表

| 用途 | 连接 | ALPN | 形态 | 建立时机 |
|---|---|---|---|---|
| 控制 + 视频 + 光标位置 | C0（现有） | `rdp1` | QUIC datagram，首字节 `C`/`M`/**`P`** | 握手时 |
| 音频 | C1 | `rdp1-audio` | QUIC datagram，首字节 `A` | session-ready 且协商出 `audio` 后 |
| 剪贴板 | C2 | `rdp1-clip` | QUIC **可靠流**（stream） | 首次剪贴板事件或协商出即建 |

端口：全部复用 Host 现有 UDP 端口（测试 46600 / 正式 47991），listener 按 ALPN 分流；NAT 仍只一条映射。

**为什么这样拆（而不是全塞 C0）**：

- 音频是恒定 100 pkt/s 的丢容忍流。塞进 C0 会与视频共享 QUIC 拥塞控制，WAN 抖动下音频突发会推高视频丢包、反之亦然。独立连接让两条 CC 互不记账。
- 剪贴板是低频率、大块、**必须可靠有序**的数据。C0 的 datagram 只有自建重传，不适合 MB 级数据；QUIC stream 自带流控/重传，是标准答案。
- 光标位置是 100–120 Hz、20 余字节的小包，丢一包下一包即真值，量级只有 ~20 kbps。塞进 C0 省一次握手，收益大于风险；若 WAN 实测发现它与视频互相踩，再拆独立连接（保留拆出的后路，见 A-14）。

### 3.2 特性协商

`capabilities`（H→C）追加：

```json
"features": ["cursor", "audio", "clipboard"],
"cursor":    {"maxRateHz": 120, "shape": "png|builtin"},
"audio":     {"codecs": ["aac-eld"], "sampleRate": 48000, "channels": 2, "bitrateKbps": 128},
"clipboard": {"maxBytes": 8388608, "formats": ["text/plain"]}
```

`session-start`（C→H）追加 `"features": ["cursor","audio","clipboard"]`（客户端按 capability 交集选择）；`session-ready`（H→C）回 `"features": [...]` 实际启用项。运行时状态用新消息：

```json
{"v":1,"type":"feature-status","feature":"audio","state":"opening|active|failed|disabled","detail":"..."}
```

兼容规则：任一端缺 `features` 字段 → 全关，行为等同 v1；新消息未知类型被老端忽略（已有语义）。**子通道失败不掀会话**：`audio` 失败只上报 `feature-status{failed}` 并按 3 次指数退避（1s/2s/4s）重试，视频与输入不受影响；`clipboard` 同理。这与 FR-07 的「失败不中断」口径一致。

---

## 4. FR-10 光标独立通道

### 4.1 位置通道（必做）

Host 保持 `showsCursor = NO`（帧里不含光标），另起 100 Hz 定时器读指针位置：

- 取 `CGEventGetLocation(CGEventCreate(NULL))`（全局坐标）→ 按虚拟屏 bounds 换算到 `displayID` + 归一化坐标；落在任何虚拟屏外则 `visible=false`。
- 变化阈值 0.5 pt 或可见性翻转才发包，其余时刻只更新待发值（最新值即真值）。
- 包格式（24 B，QUIC datagram，首字节 `P`）：

| 偏移 | 字段 | 宽度 | 说明 |
|---|---|---|---|
| 0 | magic `'P'` | 1 | 0x50 |
| 1 | version | 1 | 1 |
| 2 | flags | 1 | bit0=visible，bit1=buttonDown |
| 3 | reserved | 1 | 0 |
| 4 | displayID | 4 | 与视频帧头同语义 |
| 8 | x | 2 | 归一化 ×65535 |
| 10 | y | 2 | 归一化 ×65535 |
| 12 | seq | 4 | 单调递增（仅用于诊断与去旧） |
| 16 | capturedAtUs | 8 | host epoch 微秒（复用 time-sync 换算） |

- 速率上限 120 Hz、按屏独立记账不影响视频限流。
- 与输入的关系：客户端仍按自己的指针位置发 `input`；Host 回报的 `P` 是**远程端真实指针**（App 可 warp、可被脚本移动）。两者在客户端窗口内不一致时，显示以 `P` 为准，输入仍以客户端指针为准（不闭环校正，避免漂移）。

### 4.2 形状通道（分两步）

macOS 没有公开 API 从系统层取「当前全局光标图像」（`NSCursor.current` 只反映本进程）。两条路：

1. **内置形状表（先做）**：M4.1b 实测 Host 可用公开 `NSCursor.currentSystemCursor` 分类标准光标（需 `NSApplicationLoad()`），因此形状由 Host 采样后经 `cursor-shape` 下发，客户端不再靠 `input` 上下文猜；默认箭头、未知回退箭头。这已经解决 FR-10 的核心动机（光标被烧进视频帧导致运动模糊/延迟一个帧周期）。
2. **私有 SPI 试验（Q-05）**：Host 用 `CGSGetCursorData`/cursor seed 取 1x 光栅 + 热点，变化时发 `cursor-shape`（控制通道，低频、需可靠，PNG base64 ≤64 KB，服务端/客户端都校验尺寸 ≤128×128 与热点边界）。Tahoe 26 是否保留该 SPI 待实测；不可用则留在内置表，不阻塞 M4。

```json
{"v":1,"type":"cursor-shape","shapeID":"c7a1...","hotspotX":3,"hotspotY":2,
 "png":"<base64>","builtin":"arrow|ibeam|hand|resize-h|resize-v"}
```

`shapeID` = PNG 内容哈希，客户端缓存 ≤32 项；同 ID 不再重发。形状全局（不分屏），只有位置按屏。

**实现（M4.1b，2026-11-30）**：两条路都留了口子，Host 当前只发内置表：

- Host 主队列 4Hz 采样 `NSCursor.currentSystemCursor`，按 TIFF 与标准光标对象比对分类 arrow/ibeam/hand/resize-h/resize-v，变化才发一条 `cursor-shape`；热点按形状固定在两端同表（arrow 1,1 / ibeam 6,11 / hand 10,2 / resize-h 12,6 / resize-v 6,12）。自定义光标回退箭头（比画错安全）。
- **A-10 结论**：本机（Sequoia 15.5 Intel）进程内 `dlsym` 查 `CGSGetCursorData`/`CGSCurrentCursorSeed` 均不可见（未链接 SkyLight），SPI 试验按计划停在「符号探针」一步，不加载私有框架；`cursorSPI` 写进诊断，Tahoe 复测时再看。
- 采样前需 `NSApplicationLoad()`：非 NSApplication 进程里 `+[NSCursor arrowCursor]` 等标准光标在加载 AppKit 前返回 nil（实测会让字典字面量崩溃），加载后正常。
- 协议侧 `P1CursorShapeValidate` 校验 shapeID（1–64）、热点 0–127、builtin 与 PNG 二选一、PNG 签名/IHDR ≤128×128、解码后 ≤64 KiB、热点在图内；畸形消息丢弃计数（G3），不掀会话。Client `P1CursorShapeCache` 以 shapeID 去重、32 项 FIFO。
- PNG 路径已贯通（`M1FrameView.updateCursorShapeWithPNGData:hotspot:`），Host 暂不产生 PNG；后续若 SPI 可用只需替换 Host 侧取值，协议与客户端无需改动。

### 4.3 客户端渲染

- 在 `M1FrameView`（`Packages/RDPKit/Sources/Display/M1FrameView.h`）之上加独立 `CALayer` 光标层，**不经过 VT 解码/帧队列**，因此不受视频帧率（15–30 fps）限制。
- 指针在窗口内且 250 ms 内收到过 `P` → 隐藏系统指针（`NSCursor.hide`），按最新 `P` 画远程光标；窗口失焦 / 指针离开 / 超时 → 恢复系统指针并隐藏远程层。
- 屏幕坐标→窗口坐标用现有 renderer 的变换（输入路径已在用，见 PROTOCOL §3.1）。
- 诊断：`cursor-gap` 直方图（Host 采集→客户端绘制），进现有 stats 输出，不进验收门禁以外的地方。

### 4.4 验收

- 光标端到端 p95 ≤ 1 个视频帧（20 fps ⇒ 50 ms；含 WAN），快速甩动无拖影（对照录屏）。
- 多屏（2–3 屏）各自位置正确；光标跨屏移动时 `displayID` 切换不错帧。
- 关闭特性（老客户端）时视频行为与 M3 完全一致。

---

## 5. FR-11 音频

### 5.1 采集

- Host 打开 `M1CapturePipelineConfig.capturesAudio = YES`，新增 `SCStreamOutput(type: .audio)` 处理；SCK 输出 48 kHz 立体声 LPCM 的 `CMSampleBuffer`。
- 权限：SCK 音频归属「屏幕录制」TCC（与现有视频同权），不需要额外授权；仍受「必须 GUI 会话」约束（M3 已有记录）。Headless/锁屏场景失败 → `feature-status{failed}`。
- 音频全局单路，不按屏、不按窗口。

### 5.2 编码（Q-07）

- 推荐 **AAC-ELD**（`kAudioFormatMPEG4AAC_ELD`，AudioToolbox `AudioConverter`）：帧长 480 样本（10 ms），48 kHz 立体声 128 kbps，单帧约 160 B。
- 候选对比见 Q-07；Opus 需第三方库，与「系统框架优先」不符；AAC-LC 帧长 1024（21.3 ms）+ 编码延迟，不如 ELD。
- 编码失败/不支持 → 降 AAC-LC，再降「仅本地告警、不开音频」，逐级上报 `feature-status`。

### 5.3 传输

- C1（ALPN `rdp1-audio`），QUIC datagram，一包一帧，首字节 `A`：

| 偏移 | 字段 | 宽度 | 说明 |
|---|---|---|---|
| 0 | magic `'A'` | 1 | 0x41 |
| 1 | version | 1 | 1 |
| 2 | codec | 1 | 1=aac-eld，2=aac-lc |
| 3 | flags | 1 | bit0=discontinuity（编码器重建后首包） |
| 4 | seq | 4 | 诊断/丢包统计 |
| 8 | tsUs | 8 | 采集时刻（host epoch 微秒，同 `capturedAtUs` 语义） |

包长 ≤1180 B，100 pkt/s，线速率约 140 kbps。**不做 FEC（本期）**：丢一帧用 PLC（静音 20 ms 或重复上一帧衰减）遮，>5% 持续丢包只记诊断。

### 5.4 抖动缓冲与 A/V 同步

- 客户端 `AudioUnit` 输出；抖动缓冲目标 20 ms（2 帧）起，按到达抖动自适应 20–80 ms，上限 120 ms；超限丢最旧帧并计数。
- 排期：`本机播放时刻 = tsUs − clockOffsetUs + JitterTarget`（`clockOffsetUs` 来自现有 time-sync，只取最小 RTT 样本）。
- A/V 同步：视频贴层已用 `capturedAtUs` 换算到本机钟（A-02 管线），音频按同一时基排期即可；另给可调偏移 `audioDelayMs`（默认 0，±200 ms），诊断输出最近 1 s 内音视频呈现时刻差的 p50/p95。
- 目标：玻璃到耳 ≤150 ms（LAN 达标线），失败线 >250 ms 或 A/V p95 >±60 ms；与 NFR-02 同口径「只判低延迟链路，跨 WAN 记数量级」。

### 5.5 失败与降级

- C1 建连失败 → 视频照常，3 次退避重试；音频中途断 → 本地停止播放、清缓冲、重连后按 `discontinuity` 重建。
- 音频开启不影响视频帧率/延迟（C1 独立连接，见 3.1）。

---

## 6. FR-11 剪贴板

### 6.1 监视与过滤

- 两端各起 200 ms 轮询 `NSPasteboard.changeCount`（无公开变更通知）。
- 只同步 `NSPasteboardTypeString`（v2 服务端/客户端都声明 `formats:["text/plain"]`）。
- **排除**：命中 `org.nspasteboard.ConcealedType`、`org.nspasteboard.TransientType`、`org.nspasteboard.AutoGeneratedType` 或 `com.agilebits.onepassword` 等密码管理器标记 → 不同步（只记诊断计数）。
- 空串不同步；> `maxBytes`（8 MiB）不同步并 `feature-status` 提示。

### 6.2 传输

- C2（ALPN `rdp1-clip`），**datagram + 应用层可靠分片**（D-31，2026-12-01 修正）：QUIC 流方案在当前 Network.framework 不可行（单连接只有一条流、多 ALPN 共享 listener 参数、混合模式实测 EOPNOTSUPP）。
- `'K'` 分片：magic/ver/type(DATA|ACK)/flags + transferID(u16) + fragIndex/fragCount(u16)，载荷 ≤1024B；ACK 为 64-bit SACK 位图（≤128 字）。
- 发送窗口 128 片、RTO 200ms 起翻倍至 1.6s、latest-wins；接收端拼 CB 帧后交付，≥5ms 回 ACK、收齐即回全量。
- 消息帧：`'CB'`(2) + version(1) + flags(1) + len(4) + UTF-8 载荷；单条 ≤8 MiB，连续多条按顺序处理。
- 限速 ≤4 条/s、≤8 MiB/s；超限丢弃并计数。

### 6.3 防环与冲突

- 本地记录最近 8 条 `(sha256, 来源)`；写入远端内容到本地板后，自身轮询看到同 hash 跳过——防「A 写→B 写回→A 再发」。
- 双向同时修改：last-writer-wins（按到达时刻），不做合并；冲突计数上报。

### 6.4 安全（Q-08）

- 默认双向开启，可被设置关闭（CLI `--no-clipboard`，M5 UI 承接）。
- 仅在 STREAMING + 特性启用时工作；断线即停。
- 不传文件、不传富文本/HTML（M4）；后续开放需在 SECURITY-CHECKLIST 增项。
- **Sequoia/Tahoe 剪贴板隐私**：macOS 15+ 对后台读剪贴板有系统提示/限制，需在 14/26 实测（A-11）。若 Host 侧读被限，则降级为「客户端→主机」单向（Host 只写不读），并记入 RESULTS-BY-OS。

---

## 7. B4b 配对管理（Q-06）

现状：Client 是可执行文件（非 `.app`），无 Info.plist/菜单栏。做「配对列表/遗忘按钮」需要 app bundle、签名、设置窗，是产品化工作，估 1.5–2 人日且会挤占 FR-10/11。

建议：**M4 不做 UI**；B4b 交付为 CLI 增量 `--pairing-status`（打印钥匙串指纹摘要与写入时间），UI 与打包归 M5。若坚持 M4 内做，需在冻结前确认并调整排期（Q-06）。

**已决（2026-11-30，D-30）**：采纳上述建议，B4b UI 移 M5。

---

## 8. 协议 v2 草案摘要

| 变更 | 位置 | 兼容性 |
|---|---|---|
| `capabilities` 增 `features`/`cursor`/`audio`/`clipboard` 字段 | §3 | 缺字段 = 全关 |
| `session-start` 增 `features`；`session-ready` 回 `features` | §3/§3.2 | 同上 |
| 新消息 `feature-status`（H→C） | §3 | 老端忽略 |
| 新消息 `cursor-shape`（H→C） | §3 | 老端忽略 |
| datagram 首字节 `P`（光标位置，24 B） | §4 | 老端走 `unroutedDatagrams` 静默丢弃（`M1StreamSession.m:506`） |
| ALPN 注册：`rdp1` / `rdp1-audio` / `rdp1-clip` | §1 | 新连接仅在协商后开 |
| datagram 首字节 `A`（音频，16 B） | §4 新增小节 | 同上 |
| 剪贴板流帧 `CB` | §4 新增小节 | 同上 |

帧头保持 v3 不变；JSON `v` 保持 1（全部为增量字段/新类型）。版本协商仍用 `protoMin/protoMax`，M4 双端同版本构建，不给旧版本做兼容分支（沿用 v1→v3 的处理口径）。

---

## 9. 安全清单增量（待并入 SECURITY-CHECKLIST）

| 项 | 要求 |
|---|---|
| `cursor-shape` PNG | 尺寸 ≤128×128、≤64 KB；热点在界内；解码失败即丢弃（防超大图/畸形 PNG DoS） |
| 光标位置 | 归一化坐标钳到 [0,1]；未知 displayID 丢弃并计数 |
| 音频 | 单包 ≤1180 B；抖动缓冲硬上限 120 ms；`codec` 白名单 |
| 剪贴板 | concealed/transient/autogenerated 一律不同步；单条 ≤8 MiB；限速；UTF-8 校验；不落盘 |
| 子通道 | 仅在 TLS 指纹钉死 + STREAMING 下接受；失败降级不掀会话 |

---

## 10. 性能与验收

### 10.1 新增/修订 NFR（评审时并入 DESIGN §2.3）

| 编号 | 指标 | 达标 | 失败线 |
|---|---|---|---|
| NFR-09 光标 | 采集→客户端绘制 p95 | ≤1 视频帧（50 ms@20fps）；LAN、WAN 同判 | >2 帧或可见拖影 |
| NFR-10 音频 | 玻璃到耳 p50（LAN） | ≤150 ms | >250 ms |
| NFR-10b A/V | 音视频呈现差 p95 | ≤±60 ms | >±120 ms |
| NFR-11 剪贴板 | 64 KB 文本端到端 | LAN ≤300 ms / WAN ≤600 ms | 2× |
| NFR-12 开销 | Host/Client CPU 增量 | ≤5% / ≤5%（Intel i5-9500 基线上） | >10% |
| NFR-13 长稳 | 全特性 12 h soak | RSS 斜率 <10 MB/h、无句柄/连接累积 | 任一项触发 |

### 10.2 测试矩阵

| 环境 | 内容 | 备注 |
|---|---|---|
| 本机 15 环回 | 光标延迟/拖影、A/V 同步、剪贴板双向/防环/concealed 过滤、特性开关组合 | 主机不能以后台任务跑（用户约束），按既有 GUI Terminal 方式 |
| 26 host × 15 client（WAN） | 三通道端到端、0.5–2% 丢包/jitter 下音频 PLC 与光标丢包、NAT 单映射多连接 | 26 可用性需先确认 |
| 13 × 14（LAN） | 低配 Intel 全特性 + 12 h soak | **12-02 20:48 soak 结束前不动 13/14** |
| 回归 | M1/M2/M3 单测与 e2e（含换屏、重连、看门狗）、12 h 全特性 soak | 不允许 M4 使既有验收回退 |

---

## 11. 里程碑与工作量（估 7 人日）

| 阶段 | 内容 | 产出 | 估时 |
|---|---|---|---|
| M4.0 | 本文评审冻结 + PROTOCOL v2 + D-26..D-30 + 能力协商骨架（features 贯通、`feature-status`） | 文档 + 协商单测 | 1 |
| M4.1 | 光标位置通道（`P`）+ 客户端叠加层 + 本地指针隐藏 + 诊断 | 可演示 | 1.5 |
| M4.1b | 形状：内置表；私有 SPI 试验（失败即停） | 可演示 | 0.5 |
| M4.2 | 音频：SCK audio 输出 + AAC-ELD + C1 连接 + 抖动缓冲 + A/V 同步 | 可听 | 2 |
| M4.3 | 剪贴板：C2 datagram 可靠分片（D-31）+ pasteboard 监视 + 过滤/防环 + TCC 实测 | 可用 | 1 |
| M4.4 | 集成回归 + 12 h soak + RESULTS 证据 | 报告 | 1 |

**M4.0 实现进度（2026-11-30）**：

- 已落地：`M1ControlSessionConfig.features`（Host=支持集 / Client=请求集）；`capabilities` / `session-start` / `session-ready` 的 `features` 贯通（空集不写字段，线上与 v1 一致）；`M1FeaturesIntersect` 统一交集口径；`feature-status` 收发与委托；CLI `--features`（两端，诊断用，未知名丢弃并告警）；单测 25 项（交集纯函数、协商、越权/畸形状态）。全部 368 项单测 PASS，host-agent/client 构建通过。
- 待做：C1/C2 多连接冒烟——已完成：监听侧「按 ALPN 归类的连接表」随 M4.2 落地，C1 音频、C2 剪贴板双连接均在回环自检中验证。

**M4.1 实现进度（2026-11-30，位置通道已完成）**：

- 编解码：`P1CursorPacket`（24B 大端，`P`/ver/flags/reserved/displayID/x/y/seq/capturedAtUs）与归一化换算（clamp [0,1]，NaN→0）落在 `ProtocolCodec`，单测 12 项（往返、字节序、越界钳制、长度/magic/版本拒绝）。
- Host 上报：`startCursorReportingForDisplayIDs:`（要求 STREAMING 且协商启用 cursor）独立 100Hz 串行定时器；`CGEventGetLocation` + `CGDisplayBounds` 归一化（与 `M1InputInjector` 同一坐标约定）；移动 ≥0.5pt / 可见性 / 按键翻转才发，静止 200ms 保活，首包无条件发送（含初始不可见）；`P` 包走优先队列，不与整帧分片排队（A-14）。会话关闭/换轮/关停自动停表。
- Client：`'P'` 首字节分流 → `onCursorDatagram:` 解码（seq 未前进的乱序/重复包计入 `cursorStale` 并丢弃）→ `onCursorEvent` 回调；`M1FrameView` 新增独立 CALayer 叠加层（18×24 2x 箭头，视频 layer 之上，不过帧队列）、250ms 无包自动收起、进入视图隐藏本机指针 / 离开、超时、换屏、会话结束恢复（`NSCursor` hide/unhide 成对计数）。
- 诊断：`dgramCursor`/`cursorRejected`/`cursorStale`/`cursorSent`/`cursorSendFailures`；client 汇总打印 `光标包/应用/超时收起/拒绝/乱序丢`，host 打印 `sent/fail`。回环自检（`Tests/stream_session_selftest.m`）新增真实 QUIC 端到端断言：sent=2 / received=2 / rejected=0、指针在主屏时可见位为真。
**M4.1b 实现进度（2026-11-30，形状通道已完成）**：

- 协议/安全：`P1CursorShapeValidate` + `P1CursorShapeCache`（见 §4.2 实现段），单测 19 项（内置/unknown/双字段/缺字段/空 ID/负热点/上限、PNG 合法/热点越界/超宽/超 64 KiB/坏 base64、缓存去重/FIFO 淘汰/顺序）。
- 控制面：`M1ControlSession.sendCursorShape:error:`（Host，仅 STREAMING 且 cursor 已启用）与 `handleCursorShape:`（Client，未协商/畸形丢弃计数 `cursorShapesRejected`）；delegate `controlSession:didReceiveCursorShape:`。
- 渲染：`M1FrameView` 内置五形状 2x 绘制 + PNG 路径，按热点定位（图层锚点左上角 = 光标点 − 热点），未知形状回退箭头；形状全局，客户端 App 应用到所有窗口，新绑定窗口补发最近形状。
- 诊断：`cursorShapesSent/Received/Rejected`、`cursorShapeCached/Evicted`、`cursorSPI`；client 打印 `形状应用`，host 打印 `光标形状 sent` 与 SPI 可用性。
- 回环自检：真实 QUIC 上断言形状到达且 rejected=0（`Tests/stream_session_selftest.m`）。全量单测 395 项 PASS。
- 已知限制（A-10）：SPI 不可用，Host 只能识别标准系统光标；应用自绘光标回退箭头。

**M4.2 实现进度（2026-11-30，音频通道已完成）**：

- 传输（A-15/R-2）：`M1QuicTransport` listener 扩为按 ALPN 归类的入站连接表（`acceptedByALPN`，上限 8 条，同 ALPN 新连接替换旧），`M1StreamNode.hostALPNs` 注册 `rdp1` + `rdp1-audio`；入站子连接 TLS ready 时**先置 Ready 再回调上层**，修复回调内立即发包被「连接未就绪」拒发（C1 音频首包）。
- 采集：`M1CapturePipeline` 新增 SCK 音频输出（`capturesAudio`，48 kHz/2ch，排除本进程），`onAudioSample` 在采集队列回调；`M1FramePipeline` 透传。HostAgent 仅在协商出 audio 且为首屏管线时开启（避免多屏重复采系统音），样本转交当轮 `M1AudioHostChannel`。
- 编解码：`M1AudioEncoder`/`M1AudioDecoder`（AudioToolbox）：ELD CBR 480 样本/包优先，LC 1024 降级；解码器 VBR 输入必须带 `AudioStreamPacketDescription`（缺省 `FillComplexBuffer` 返回 `!dat`），输出必须交错 float32（非交错 -50）。`M1AudioPlayer`：DefaultOutput AudioUnit + 200 ms FIFO，欠载补零。
- 通道：`M1AudioHostChannel` 负责 `feature-status`（opening/active/failed）与 'A' 打包发送；`M1AudioClientChannel` 拨 C1（1s/2s/4s 重拨 ×3）、抖动缓冲（20–80 ms EWMA，硬上限 120 ms，迟到 50 ms 丢）、按 `codec` 变化重建解码器、`discontinuity` 清缓冲、10 ms tick 排期解码。ClientApp 增加 `--audio-delay-ms`（±200）与诊断汇总。
- 测试：`audio_codec_selftest` 15 项（编解码往返、10 ms 节奏、包长 63–120 B、能量保持、未知 codec/超长载荷/截断拒绝）；抖动缓冲单测 23 项；`stream_session_selftest` 新增 C1 闭环（Host 编码合成正弦 → Client 收/缓冲/解码 10/10、丢包 0、目标缓冲 ~29 ms）。全量单测 410+9+23+15 项 PASS。
- 待做：13/14/26 真机 NFR-10 玻璃到耳延迟与 A/V p50/p95 偏差打点（A-12/A-13 验证）、12 h 全特性 soak（M4.4）。

**M4.3 实现进度（2026-12-01，剪贴板通道已完成）**：

- 传输修正（D-31）：C2 改为 datagram；`ProtocolCodec` 新增 `P1PackClipMessage/P1UnpackClipMessage`（CB 帧，≤8 MiB）与 `P1PackClipDataChunk/P1PackClipAck/P1UnpackClipChunk`（`K` 分片 ≤1180B、`fragCount` ≤8192、SACK ≤128 字）。
- 可靠层：`M1ClipTransfer` 单条在飞 latest-wins、窗口 128 片、RTO 200ms→1.6s 重传、令牌桶 ≤4 msg/s 且 ≤8 MiB/s、接收端乱序缓存 + 5ms ACK 节奏 + 完成后全量 ACK 应答重复片。
- 监视/过滤：`M1ClipboardMonitor` 200ms 轮询 `changeCount`，仅 `NSPasteboardTypeString`；concealed/transient/auto-generated/1Password/文件类型跳过；最近 8 条 SHA-256 防环；`applyRemoteText:` 先记哈希再写板。
- 通道：`M1ClipboardHostChannel`（入站子连接 + `onAuxDatagram` 转发）与 `M1ClipboardClientChannel`（拨 `rdp1-clip`，1s/2s/4s 重拨 ×3）；`feature-status` 口径同音频；Host `hostALPNs` 注册 `rdp1-clip`。
- 产品接线：默认双向开启（FR-11/Q-08），两端 `--no-clipboard` 关闭；Host 摘要新增 `剪贴板 文本上行/下行/发送失败`，Client 打印并写 JSON `clipboard`。
- 测试：`clipboard_selftest` 37 项（CB/`K`/ACK 编解码与拒绝路径、64 KiB 65 片闭环、丢 3 片后重传补齐、latest-wins、敏感类型过滤）；`stream_session_selftest` 新增 C2 真实 QUIC 双向闭环（host↔client 文本互通、双方 ACK 各 1 条）。全量单测 410+9+23+15+37 项 PASS，集成 PASSED。
- 待做：A-11 真机验证（13/14 冻结至 12-02 20:48；本机 Sequoia 15.5 需 GUI Terminal 跑）——macOS 15+ 后台读板提示若出现，降级为只同步远端→本地；M4.4 全特性 soak 纳入剪贴板计数。

排期约束：13/14 到 12-02 20:48 前不可用；WAN 测试依赖 26 可用性。

---

## 12. 风险与假设

| 编号 | 风险/假设 | 应对 |
|---|---|---|
| A-10 | Tahoe 26 不再提供光栅光标 SPI | 内置表兜底，形状通道降级不阻塞 |
| A-11 | Sequoia/Tahoe 后台读剪贴板被提示/拒绝 | 降级为客户端→主机单向；RESULTS 记录机型和 OS |
| A-12 | AAC-ELD（CBR 480 样本）在 13/14 的 AudioToolbox 不可用/带额外延迟 | 自动降 AAC-LC；仍不行则仅告警不开音频 |
| A-13 | SCK 音频在某些会话形态（锁屏/无窗口）无输出 | `feature-status{failed}` + 文档写明前提 |
| A-14 | 光标 100 Hz 小包与视频共 C0，在 WAN 下互相挤占 | 先共连接；实测恶化则拆独立 ALPN `rdp1-ptr`（协议预留） |
| A-15 | 三条 QUIC 连接同端口，Host listener 并发 accept/按 ALPN 归类未验证 | M4.0 先做双连接冒烟，再谈音频功能 |
| R-2 | HostAgent 现为单会话串行模型，多连接归属同一 session 需改造 | M4.0 纳入设计，复用 soak 修过的 accept 重臂 |

---

## 13. 决策记录（已冻结，2026-11-30）

| 编号 | 问题 | 结论 | 决策 |
|---|---|---|---|
| Q-05 | 光标形状来源 | 先内置表 + SPI 试验性接入，失败即降级 | D-27 |
| Q-06 | B4b UI 是否在 M4 | 移 M5（M4 只加 `--pairing-status`） | D-30 |
| Q-07 | 音频编解码 | AAC-ELD（CBR 480）> AAC-LC > 降级不开音频 | D-28 |
| Q-08 | 剪贴板默认方向/格式 | 双向文本默认开、可关；图片/HTML 后置 | D-29 |
| Q-09 | 光标是否复用 C0 | 复用（预留 `rdp1-ptr` 拆出后路） | D-26 |

---

## 14. 变更记录

| 日期 | 变更 |
|---|---|
| 2026-11-30 | 首次起草：FR-10/FR-11/B4b 范围、三连接架构、协议 v2 增量、安全增量、NFR-09..13、风险与待拍板 |
| 2026-11-30 | **v1.1 冻结**：Q-05..Q-09 按推荐采纳；D-26..D-30 落 DECISIONS；协议增量并入 PROTOCOL v2-draft；NFR-09..13 并入 DESIGN §2.3；安全项并入 SECURITY-CHECKLIST G 组 |
