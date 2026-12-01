//
//  ProtocolCodec.h
//  P1-ClientProbe
//
// 控制协议 v1 / 帧头 v3 编解码（对应 docs/PROTOCOL.md §1 §3 §4）：
//    - 控制通道：4 字节大端长度前缀 + UTF-8 JSON，流式解析（支持粘包/拆包）
//    - 帧通道：26 字节大端帧头 pack/unpack、分片切分、按 frameSeq 重组与丢帧判据
//
//  纯函数 + 纯内存状态机，不依赖 WindowServer / 网络，任何机器可跑单测。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const P1ProtocolErrorDomain;

typedef NS_ENUM(NSInteger, P1ProtocolErrorCode) {
    P1ProtocolErrorBadJSON = 1,
    P1ProtocolErrorBadMessage,          // 缺 v/type，或类型不对
    P1ProtocolErrorBadVersion,          // v != 1
    P1ProtocolErrorBadLength,           // 长度前缀为 0 或超过上限
    P1ProtocolErrorTruncated,           // 数据不足（流式解析的正常中间态，不算错误）
    P1ProtocolErrorBadMagic,
    P1ProtocolErrorBadHeader,           // fragIdx >= fragCount 等
    P1ProtocolErrorPayloadTooLarge,
};

// 控制通道单帧上限：1 MiB。超过视为恶意/错位，直接断开而不是继续攒内存。
extern const NSUInteger P1ControlMaxFrameBytes;

// 帧通道常量（PROTOCOL.md §4）
extern const uint16_t P1FrameMagic;        // 0x4D52 'MR'
extern const uint8_t  P1ProtocolVersion;      // 1（控制通道 JSON 的 v 字段）
// 帧头版本。v2 把 fragIdx/fragCount 从 uint8 扩到 uint16：
//   v1 单帧上限 255×1150≈286KB，3440×1440 的关键帧就会打穿（整帧发不出去）。
//   v3 追加 64-bit 采集墙钟（epoch 微秒），用于 A-02 capture→render 延迟打点。
//   帧头因此从 16B→18B→26B；26+1150=1176 仍在 1497 协商下限内。
extern const uint8_t  P1FrameHeaderVersion;   // 3
extern const NSUInteger P1FrameHeaderSize;    // 26
extern const NSUInteger P1FrameMaxPayload;    // 1150（QUIC datagram 头空间安全值）
// 单帧分片数硬上限 65535（受 fragCount 位宽约束），≈75MB。
extern const uint32_t P1FrameMaxFragments;

typedef NS_OPTIONS(uint8_t, P1FrameFlags) {
    P1FrameFlagKeyframe      = 1 << 0,  // bit0
    P1FrameFlagLastFragment  = 1 << 1,  // bit1：帧末分片
    P1FrameFlagHasParamSets  = 1 << 2,  // bit2：含 SPS/PPS
};

typedef struct {
    uint8_t  flags;
    uint32_t displayID;
    uint32_t frameSeq;
    uint16_t fragIdx;
    uint16_t fragCount;
    uint16_t payloadLen;
    uint64_t capturedAtUs;   // 主机采集时刻（Unix epoch 微秒）；0 表示未知
} P1FrameHeader;

#pragma mark - 控制通道

// 生成一条控制消息帧（自动补齐 v=1）。msg 必须含 type:NSString、seq:NSNumber。
NSData * _Nullable P1EncodeControlMessage(NSDictionary *msg, NSError * _Nullable * _Nullable error);

// 便捷构造：P1MakeControlMessage(@"heartbeat", 42, @{@"ts": @(123)})
NSDictionary *P1MakeControlMessage(NSString *type, int64_t seq, NSDictionary * _Nullable payload);

// 解析一整帧（不含长度前缀，输入为前缀之后的 JSON 字节）。
NSDictionary * _Nullable P1DecodeControlMessage(NSData *jsonBytes, NSError * _Nullable * _Nullable error);

// 流式解析：appendData 后反复取 nextMessage，直到返回 nil。
// 返回 nil 且 error 为 nil ⇒ 数据还不够，等更多字节（正常中间态）。
@interface P1ControlFrameParser : NSObject
- (void)appendData:(NSData *)data;
- (nullable NSDictionary *)nextMessageWithError:(NSError * _Nullable * _Nullable)error;
@property (nonatomic, readonly) NSUInteger bufferedBytes;
- (void)reset;
@end

#pragma mark - 帧通道

NSData *P1PackFrameHeader(P1FrameHeader header);
BOOL P1UnpackFrameHeader(NSData *data, P1FrameHeader *out, NSError * _Nullable * _Nullable error);

#pragma mark - 光标通道（v2-draft，PROTOCOL.md §4.1）

// 光标位置包：与帧分片共用 C0 datagram，按首字节 0x50 'P' 分流。
// 主机在推流端只报「位置 + 可见 + 按键」，形状走 cursor-shape 控制消息（M4.1b）。
// 坐标是该屏 Quartz bounds 内的归一化值 ×65535（与 input 事件的 0..1 同约定，原点在左上）。
extern const uint8_t    P1CursorMagic;         // 0x50 'P'
extern const uint8_t    P1CursorVersion;       // 1
extern const NSUInteger P1CursorPacketSize;    // 24

typedef NS_OPTIONS(uint8_t, P1CursorFlags) {
    P1CursorFlagVisible    = 1 << 0,   // bit0：光标应显示（客户端按此隐藏/恢复本机指针）
    P1CursorFlagButtonDown = 1 << 1,   // bit1：左键按下（客户端画按下态）
};

typedef struct {
    uint8_t  flags;
    uint32_t displayID;
    uint16_t x;              // 归一化 ×65535
    uint16_t y;              // 归一化 ×65535
    uint32_t seq;            // 每包递增，客户端据此丢弃乱序/过期包
    uint64_t capturedAtUs;   // 主机采集时刻（Unix epoch 微秒），0 = 未知
} P1CursorPacket;

NSData *P1PackCursorPacket(P1CursorPacket p);
// 长度不足 24、magic/version 不符即失败；不做 seq 单调性校验（由接收方判断）。
BOOL P1UnpackCursorPacket(NSData *data, P1CursorPacket *out, NSError * _Nullable * _Nullable error);

// 归一化坐标 ↔ 线格式：两头都 clamp 到 [0,1]，保证 0/1 精确往返。
uint16_t P1CursorCoordinateToWire(double normalized);
double   P1CursorCoordinateFromWire(uint16_t wire);

#pragma mark - 光标形状（v2-draft，PROTOCOL.md §4.2）

// cursor-shape 控制消息是低频可靠路径：Host 只发内容标识 + PNG/builtin，
// Client 按 shapeID 缓存去重（≤32 项）后覆盖叠加层。
extern const NSUInteger P1CursorShapeMaxPNGBytes;    // 64 KiB（解码后）
extern const NSUInteger P1CursorShapeMaxDimension;   // 128（宽、高各自的上限）
extern const NSUInteger P1CursorShapeCacheLimit;     // 32（FIFO 淘汰）

// 内置形状名：arrow / ibeam / hand / resize-h / resize-v。
NSArray<NSString *> *P1CursorBuiltinShapeNames(void);
BOOL P1CursorShapeNameIsKnown(NSString *name);

// 校验并归一化 cursor-shape 载荷（type 可含可省）。成功返回
// @{shapeID, hotspotX, hotspotY, builtin 或 pngData}；畸形/越界返回 nil 并写 error。
// 安全边界（G3）：PNG 必须真 PNG、≤128×128、≤64 KiB，热点必须在图内；
// 解析失败只丢弃该消息，由调用方计数，不当作协议违例掀会话。
NSDictionary * _Nullable P1CursorShapeValidate(NSDictionary *message,
                                               NSError * _Nullable * _Nullable error);

// Client 形状缓存：shapeID 去重，超出 32 项按插入顺序淘汰。
@interface P1CursorShapeCache : NSObject
@property (nonatomic, readonly) NSUInteger count;
@property (nonatomic, readonly) NSUInteger evictions;
- (BOOL)storeShape:(NSDictionary *)shape;   // 归一化记录；已存在返回 NO
- (NSDictionary * _Nullable)shapeForID:(NSString *)shapeID;
- (NSArray<NSString *> *)shapeIDs;
@end

#pragma mark - 音频包（v2-draft，PROTOCOL.md §4.2）

// 音频走独立 C1 连接（ALPN rdp1-audio），一 datagram 一帧，100 pkt/s。
// 头 16 字节大端；载荷上限 1180-16，给 QUIC/UDP 头留余量。
extern const uint8_t    P1AudioMagic;              // 0x41 'A'
extern const uint8_t    P1AudioVersion;            // 1
extern const NSUInteger P1AudioHeaderSize;         // 16
extern const NSUInteger P1AudioMaxDatagramBytes;   // 1180
extern const uint32_t   P1AudioSampleRate;         // 48000
extern const uint32_t   P1AudioChannels;           // 2
extern const uint32_t   P1AudioFrameSamples;       // 480（AAC-ELD 10ms）

typedef NS_ENUM(uint8_t, P1AudioCodec) {
    P1AudioCodecAACELD = 1,
    P1AudioCodecAACLC = 2,
};

typedef NS_OPTIONS(uint8_t, P1AudioFlags) {
    P1AudioFlagDiscontinuity = 1 << 0,   // 编码器重建/切码后的首包
};

typedef struct {
    uint8_t  codec;
    uint8_t  flags;
    uint32_t seq;
    uint64_t tsUs;    // 采集时刻（Host epoch 微秒，与帧头 capturedAtUs 同语义）
} P1AudioPacket;

// 打包：校验 codec 白名单与总长；失败返回 nil（载荷过大/空载荷之外的错误交给上层处理）。
NSData * _Nullable P1PackAudioPacket(P1AudioPacket p, NSData *payload,
                                     NSError * _Nullable * _Nullable error);
// 解包：长度不足/超 1180、magic/version/codec 不符即失败；payload 可空载荷。
BOOL P1UnpackAudioPacket(NSData *datagram, P1AudioPacket *out,
                         NSData * _Nullable * _Nullable payload,
                         NSError * _Nullable * _Nullable error);

#pragma mark - 剪贴板（v2-draft，PROTOCOL.md §4.3）

// 文本消息帧 'CB'：8B 头 + UTF-8 载荷，单条 ≤8 MiB。
extern const uint16_t   P1ClipMessageMagic;        // 0x4342 'CB'
extern const uint8_t    P1ClipVersion;             // 1
extern const NSUInteger P1ClipMessageHeaderSize;   // 8
extern const NSUInteger P1ClipMaxMessageBytes;     // 8 MiB

// C2（rdp1-clip）是专用 datagram 连接：共享 listener 的 QUIC 参数无法按 ALPN
// 单独切到流模式，Network.framework 也不暴露同连接多流（实测流发送 EOPNOTSUPP），
// 故可靠传输改在应用层做：'K' 分片 datagram + 64-bit SACK 位图确认（D-31）。
extern const uint8_t    P1ClipChunkMagic;          // 0x4B 'K'
extern const uint8_t    P1ClipChunkVersion;        // 1
extern const NSUInteger P1ClipChunkHeaderSize;     // 10（DATA）
extern const NSUInteger P1ClipAckHeaderSize;       // 8（ACK）
extern const NSUInteger P1ClipChunkMaxPayload;     // 1024
extern const uint16_t   P1ClipMaxFragments;        // 8192（8 MiB / 1024）
extern const NSUInteger P1ClipMaxDatagramBytes;    // 1180

typedef NS_ENUM(uint8_t, P1ClipChunkType) {
    P1ClipChunkTypeData = 1,
    P1ClipChunkTypeAck = 2,
};

typedef NS_OPTIONS(uint8_t, P1ClipChunkFlags) {
    P1ClipChunkFlagFirst = 1 << 0,   // 消息首片（诊断用，接收端不依赖）
    P1ClipChunkFlagLast = 1 << 1,    // 消息末片
};

typedef struct {
    uint16_t transferID;
    uint16_t fragIndex;
    uint16_t fragCount;
    uint8_t  flags;
    NSData * _Nullable chunk;
} P1ClipDataChunk;

typedef struct {
    uint16_t transferID;
    // ackCount × u64 大端位图；bit (word*64+i) 置位 = fragIndex 已收。
    NSData * _Nullable sack;
} P1ClipAck;

NSData * _Nullable P1PackClipMessage(NSData *payload, NSError * _Nullable * _Nullable error);
BOOL P1UnpackClipMessage(NSData *frame, NSData * _Nullable * _Nullable payload,
                         NSError * _Nullable * _Nullable error);
NSData * _Nullable P1PackClipDataChunk(P1ClipDataChunk c, NSError * _Nullable * _Nullable error);
NSData * _Nullable P1PackClipAck(uint16_t transferID, NSData *sack,
                                 NSError * _Nullable * _Nullable error);
// 按 type 分派：DATA 填 outData，ACK 填 outAck（另一个不写）。
BOOL P1UnpackClipChunk(NSData *datagram, P1ClipDataChunk * _Nullable outData,
                       P1ClipAck * _Nullable outAck, NSError * _Nullable * _Nullable error);

// 把一帧编码数据切成若干分片，每片已带好 26 字节头并返回完整可发送的 NSData。
// 分片载荷上限 P1FrameMaxPayload，片段数上限 P1FrameMaxFragments。
NSArray<NSData *> * _Nullable P1FragmentPayload(NSData *payload,
                                                P1FrameHeader proto,
                                                NSError * _Nullable * _Nullable error);

// 重组完成、可按序解码的一帧。
@interface P1ReassembledFrame : NSObject
@property (nonatomic, readonly) uint32_t displayID;
@property (nonatomic, readonly) uint32_t frameSeq;
@property (nonatomic, readonly) BOOL keyframe;
@property (nonatomic, readonly) BOOL carriesParamSets;
@property (nonatomic, readonly) uint64_t capturedAtUs;
@property (nonatomic, readonly, copy) NSData *payload;
@end

// 定向补片回调：某帧停止推进、首次超期时把缺失分片下标交出。
//   missingIndices 为缺失片下标（升序，个数 ≤ maxRepairFragments）；
//   整帧一个分片都没收到时 fragCount=0 且 missingIndices 为空——表示按 frameSeq
//   请求整帧重发（发送端从分片缓存重发该帧全部分片）。
//   keyframe 表示该帧是否关键帧（整帧请求时未知，恒为 NO）。
//   回调在 acceptHeader 的调用线程上同步执行，实现方必须非阻塞（只做控制消息入队）。
typedef void (^P1MissingFragmentsHandler)(uint32_t frameSeq, uint16_t fragCount,
                                          NSIndexSet *missingIndices, BOOL keyframe);

// 分片重组 v3：按 displayID + frameSeq 位图累积，容忍乱序与重复；
// 一个帧自首片到达起超过 frameDeadlineMs 仍未收齐即判丢（其后帧一并作废），
// 置 needsKeyframe 并只接受关键帧重启。收齐的帧按 frameSeq 顺序交付。
// 实例按单屏工作（首次 acceptHeader 绑定 displayID，异屏分片直接忽略）；
// 多屏时每屏各建一个实例，不要复用同一个重组器跨 displayID。
//
// v4 增加定向补片：首次超期时先回调 onMissingFragments 并延长 repairGraceMs，
// 让发送端只重发缺失片；补片仍没到才按上面的规则判丢。
// v5 补上整帧丢失：nextSeq 零分片时同样先按 app 层语义请求整帧重发，再判丢。
@interface P1FrameReassembler : NSObject

// 交入一个分片（header 与 payload 已分开解析）。
// 返回本次可以按序交付的帧（通常 0 或 1 帧，积压解除时可能多帧）；从不超过 maxFramesInFlight。
- (NSArray<P1ReassembledFrame *> *)acceptHeader:(P1FrameHeader)header
                                        payload:(NSData *)payload
                                          error:(NSError * _Nullable * _Nullable)error;

// 显式时间版本，单测用来拨动帧期限。
- (NSArray<P1ReassembledFrame *> *)acceptHeader:(P1FrameHeader)header
                                        payload:(NSData *)payload
                                          nowMs:(double)nowMs
                                          error:(NSError * _Nullable * _Nullable)error;

@property (nonatomic) double frameDeadlineMs;      // 默认 120ms
// 停滞多久就发补片请求。要比 frameDeadlineMs 早，给补片留出往返时间；
// 提前请求的代价只是多一个可能白发的 NACK（重复分片本来就会被忽略）。
@property (nonatomic) double repairRequestMs;      // 默认 60ms
// 发出补片请求后的额外等待窗口；补片到齐即继续交付，否则到期判丢。
@property (nonatomic) double repairGraceMs;        // 默认 250ms
// 补片没到时的重问间隔与次数上限：重发的分片本身也可能再丢一次，
// 一次 NACK 石沉大海就整帧判死、退回 1.5s 的关键帧重建，代价太大。
@property (nonatomic) double repairRetryMs;        // 默认 120ms
@property (nonatomic) NSUInteger maxRepairAttempts; // 默认 3
// 单次补片请求的缺失片上限；超过说明缺口太大，直接走关键帧重建更划算。
@property (nonatomic) NSUInteger maxRepairFragments; // 默认 64
@property (nonatomic, copy, nullable) P1MissingFragmentsHandler onMissingFragments;
@property (nonatomic, readonly) NSUInteger repairRequests;   // 已发出的补片请求数
// 最近一次「补片请求发出 → 该帧收齐」的耗时；补片本身丢了不算采样。
@property (nonatomic, readonly) double lastRepairRttMs;
@property (nonatomic, readonly) NSUInteger repairRttSamples;
@property (nonatomic) NSUInteger maxFramesInFlight; // 默认 4，同时也是 seq 超前窗口
@property (nonatomic, readonly) BOOL needsKeyframe;        // 需要向 Host 请求关键帧
@property (nonatomic, readonly) NSUInteger droppedFrames;  // 已判定丢弃的整帧数
@property (nonatomic, readonly) NSUInteger droppedKeyframes;  // 其中关键帧（丢片导致收不齐）
@property (nonatomic, readonly) NSUInteger droppedPFrames;    // 其中 P 帧
// 最近 16 次丢帧的细节（seq/key/收到片数/缺失分片下标），用于区分
// 「WAN 随机丢片」与「发送突发把 QUIC 队列灌满」。
@property (nonatomic, readonly, copy) NSArray<NSString *> *recentDropDetails;
@property (nonatomic, readonly) NSUInteger fragmentsDiscarded; // 随之丢弃的分片数（含重复/迟到）
// fragmentsDiscarded 的去向：wipe=随判丢/关键帧重启作废，ahead=超前超出窗口，
// winFull=在飞槽位已满拒开新帧，stale=迟到/重复/等关键帧期间的非关键帧分片。
@property (nonatomic, readonly, copy) NSString *discardBreakdown;
// 诊断快照：nextSeq/在飞 partial 数/卡住帧的收片进度，定位「超前窗口整段拒收」用。
@property (nonatomic, readonly, copy) NSString *debugState;
@property (nonatomic, readonly) uint32_t lastCompletedSeq;
// 是否有关键帧仍在推进（最近 withinMs 内收到新分片）。接收端用它避免在
// 在途 IDR 还在增长时再请求一个新 IDR，否则连环 IDR 会互相打断。
- (BOOL)hasActiveKeyframeAtMs:(double)nowMs withinMs:(double)windowMs;
- (void)reset;

@end

NS_ASSUME_NONNULL_END
