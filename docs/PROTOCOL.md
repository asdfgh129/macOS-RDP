# VeilRD（Veil Remote Desktop）控制协议（v1 基线 / v2-draft）

| 项 | 值 |
|---|---|
| 版本 | protocol v2-draft（M4，2026-11-30）；v1 冻结版（2026-11-18）仍是已部署基线 |
| 日期 | 2026-11-16；2026-11-18 11:20 冻结；2026-11-22 帧头 v3；2026-11-23 多屏字段（v1.3）；2026-11-24 v1.4 会话内换屏 + text 输入；2026-11-30 v2-draft 特性协商 + 光标/音频/剪贴板子通道；2026-12-01 C2 传输修正（D-31） |
| 状态 | **v1 已冻结（2026-11-18 11:20），作为 M1 基线**。v2 增量（§3.3、§4.1–§4.3、§6）为 **M4 已冻结设计**（2026-11-30，D-26..D-29）；§3.3 特性协商与 `feature-status` 随 M4.0 落地，§4.1 光标位置包随 M4.1 落地，§4.2 音频包随 M4.2 落地（2026-11-30），§4.3 剪贴板随 M4.3 落地（2026-12-01，C2 改为 datagram + `K` 分片；D-31）；未协商时行为与 v1 完全一致 |
| 上位文档 | `docs/DESIGN.md` §3.2 / §4.3 / §5 |

---

## 1. 通道与端口

**v2 修正（2026-11-30，对齐实现）**：v1 表格写「控制 TLS/TCP 47990、帧 QUIC 47991」，实际自 D-14 起控制消息与视频帧共用**一条 QUIC 连接**（ALPN `rdp1`，datagram 首字节 `C`/`M` 分流），47990/TCP 从未部署。v2 以本节为准：

| 通道 | 传输 | 默认端口 | ALPN | 内容 |
|---|---|---|---|---|
| 控制 + 视频 | **QUIC datagram**（C0） | 47991/udp | `rdp1` | 控制消息（首字节 `C`）+ 编码帧（`M`）+ 光标位置（`P`，v2） |
| 音频 | QUIC datagram（C1，v2） | 同上 | `rdp1-audio` | 音频包（首字节 `A`），100 pkt/s |
| 剪贴板 | QUIC **datagram**（C2，v2；自建可靠分片，D-31） | 同上 | `rdp1-clip` | 文本消息（`CB` 帧装在 `K` 分片里），低频大块 |
| 发现 | Bonjour/mDNS `_macos-rdp._tcp` | — | — | Host 广播：名称、协议版本范围、配对状态 |

- 三条连接**全部由客户端主动拨号**到 Host 同一 UDP 端口，Host listener 按 ALPN 归类到同一会话；NAT 只需一条固定端口映射（D-25）。
- 子连接（音频/剪贴板）只在 `features` 协商成功后建立；未协商或建立失败时行为与 v1 一致，且**不影响 C0 上的视频/输入**（D-26）。
- 控制通道消息：4 字节大端长度前缀 + UTF-8 JSON（承载于 C0 的 `C` datagram，可靠性由 M1ControlLink 自建，见 D-14）。
- 帧通道二进制头见 §4。协议版本协商：`hello` 携带 `protoMin/protoMax`，双方取交集最大值；无交集 → `bye{reason:"PROTO_MISMATCH"}`。

## 2. 会话状态机

```
DISCOVERED → TLS_CONNECTED → PAIRED → NEGOTIATED → DISPLAYS_READY → STREAMING
     任意状态 ──bye/error──► CLOSED；STREAMING ──心跳超时──► SUSPENDED ──重连──► NEGOTIATED
```

- 配对（首次）：Host 生成 6 位配对码（本地日志/接屏显示），Client `pair-request{code}` → Host `pair-confirm{certFingerprint}`；双方存对方证书指纹（Keychain），后续连接 TOFU 校验，指纹变更必须重新配对。
- 已配对重连：TLS 握手后 `hello` 携带指纹，校验通过直接 `session-resume`，Host 保留虚拟屏与桌面状态。
- 心跳：双向 `heartbeat` 每 1s；5s 未收到 → 判断断线。Client 指数退避重连（1s 起，上限 10s）；Host 会话待命 60s 不销毁桌面，超时后 `teardown` 但保留配对。

## 3. 控制消息（JSON）

公共字段：`{"v":1, "type":"...", "seq":N, ...}`；`seq` 单调递增，响应消息带 `ack:N`。

| type | 方向 | 载荷 | 说明 |
|---|---|---|---|
| `hello` | 双向 | `protoMin, protoMax, certFingerprint, role, osVersion, arch` | TLS 建立后首条；arch 必须 x86_64 |
| `pair-request` | C→H | `code` | 仅首次配对 |
| `pair-confirm` | H→C | `certFingerprint, hostName` | 配对成功 |
| `capabilities` | H→C | `maxDisplays, maxResolution, hidpi, encoders[], safePoints[]`；v2 可选 `features[], cursor, audio, clipboard` | 协商依据；safePoints 含 4096×2304@55；v2 字段见 §3.3 |
| `session-start` | C→H | `specs:[{w,h,hidpi,refresh}], bitrateKbps, fps`；v2 可选 `features[]` | 请求建屏；v2 声明客户端启用的特性 |
| `session-resume` | C→H | `sessionID` | 重连恢复 |
| `session-ready` | H→C | `sessionID, displays:[{displayID,w,h}]`；v2 可选 `features[]` | 全部屏 liveness+SCK 可见后才发；v2 字段为实际启用特性 |
| `session-update` | C→H | `updateID, specs[]` | 动态改分辨率/屏数；Host 事务性执行，失败回滚但不结束会话 |
| `session-update-result` | H→C | `updateID, ok, displays[]` 或 `updateID, ok:false, error{code,detail}` | 换屏结果；`ok:false` 时旧屏与会话继续可用 |
| `session-error` | H→C | `code, detail, recoverable` | 错误码见 §5 |
| `input` | C→H | 见 §3.1 | 高频，不要求 ack |
| `keyframe-request` | C→H | `displayID, reason` | 丢帧/解码失败/重连后；按屏限速 300ms |
| `keyframe-sent` | H→C | `displayID, frameSeq` | 响应确认 |
| `frame-nack` | C→H | `displayID, frameSeq, fragCount, indices[]` 或 `all:true` | 定向补片：缺失分片下标（≤64）或整帧重发；按屏限速 5ms |
| `feature-status` | H→C | `feature, state:"opening/active/failed/disabled", detail` | v2：子通道运行时状态；失败只降级，不掀会话（§3.3） |
| `cursor-shape` | H→C | `shapeID, hotspotX, hotspotY, png(base64)/builtin` | v2：光标形状（低频、可靠）；`shapeID` 为内容哈希，客户端缓存去重 |
| `heartbeat` | 双向 | `ts` | 1s |
| `time-sync` | C→H | `t0` | 客户端本地 epoch 微秒；仅 STREAMING 态 |
| `time-sync-reply` | H→C | `t0, t1` | Host 收到即回：原样带回 `t0`，`t1` 为 Host 本地 epoch 微秒 |
| `bye` | 双向 | `reason` | 正常关闭 |

**时钟差估计（A-02 打点）**：客户端发送记 `t0`，Host 收到即回并记 `t1`，客户端收到记 `t2`；
`RTT = t2 − t0`（含 Host 处理，通常 <1 ms），`offset = t1 − (t0+t2)/2`，只保留 **最小 RTT** 的样本，
`RTT > 5000 ms` 丢弃。该 offset 用于把帧头里的采集时刻换算到客户端时基；不逐帧修正，
也不参与渲染调度。

### 3.1 input 载荷

```json
{"type":"input","seq":N,"displayID":4128835,"event":{
  "kind":"mouse|key|scroll|flags|text",
  "displayID":4128835,        // 与消息层同值；两处都带，读任一处均可（见下）
  "x":0.0,"y":0.0,            // 归一化 0..1（相对目标虚拟屏，Renderer 已做坐标变换）
  "button":"left|right|other", "action":"down|up|move|drag",
  "keyCode":0, "unicode":"",   // key：keyCode 为主，unicode 为可打印字符
  "text":"",                   // text：本地 IME 已上屏的整串文本（≤256 UTF-16）
  "flags":{"cmd":0,"shift":0,"opt":0,"ctrl":0,"caps":0},
  "dx":0.0,"dy":0.0            // scroll
}}
```

- **`displayID` 的位置**：消息层与 `event` 内**都写**，接收方读任一处均可。
  冻结时（2026-11-17）文档写在消息层，而 `P1InputCodec` 实现放在 `event` 内；
  2026-11-18（D-17 C-17.3）改为发送时两处都带、接收时 `event` 内缺失则回落到消息层，
  消除「照文档实现就对不上」的坑。`kind:"flags"` 的 `displayID` 记为 0（不参与屏坐标）。
- 坐标一律归一化传输，Host 侧乘以目标屏实际 points 尺寸——分辨率协商变化不影响输入通路。
- 仅 STREAMING 态收发：非该态发送方丢弃并计数，接收方丢弃并计数，都不视为协议错误。
- 修饰键采用**状态同步**而非逐事件转发：Client 维护状态机，变化时发 `kind:"flags"` 全量；重连后必发一次全量复位。
- Host 注入修饰键时把掩码增量拆成**逐键 `flagsChanged`（带 HID 键码 57/56/59/58/55，先抬后按）**；
  只改掩码不带键码的事件在部分 App（实测文本编辑器）里不更新 Shift 状态。
- `kind:"text"`（FR-06）：本地输入法组合完成后的整串文本，Host 用完整 unicode 串一次注入（keyCode 0），
  不经 Host 输入法二次解释；空串或超过 256 个 UTF-16 单元视为非法事件。带 cmd/ctrl/opt 的按键由
  Client 应用层按快捷键语义处理，不发 `text`。
- Host 注入速率限制：单会话 ≤ 1000 event/s，超限丢弃 move 类（保留 down/up/key，`text` 不丢）。

### 3.2 多屏路由（2026-11-23，M2）

- `session-start.specs` 的条数即屏数，上限 `capabilities.maxDisplays`（当前 8）；超过时 Host 回
  `session-error{code:"SPEC_UNSUPPORTED", recoverable:false}`。`session-ready.displays[]` 给出每块虚拟屏的 `displayID`。
- **帧序号按屏独立**：每块屏一条采集/编码管线，`frameSeq` 各自从 0 递增，跨屏不共享序号空间。
  缺口判据、重组、补片都只在单屏内进行；接收端按屏各建一个重组器/帧队列。
- `keyframe-request` / `frame-nack` 必须携带 `displayID`，Host 只对该屏管线响应。兼容语义：
  发送端 `displayID=0` 表示未指定，Client 在写线时回落到 `session-ready` 的首屏；Host 收到 0 视为
  “全部管线”（旧单屏客户端行为），未知的非 0 ID 直接忽略并计数。
- 输入事件内的 `displayID` 在多屏下必填（鼠标按该屏 Quartz bounds 换算）；Host 对未知 ID 的
  鼠标事件拒绝注入而不是落到默认屏。`kind:"flags"` 仍不参与屏坐标。
- 限流（关键帧 300ms、补片 5ms）按 `displayID` 独立记账，一块屏的频繁请求不会拖住其它屏。
- `session-update` 的 `specs` 与 `session-start` 同一套规则（条数/分辨率校验）；Host 先建新屏、
  校验通过后才销毁旧屏，任一环节失败都回滚到旧屏并回 `session-update-result{ok:false}`，**会话不中断**。
  成功时 Host 回新的 `displays[]`；虚拟屏是重建的，`displayID` 与 `frameSeq` 都从新屏重新开始，
  Client 必须按结果重绑窗口/重组器，旧屏迟到的帧直接丢弃。

### 3.3 特性协商（v2，2026-11-30，D-26）

| 消息 | 字段 | 说明 |
|---|---|---|
| `capabilities`（H→C） | `features:["cursor","audio","clipboard"]` | Host 支持的特性集，可缺省 |
| 同上 | `cursor:{maxRateHz, shape:"png/builtin"}` | 位置包上限与实际形状能力 |
| 同上 | `audio:{codecs:["aac-eld"], sampleRate:48000, channels:2, bitrateKbps:128}` | 音频编解码与参数 |
| 同上 | `clipboard:{maxBytes:8388608, formats:["text/plain"]}` | 剪贴板上限与格式白名单 |
| `session-start`（C→H） | `features:[...]` | 客户端从交集里选择的启用项 |
| `session-ready`（H→C） | `features:[...]` | Host 实际启用的项；可能与请求不同（资源不足时裁剪） |

- **兼容规则**：任一端缺 `features` → 全部关闭，行为等同 v1；老端对未知消息/字段静默忽略（既有语义）。帧头保持 v3、控制 JSON `v` 保持 1，版本协商仍走 `hello.protoMin/protoMax`。
- **失败语义**：音频/剪贴板子通道建连或运行失败只发 `feature-status{failed}` 并按 1s/2s/4s 退避重试，**不得**发 `session-error`、不得关闭会话；这与 FR-07 换屏失败不动会话的口径一致。
- **门控**：所有子通道数据只在 STREAMING 态收发；非该态发送方丢弃并计数，接收方丢弃并计数（与 §3.1 输入同规则）。

## 4. 帧通道二进制头（v3：26 字节，大端）

| 偏移 | 字段 | 宽度 | 说明 |
|---|---|---|---|
| 0 | magic `MR` | 2 | 0x4D52 |
| 2 | version | 1 | 当前 **3**（与控制通道 JSON 的 `v` 相互独立） |
| 3 | flags | 1 | bit0=keyframe, bit1=帧末分片, bit2=含 SPS/PPS |
| 4 | displayID | 4 | 对应虚拟屏（`CGDirectDisplayID` 是 32 位，实测可达 0x78CD0400，不能压成 16 位） |
| 8 | frameSeq | 4 | 单调递增，重组与丢帧判据 |
| 12 | fragIdx | 2 | 分片序号 |
| 14 | fragCount | 2 | 总分片数（≤65535，单帧 ≈75MB） |
| 16 | payloadLen | 2 | 本分片载荷字节数（≤1150，见下方 D-01 说明） |
| 18 | capturedAtUs | 8 | Host 采集时刻（Unix epoch 微秒）；0 表示未知 |

**v1 → v2 变更（2026-11-18）**：`fragIdx/fragCount` 由 1 字节扩为 2 字节，帧头 16B→18B。
原因是 v1 的单帧上限 255×1150 B ≈ 286 KB，而 3440×1440 的关键帧会超过它，
`P1FragmentPayload` 直接拒发 ⇒ 整帧发不出去 ⇒ 接收端只能等下一个关键帧（实测首帧 4069 ms）。

**v2 → v3 变更（2026-11-22，A-02 打点）**：新增 64-bit `capturedAtUs`，帧头 18B→26B。
Host 在把像素缓冲交给编码器时打点，编码回调按 PTS 回填到 `M1EncodedFrame`；Client 用该值作为
解码 sample buffer 的 PTS，VT 输出回调带回，最终在 `M1FrameView` 贴层处与本地 epoch 相减，
得到 **capture→render** 延迟（原始差可能为负，报告时再加回 `time-sync` 估出的 host−client 时钟差）。
该指标不含显示器扫描与摄像头采样，不能等同于 glass-to-glass，只用于定位管线内延迟。

v2 及更早帧头一律按 `BadVersion` 拒绝，不做兼容回退（双端始终同版本构建）。
`payloadLen` 上限仍是 1150，分片预算不变：26+1150=1176 < 1497 协商下限。

载荷：AVCC（长度前缀 NALU）；关键帧分片带 SPS/PPS（flags bit2）。`capturedAtUs` 随帧头传，仅用于延迟打点，不参与渲染调度。

`frameSeq` 与 `displayID` 一起构成帧的身份：多屏时各屏序号空间独立（见 §3.2），接收端按
`displayID` 分流到各自重组器，不把不同屏的序号放一起判缺口。

丢帧策略：FrameReceiver 检测 frameSeq 缺口 → 丢弃该帧全部分片 → `keyframe-request`；解码器在关键帧到达前不产出。旧帧迟到直接丢弃（实时性优先）。已由 `P1FrameReassembler` 实现并单测。

**D-01 补充**：帧通道已定为 QUIC datagram（`nw_quic_set_stream_is_datagram`）。QUIC short header + AEAD tag 约 20–30 B，分片上限已按 **1150 B** 下调（`P1FrameMaxPayload`），为 1200 B MTU 留出头部余量；帧头 payloadLen 与分片器共用该常量，并已同步单测。

### 4.1 光标位置包（v2，C0 datagram，首字节 `P`=0x50）

Host 保持 `showsCursor=NO`（帧内不烧光标），另发独立位置包；100 Hz 上限、变化 ≥0.5 pt 或可见性翻转才发，最新值即真值（D-27）。

| 偏移 | 字段 | 宽度 | 说明 |
|---|---|---|---|
| 0 | magic `'P'` | 1 | 0x50 |
| 1 | version | 1 | 1 |
| 2 | flags | 1 | bit0=visible，bit1=buttonDown |
| 3 | reserved | 1 | 0 |
| 4 | displayID | 4 | 与帧头同语义；不可见时记 0 |
| 8 | x | 2 | 归一化 ×65535 |
| 10 | y | 2 | 归一化 ×65535 |
| 12 | seq | 4 | 单调递增，用于去旧/诊断 |
| 16 | capturedAtUs | 8 | Host 采集时刻（Unix epoch 微秒，同 §4） |

坐标接收方钳到 [0,1]；未知 `displayID` 丢弃并计数。形状走控制消息 `cursor-shape`（§3），全局不分屏；带 `builtin` 字段时给出 arrow/ibeam/hand/resize-h/resize-v 基础形状名，客户端按内置表绘制；带 `png` 字段时按位图绘制。

**实现（M4.1，2026-11-30）**：位置包已落地。Host 100Hz 轮询、移动 ≥0.5 pt / 可见性 / 按键翻转才发，**静止时 200ms 保活**（客户端据此维持叠加层并隐藏本机指针），**会话首包无条件发送**（含初始 `visible=0`）；包走控制优先级队列，避免排在整帧分片后（A-14）。客户端丢弃 `seq` 未前进的乱序/重复包并计数（`cursorStale`）；250ms 无包自动收起叠加层并恢复本机指针。

**形状（M4.1b，2026-11-30）**：Host 主队列 4Hz 采样 `NSCursor.currentSystemCursor`，变化才发 `cursor-shape`（控制通道，可靠）。载荷字段：`shapeID`（1–64 字符，内置为 `builtin-<name>`）、`hotspotX`/`hotspotY`（0–127，左上原点）、以及 `builtin` 或 `png` 二选一。校验（接收端与发送端同用 `P1CursorShapeValidate`）：内置名 ∈ {arrow, ibeam, hand, resize-h, resize-v}；PNG 必须是 PNG 签名 + IHDR，宽高 ≤128、解码后 ≤64 KiB、热点必须落在图内。畸形/越界消息丢弃并计入 `cursorShapesRejected`，**不按协议违例关闭会话**（G3）。客户端按 `shapeID` 缓存 ≤32 项（FIFO），同 ID 不重存；形状全局不分屏，应用到所有窗口。Host 当前只发内置表；PNG 路径两端已贯通，SPI 可用时无需改协议。

### 4.2 音频包（v2，C1 datagram，首字节 `A`=0x41）

一包一帧，100 pkt/s，AAC-ELD 48 kHz 立体声 128 kbps（10 ms/帧，约 160 B 载荷），线速率约 140 kbps（D-28）。

| 偏移 | 字段 | 宽度 | 说明 |
|---|---|---|---|
| 0 | magic `'A'` | 1 | 0x41 |
| 1 | version | 1 | 1 |
| 2 | codec | 1 | 1=aac-eld，2=aac-lc（降级） |
| 3 | flags | 1 | bit0=discontinuity（编码器重建后首包） |
| 4 | seq | 4 | 丢包统计/诊断 |
| 8 | tsUs | 8 | 采集时刻（Host epoch 微秒） |

包长 ≤1180 B。接收端抖动缓冲 20–80 ms 自适应（硬上限 120 ms）；播放时刻 = `tsUs − clockOffsetUs + JitterTarget`，`clockOffsetUs` 来自 §3 的 `time-sync` 最小 RTT 样本。丢帧用 PLC（静音/上帧衰减）掩盖，不做 FEC（本期）。

**实现（M4.2，2026-11-30）**：Host 在 `features` 协商出 audio 后仅对首屏管线开 SCK `capturesAudio`（48 kHz/2ch，排除本进程音频），PCM 经 `M1AudioHostChannel` 用 AudioToolbox AAC-ELD 编码（CBR 480 样本/包，无 cookie；不可用时自动降 AAC-LC 1024 样本/包，`codec` 字段随之变化，接收端按 `codec` 变化重建解码器）；`feature-status` 依次 `opening`→首个包发出后 `active`，编码器准备失败为 `failed` 并拒绝该子连接。Client `M1AudioClientChannel` 用同一身份/钉死指纹拨 `rdp1-audio`（1s/2s/4s 退避，3 次后 `failed`，不影响视频）；抖动缓冲按到达偏差 EWMA(1/16) 自适应目标，`audioDelayMs` 并入排期（±200 ms 钳制）；解码输出交错 float32 → AudioUnit 播放（200 ms FIFO，欠载补零即 PLC 本期形态），重拨/编码器重建后首包置 `discontinuity` 并清缓冲。入站子连接在交给上层回调前已置 Ready，回调内可直接发包（C1 首包不被「未就绪」拒发）。

### 4.3 剪贴板通道（v2，C2 datagram + 自建可靠分片）

**传输修正（D-31，2026-12-01）**：原设计「QUIC 双向可靠流」在当前 Network.framework 下不可实现——一个 `nw_connection` 只有一个流上下文、无同连接多流 API，且多 ALPN 共享 listener 的 QUIC 参数，入站子连接只能继承 datagram 语义（混合模式实测 host 侧流发送 EOPNOTSUPP）。因此 C2 仍为专用 `rdp1-clip` 连接，但走 datagram，可靠性在应用层自建（与控制通道 D-14 同思路）。

客户端在协商出 `clipboard` 后拨 `rdp1-clip` 连接；每条消息先编码为 CB 帧，再切成 `K` 分片 datagram 传输。

**CB 消息帧**（重组完成后交付）：

| 偏移 | 字段 | 宽度 | 说明 |
|---|---|---|---|
| 0 | magic `CB` | 2 | 0x4342 |
| 2 | version | 1 | 1 |
| 3 | flags | 1 | 保留（0） |
| 4 | payloadLen | 4 | UTF-8 载荷字节数，≤ 8388608（8 MiB） |

**`K` 分片 datagram**（magic `K`=0x4B，version 1）：

| 偏移 | 字段 | 宽度 | 说明 |
|---|---|---|---|
| 0 | magic `'K'` | 1 | 0x4B |
| 1 | version | 1 | 1 |
| 2 | type | 1 | 1=DATA，2=ACK |
| 3 | flags | 1 | DATA：bit0=first、bit1=last；ACK：0 |
| 4 | transferID | 2 | 每条消息 +1（0 跳过），latest-wins |
| 6 | fragIndex / ackWords | 2 | DATA：分片下标；ACK：SACK 字数 |
| 8 | fragCount / — | 2 | DATA：总片数（≤8192）；ACK：位图从偏移 8 开始 |

- DATA 载荷 = 包长 − 10，≤1024 B（总包 ≤1180 B）；`fragCount` ≤8192，`K` 包超界即丢弃。
- ACK 载荷为 `ackWords × u64` 大端位图，bit (word×64+i) 置位 = `fragIndex` 已收；`ackWords` 1–128，长度必须与字数一致。
- 发送端：窗口 128 片在飞、RTO 200ms 起翻倍至 1.6s 超时重传、新的本地复制直接顶掉在飞消息；接收端：按 transferID 归并，乱序缓存，收齐校验 CB 后交付；≥5ms 回 ACK，收齐立刻回全量 ACK，已完成的 transferID 重复到达时重发全量 ACK。

单条 ≤8 MiB、≤4 条/s、≤8 MiB/s；只同步 `text/plain`，命中 concealed/transient/auto-generated 类型一律不同步（D-29）。防环：本地记录最近 8 条内容哈希，收到远端内容写板后自身轮询看到同哈希跳过；双向冲突 last-writer-wins。

## 5. 错误码（session-error.code）

| code | 含义 | recoverable |
|---|---|---|
| `CREATE_FAILED` | 建屏失败（identity 被拒等） | 是（换 identity/降规格） |
| `MODE_COMMIT_FAILED` | mode 未落地 | 是 |
| `LIVENESS_FAILED` | online/active/镜像异常 | 是 |
| `VISIBILITY_FAILED` | SCK 不可见 | 是（Tahoe identity walk） |
| `ENCODER_STALLED` | 编码会话无产出（PR #288 陷阱） | 是（降分辨率重建） |
| `WINDOWSERVER_SPI_TIMEOUT` | SPI 熔断 | **否，Host 整体重建，Client 停连并提示** |
| `PROTO_MISMATCH` / `AUTH_FAILED` / `SPEC_UNSUPPORTED` | 协商类 | 否 |

## 6. 安全要求

- 控制通道强制 TLS 1.3；帧通道由 **QUIC 的 TLS 1.3** 提供加密与身份校验（D-01 已定，不再自研 AES-GCM）。v2 的音频/剪贴板子连接同样走 QUIC TLS 1.3，使用同一身份与指纹钉死口径。
- 未配对指纹的连接在 `hello` 后即断；配对码 5 分钟有效、试错 5 次锁定 10 分钟。
- 输入注入仅接受 STREAMING 态会话；`bye`/断线后立即清空修饰键状态。
- v2 子通道（D-26）：只在已钉死指纹 + STREAMING + 特性协商成功的会话内接受；任一子通道失败只降级、不断会话。
- `cursor-shape`：PNG ≤128×128、≤64 KB，热点必须在图内，解码失败即丢弃（防畸形图/超大图 DoS）；位置包坐标钳到 [0,1]、未知 `displayID` 丢弃。
- 音频：单包 ≤1180 B、`codec` 白名单、抖动缓冲硬上限 120 ms。
- 剪贴板：concealed/transient/auto-generated 与文件类型一律不同步；单条 ≤8 MiB、限速 4 条/s；`K` 分片 ≤1180 B、`fragCount` ≤8192、SACK 字数 ≤128；内容不落盘。

## 7. 待决与变更

- D-01 已决（2026-11-17，QUIC datagram）；**v1 已冻结（2026-11-18 11:20）**。帧通道实现细则（ALPN `rdp1`；v2 另注册 `rdp1-audio`/`rdp1-clip`；idle timeout 30s、max UDP payload 1200B、分片上限 1150B）见 D-01 与 §4，由 M1 按此实现，不再作为冻结前置；拥塞控制使用 Network.framework 默认策略，P2 双机实测后再评估调优。
- 光标通道（FR-10）：v1 预留的 `type:"cursor"` 在 v2 落地为「位置包 §4.1 + 形状消息 `cursor-shape`」，设计见 D-27 / `docs/M4-DESIGN.md` §4。
- 多屏（M2）只扩展既有消息字段（`displayID` 贯通关键帧/补片、`frameSeq` 按屏独立），不改帧头格式与 `v` 版本号；`specs` 上限 8 屏，超出由 Host 明确拒绝。
- 变更记录：v2-draft 2026-12-01 **§1/§4.3/§6 C2 改为 datagram + `K` 分片自建可靠传输**（D-31，平台不支持共享 listener 按 ALPN 切流）；v2-draft 2026-11-30 **§1 对齐实现（三连接/ALPN 注册表）+ §3 增 `feature-status`/`cursor-shape` + §3.3 特性协商 + §4.1 光标包/§4.2 音频包/§4.3 剪贴板流 + §6 安全增项**（D-26..D-29，`docs/M4-DESIGN.md`）；v1.4 2026-11-24 **§3 新增 `session-update-result`、§3.1 新增 `text` 输入与逐键 `flagsChanged` 语义、§3.2 补 `session-update` 事务规则**（FR-06/FR-07，JSON `v` 仍为 1）；v1.3 2026-11-23 **§3 新增 `frame-nack` 与 §3.2 多屏路由**（per-display 序号/限流、`displayID=0` 兼容语义、8 屏上限）；v1.2-draft 2026-11-22 **帧头 v3（26B，内嵌 `capturedAtUs`）+ 控制通道 `time-sync`/`time-sync-reply`**，为 A-02 提供 capture→render 打点（JSON `v` 不变）；v1.1-draft 2026-11-18 **§3.1 明确 `displayID` 位置（两处都带）+ 只在 STREAMING 态收发**，实现见 D-17；v1-draft 2026-11-16 首次起草；2026-11-17 按 D-01 更新 §1/§4/§6/§7（帧通道 = QUIC datagram）；2026-11-18 分片上限由 1200 下调为 1150 B，并补齐 §3.1 输入编解码与 §2 状态机的单测实现；2026-11-18 11:20 **冻结为 v1**（评审通过，M1 基线），QUIC 实现细则以 D-01 为准，双机端到端实测转入 P2 验收。