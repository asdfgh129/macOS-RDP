//
//  M1StreamSession.m
//  VeilRD — RDPKit
//
//  从 M1-Skeleton/stream_probe.m 抽出的节点实现（第 4 轮），行为保持一致：
//  控制包优先、帧分片走独立队列、VT 会话预热由入口负责、A-02 时钟探针由客户端
//  进入 STREAMING 后定时发出。入口只装配采集/窗口/输入，不重复实现协议层。
//

#import "M1StreamSession.h"

#import <Cocoa/Cocoa.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <libproc.h>
#import <unistd.h>
#include <dlfcn.h>

#import "ProtocolCodec.h"
#import "M1DatagramSink.h"
#import "M1ControlLink.h"
#import "M1FrameReceiver.h"
#import "M1LivenessPolicy.h"

static const uint8_t kMagicControl = 0x43;   // 'C'  M1ControlLink
static const uint8_t kMagicFrame   = 0x4D;   // 'M'  P1FrameMagic 首字节
static const uint8_t kMagicCursor  = 0x50;   // 'P'  光标位置包（M4.1）

double M1StreamNowMs(void) {
    return [[NSDate date] timeIntervalSince1970] * 1000.0;
}

static BOOL M1SavePixelBufferPNG(CVPixelBufferRef pb, NSString *path) {
    if (!pb || path.length == 0) return NO;
    CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
    if (!ci) return NO;
    static CIContext *ctx = nil;
    if (!ctx) ctx = [CIContext contextWithOptions:nil];
    CGImageRef cg = [ctx createCGImage:ci fromRect:ci.extent];
    if (!cg) return NO;
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)url, (__bridge CFStringRef)@"public.png", 1, NULL);
    if (!dst) { CGImageRelease(cg); return NO; }
    CGImageDestinationAddImage(dst, cg, NULL);
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst);
    CGImageRelease(cg);
    return ok;
}

#pragma mark - 控制链路专用 sink

// 控制包插到传输队列最前，不与整帧分片一起排队。
// 补片请求晚到几百毫秒就等于没发——接收端早已按期限判丢。
@interface M1PriorityDatagramSink : NSObject <M1DatagramSink>
@property (nonatomic, strong) M1QuicTransport *transport;
+ (instancetype)sinkForTransport:(M1QuicTransport *)transport;
@end

@implementation M1PriorityDatagramSink
+ (instancetype)sinkForTransport:(M1QuicTransport *)transport {
    M1PriorityDatagramSink *s = [M1PriorityDatagramSink new];
    s.transport = transport;
    return s;
}
- (BOOL)sendDatagram:(NSData *)datagram error:(NSError **)error {
    return [self.transport sendPriorityDatagram:datagram error:error];
}
@end

#pragma mark - 光标形状采样（M4.1b）

// A-10 试验记录：CGSGetCursorData 等私有 SPI 在 Tahoe 26 是否保留待实测。
// 本版不链接 SPI，只用公开 NSCursor 内置表；这里仅探测符号存在性写进诊断。
static BOOL M1CursorSPIDataAvailable(void) {
    static BOOL available;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        available = dlsym(RTLD_DEFAULT, "CGSGetCursorData") != NULL;
    });
    return available;
}

// 内置形状表：热点必须与 M1FrameView 的绘制表一致（形状全局、热点按形状固定）。
// 只认同标准系统光标；应用自绘光标回退箭头（A-10 已知限制，比画错形状安全）。
static NSString *M1CurrentCursorBuiltinName(NSNumber **hotspotX, NSNumber **hotspotY) {
    static NSArray<NSDictionary *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 非 NSApplication 进程（host agent / 自检工具）里标准光标对象在 AppKit
        // 显式加载前全是 nil（2026-11-30 实测：arrow/IBeam 返回 nil，字典字面量崩溃）。
        if (NSApp == nil) NSApplicationLoad();
        NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
        void (^add)(NSString *, NSCursor *, NSInteger, NSInteger) =
            ^(NSString *name, NSCursor *cur, NSInteger hx, NSInteger hy) {
                if (!cur) return;   // 个别系统光标缺失：跳过，回退箭头
                [rows addObject:@{ @"name": name, @"cursor": cur,
                                   @"hotspotX": @(hx), @"hotspotY": @(hy) }];
            };
        add(@"arrow",    [NSCursor arrowCursor],            1,  1);
        add(@"ibeam",    [NSCursor IBeamCursor],            6,  11);
        add(@"hand",     [NSCursor pointingHandCursor],     10, 2);
        add(@"resize-h", [NSCursor resizeLeftRightCursor],  12, 6);
        add(@"resize-v", [NSCursor resizeUpDownCursor],     6,  12);
        table = rows;
    });
    NSCursor *cur = [NSCursor currentSystemCursor] ?: [NSCursor arrowCursor];
    NSData *tiff = cur.image.TIFFRepresentation;
    for (NSDictionary *row in table) {
        NSCursor *known = row[@"cursor"];
        NSData *kt = known.image.TIFFRepresentation;
        if (cur == known || (tiff && kt && [tiff isEqualToData:kt])) {
            if (hotspotX) *hotspotX = row[@"hotspotX"];
            if (hotspotY) *hotspotY = row[@"hotspotY"];
            return row[@"name"];
        }
    }
    if (hotspotX) *hotspotX = @1;
    if (hotspotY) *hotspotY = @1;
    return @"arrow";
}

#pragma mark - M1StreamNode

@interface M1StreamNode ()
// 控制消息交付专用串行队列。收包回调跑在传输线程上，直接交付会让会话处理
// （换屏建屏/写盘等，秒级）堵住 ACK 与心跳的收包，双方控制链路在 2s 重传
// 预算内误判失败（FR-07 实测：换屏 2.2s 后两端心跳同时消失、结果回包丢失）。
@property (nonatomic, strong) dispatch_queue_t controlDeliveryQueue;
@property (nonatomic, strong) dispatch_source_t livenessTimer;
// M4.1 光标上报（Host）：独立 100Hz 定时器，只在会话 STREAMING 且协商启用时开启。
@property (nonatomic, strong, nullable) dispatch_source_t cursorTimer;
@property (nonatomic, strong) dispatch_queue_t cursorQueue;
@property (nonatomic, strong, nullable) NSArray<NSNumber *> *cursorDisplayIDs;
@property (nonatomic, assign) uint32_t cursorSeq;
@property (nonatomic, assign) uint32_t cursorLastDisplayID;
@property (nonatomic, assign) double cursorLastPointX;
@property (nonatomic, assign) double cursorLastPointY;
@property (nonatomic, assign) BOOL cursorLastVisible;
@property (nonatomic, assign) BOOL cursorLastButton;
@property (nonatomic, assign) double cursorLastSentMs;
@property (nonatomic, assign) BOOL cursorPrimed;   // 首包无条件发送（含初始不可见）
// Client：最近应用的光标包 seq（会话内单调）；新一轮接入要清零（Host 每轮从 1 重发）。
@property (nonatomic, assign) uint32_t cursorLastSeq;
// M4.1b Host：形状采样跑主队列（AppKit 光标 API 只在主线程可靠），变化才发。
@property (nonatomic, strong, nullable) dispatch_source_t cursorShapeTimer;
@property (nonatomic, copy, nullable) NSString *cursorShapeSignature;
@property (nonatomic, assign) BOOL cursorSPIAvailable;   // A-10：CGSGetCursorData 是否存在
// M4.1b Client：形状缓存（shapeID 去重、≤32 项 FIFO），跨会话保留。
@property (nonatomic, strong) P1CursorShapeCache *cursorShapeCache;
// 一次接入只通知一次（bye 正常挥手与传输失败可能双双到达）。
@property (nonatomic, assign) BOOL sessionClosedNotified;
// 会话收尾时留存最后一轮控制面计数（link/channel 随即拆掉，不能再实时读）。
@property (nonatomic, strong, nullable) NSDictionary<NSString *, id> *lastControlDiagnostics;
// 本次 attach 绑定的入站连接。streamConn 在 didAcceptConnection 就被写成新连接，
// 收尾时必须按「本轮」引用取消，否则会把下一位客户端的连接一起收掉。
@property (nonatomic, strong, nullable) M1QuicTransport *sessionTransport;
// M4.2 Host：非主 ALPN 的入站子连接（rdp1-audio），按 ALPN 存。
@property (nonatomic, strong) NSMutableDictionary<NSString *, M1QuicTransport *> *auxConnections;
- (void)notifySessionClosedOnce;
- (void)detachSessionObjects;
@end

@implementation M1StreamNode

- (instancetype)init {
    if ((self = [super init])) {
        _identityPath = @".state/rdp-identity.p12";
        // NFR-07 E2：默认口令同样走 环境变量 → 钥匙串 → 开发默认 的解析链。
        _identityPass = M1ResolveIdentityPassphrase(nil, NULL);
        _alpn = @"rdp1";
        _readySem = dispatch_semaphore_create(0);
        _streamingSem = dispatch_semaphore_create(0);
        _controlDeliveryQueue = dispatch_queue_create("m1.stream.control-delivery",
                                                      DISPATCH_QUEUE_SERIAL);
        _fps = 20;
        _bitrateKbps = 12000;
        _controlArrivals = [NSMutableArray array];
        _cursorQueue = dispatch_queue_create("m1.stream.cursor", DISPATCH_QUEUE_SERIAL);
        _cursorShapeCache = [P1CursorShapeCache new];
        _cursorSPIAvailable = M1CursorSPIDataAvailable();
        _auxConnections = [NSMutableDictionary dictionary];
        _simState = 0x9E3779B97F4A7C15ull ^ (uint64_t)getpid();
    }
    return self;
}

- (void)dealloc {
    if (_livenessTimer) dispatch_source_cancel(_livenessTimer);
    if (_cursorTimer) dispatch_source_cancel(_cursorTimer);
}

// 控制面静默看门狗：对端每 1s 一条心跳，8s 一条都没到就说明控制面已死
// （链路重传耗尽 / 对端投递队列卡住），此时画面仍可能在流，不主动判死
// 就会一直「假在线」（2026-11-25 FR-07 实测：心跳消失 20s 无任何报错）。
- (void)startLivenessWatchdog {
    if (self.livenessTimer) return;
    // 诊断开关：长稳 soak 中控制交付队列会被显示事务独占，看门狗会误杀仍健康的
    // 会话（§5.50 D）。设为 1 时完全停用，会话成败改由每轮日志/JSON 判定。
    if (getenv("M1_DISABLE_LIVENESS_WATCHDOG")) {
        printf("  [%s] 控制面静默看门狗已禁用（M1_DISABLE_LIVENESS_WATCHDOG）\n",
               self.isHost ? "host" : "client");
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 self.controlDeliveryQueue);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 1000 * NSEC_PER_MSEC),
                              1000 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        M1StreamNode *s = weakSelf;
        if (!s) return;
        // 进入 STREAMING 后的建屏/守护进程握手窗口里，控制交付队列会被
        // dispatch_sync(displayTxQueue) 独占 8–10s；定时器本身也排在这条队列上，
        // 真正执行时「会话年龄」可能已超过固定宽限，但最后一条已交付控制消息
        // 仍落在启动窗口内。按最后一条消息的时刻判断，避免误杀（重跑 soak 实测）。
        double nowMs = M1StreamNowMs();
        if (!M1LivenessShouldAbort(s.streaming, nowMs, s.streamStartMs,
                                   s.lastControlArrivalMs, 8000)) return;
        double gapMs = nowMs - s.lastControlArrivalMs;
        fprintf(stderr, "  [%s] 控制面静默 %.1fs，判定控制链路失效\n",
                s.isHost ? "host" : "client", gapMs / 1000.0);
        fflush(stderr);
        [s stopLivenessWatchdog];
        if (!s.error) {
            s.error = [NSError errorWithDomain:@"M1StreamSession" code:5
                userInfo:@{NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"控制面静默 %.1fs", gapMs / 1000.0]}];
        }
        [s.session abortWithReason:@"control-timeout"];
        dispatch_semaphore_signal(s.streamingSem);
    });
    self.livenessTimer = t;
    dispatch_resume(t);
}

- (void)stopLivenessWatchdog {
    if (!self.livenessTimer) return;
    dispatch_source_cancel(self.livenessTimer);
    self.livenessTimer = nil;
}

- (void)notifySessionClosedOnce {
    // 先把本轮对象摘下来再异步通知：此刻还没有新一轮 attach，摘下来的都是
    // 已结束那一轮的引用，后续 attach 的新对象不会被误拆/误取消。
    M1ControlLink *link = nil;
    M1ControlSession *session = nil;
    M1ControlChannel *channel = nil;
    M1QuicTransport *conn = nil;
    @synchronized (self) {
        if (self.sessionClosedNotified) return;
        self.sessionClosedNotified = YES;
        self.lastControlDiagnostics = [self controlDiagnostics];
        link = self.link; self.link = nil;
        session = self.session; self.session = nil;
        channel = self.channel; self.channel = nil;
        conn = self.sessionTransport; self.sessionTransport = nil;
        if (self.streamConn == conn) self.streamConn = nil;
    }
    // 收尾跑在控制交付队列上：入口的 onSessionClosed 会把还屏/停管线排到
    // 显示事务队列；这里只做轻量拆解，不阻塞任何一条队列。
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.controlDeliveryQueue, ^{
        M1StreamNode *s = weakSelf;
        if (!s) return;
        link.delegate = nil;
        session.delegate = nil;
        channel.delegate = nil;
        (void)s;
        // 本轮连接已无用：取消后 listener 才能接下一轮（cancel 幂等）。
        [conn cancel];
        if (s.onSessionClosed) s.onSessionClosed();
    });
}

// 按引用拆掉当前一轮的控制对象（对已摘除的旧对象无影响）。
- (void)detachSessionObjects {
    M1ControlLink *link = self.link;
    M1ControlSession *session = self.session;
    M1ControlChannel *channel = self.channel;
    M1QuicTransport *conn = self.sessionTransport;
    self.link = nil;
    self.session = nil;
    self.channel = nil;
    self.sessionTransport = nil;
    if (self.streamConn == conn) self.streamConn = nil;
    link.delegate = nil;
    session.delegate = nil;
    channel.delegate = nil;
    [conn cancel];
    // 子连接随会话一起结束：不然下一轮音频会往上一轮的连接上发。
    NSArray<M1QuicTransport *> *aux = nil;
    @synchronized (self.auxConnections) {
        aux = self.auxConnections.allValues;
        [self.auxConnections removeAllObjects];
    }
    for (M1QuicTransport *auxConn in aux) [auxConn cancel];
}

// 时长到：host 主动结束仍在流的那一轮（客户端还在线）。
// 只能在 listener 仍被本轮占用时调用——否则新一轮可能已 attach。
- (void)endCurrentSession {
    [self stopLivenessWatchdog];
    [self stopCursorReporting];
    M1ControlSession *session = self.session;
    if (session && session.stateMachine.state != P1SessionStateClosed) {
        [session closeWithReason:@"session-end"];   // 正常挥手，客户端立刻知道结束
        [NSThread sleepForTimeInterval:0.2];        // 让 bye 真的出去再拆连接
    }
    [self detachSessionObjects];
    self.streaming = NO;
}

// 会话结束到下一次 attachSessionTo 之间复位一次性状态：
// 同一 agent 进程服务下一个客户端时，上一轮的 error/计时/控制到达记录不能带进来。
// 控制对象已由 notifySessionClosedOnce / endCurrentSession 拆掉，这里只复位标量。
- (void)prepareForNextSession {
    [self stopLivenessWatchdog];
    [self stopCursorReporting];
    // 长跑 host：空闲/睡眠会让临时钥匙串上锁，旧监听身份签名会阻塞。换库并重建监听。
    if (self.isHost && self.listener) {
        NSError *lerr = nil;
        if (![self.listener refreshListenerForNextSession:&lerr]) {
            NSLog(@"[host] 监听重建失败：%@", lerr.localizedDescription ?: @"unknown");
        }
    }
    self.streaming = NO;
    self.error = nil;
    self.handshakeMs = 0;
    self.streamStartMs = 0;
    self.lastControlArrivalMs = 0;
    self.cursorLastSeq = 0;
    self.cursorShapeSignature = nil;
    @synchronized (self.controlArrivals) { [self.controlArrivals removeAllObjects]; }
}

#pragma mark 启动

- (BOOL)startAsHostOnPort:(uint16_t)port error:(NSError **)error {
    self.isHost = YES;
    NSArray<NSString *> *alpns = self.hostALPNs.count > 0 ? self.hostALPNs : @[ self.alpn ];
    M1QuicTransport *t = [[M1QuicTransport alloc] initAsListenerOnPort:port
                                                                alpns:alpns
                                                        identityPath:self.identityPath
                                                        identityPass:self.identityPass
                                                          verifyPeer:NO];
    t.delegate = self;
    self.listener = t;
    [t start];
    if (dispatch_semaphore_wait(self.readySem,
            dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC)) != 0) {
        if (error) *error = [NSError errorWithDomain:@"M1StreamSession" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"listener 未在 8s 内 ready"}];
        return NO;
    }
    if (self.error) { if (error) *error = self.error; return NO; }
    self.port = t.listenPort;
    return YES;
}

- (BOOL)startAsClientTo:(NSString *)host port:(uint16_t)port
                timeout:(uint32_t)timeoutMs error:(NSError **)error {
    self.isHost = NO;
    self.host = host;
    self.port = port;
    M1QuicTransport *t = [[M1QuicTransport alloc] initAsClientToHost:host
                                                                port:port
                                                                alpn:self.alpn
                                                        identityPath:self.identityPath
                                                        identityPass:self.identityPass
                                                          verifyPeer:YES];
    t.expectedPeerFingerprint = self.expectedFingerprint;
    t.delegate = self;
    self.streamConn = t;
    double t0 = M1StreamNowMs();
    [t start];
    if (![t waitUntilReadyTimeoutMs:timeoutMs]) {
        NSString *detail = t.failError.localizedDescription;
        if (detail.length == 0) {
            detail = [NSString stringWithFormat:@"握手未在 %ums 内完成", timeoutMs];
        }
        *error = [NSError errorWithDomain:@"M1StreamSession" code:2
            userInfo:@{NSLocalizedDescriptionKey: detail}];
        return NO;
    }
    self.handshakeMs = M1StreamNowMs() - t0;
    if (self.error) { if (error) *error = self.error; return NO; }
    return YES;
}

- (BOOL)reconnectAsClientTo:(NSString *)host port:(uint16_t)port
                    timeout:(uint32_t)timeoutMs error:(NSError **)error {
    self.isHost = NO;
    self.host = host;
    self.port = port;
    // 上一轮已结束：对象可能已被 notifySessionClosedOnce 摘掉，这里再按引用清一次
    // （幂等），并取消旧连接，避免 listener 侧继续认为旧会话占用。
    [self detachSessionObjects];
    [self stopLivenessWatchdog];
    while (dispatch_semaphore_wait(self.streamingSem, DISPATCH_TIME_NOW) == 0) {}
    self.streaming = NO;
    self.error = nil;
    self.handshakeMs = 0;
    self.streamStartMs = 0;
    self.lastControlArrivalMs = 0;
    @synchronized (self.controlArrivals) { [self.controlArrivals removeAllObjects]; }
    self.sessionClosedNotified = NO;
    self.cursorLastSeq = 0;
    self.cursorShapeSignature = nil;

    M1QuicTransport *t = [[M1QuicTransport alloc] initAsClientToHost:host
                                                                port:port
                                                                alpn:self.alpn
                                                        identityPath:self.identityPath
                                                        identityPass:self.identityPass
                                                          verifyPeer:YES];
    t.expectedPeerFingerprint = self.expectedFingerprint;
    t.delegate = self;
    self.streamConn = t;
    double t0 = M1StreamNowMs();
    [t start];
    if (![t waitUntilReadyTimeoutMs:timeoutMs]) {
        [t cancel];
        if (error) *error = [NSError errorWithDomain:@"M1StreamSession" code:2
            userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"重连握手未在 %ums 内完成", timeoutMs]}];
        return NO;
    }
    self.handshakeMs = M1StreamNowMs() - t0;
    if (self.error) { if (error) *error = self.error; return NO; }
    return YES;
}

- (void)attachSessionTo:(M1QuicTransport *)conn {
    // 新一轮接入：先把上一轮可能残留的控制对象按引用拆掉，再复位一次性状态。
    [self detachSessionObjects];
    [self stopLivenessWatchdog];
    self.streaming = NO;
    self.error = nil;
    self.handshakeMs = 0;
    self.streamStartMs = 0;
    self.lastControlArrivalMs = 0;
    @synchronized (self.controlArrivals) { [self.controlArrivals removeAllObjects]; }
    self.cursorLastSeq = 0;
    self.cursorShapeSignature = nil;

    self.streamConn = conn;
    self.sessionTransport = conn;
    self.link = [[M1ControlLink alloc] initWithSink:[M1PriorityDatagramSink sinkForTransport:conn]];
    {
        // 慢速建屏（如 13 独占 mode-commit）期间控制 ACK 可能延迟，
        // 放宽重传窗口避免误判丢包。默认 250ms × 20。
        const char *retryMs = getenv("M1_CTRL_RETRY_MS");
        if (retryMs && atoi(retryMs) > 0) self.link.retryIntervalMs = (uint32_t)atoi(retryMs);
        const char *maxTries = getenv("M1_CTRL_MAX_ATTEMPTS");
        if (maxTries && atoi(maxTries) > 0) self.link.maxAttempts = (NSUInteger)atoi(maxTries);
    }
    self.link.delegate = self;
    self.channel = [[M1ControlChannel alloc] initWithSink:self.link];

    M1ControlSessionConfig *cfg = [M1ControlSessionConfig new];
    cfg.role = self.isHost ? M1ControlRoleHost : M1ControlRoleClient;
    cfg.hostName = self.isHost ? @"veild-host" : @"veild-client";
    cfg.localFingerprint = self.localFingerprint;
    cfg.expectedPeerFingerprint = self.expectedFingerprint;
    cfg.fps = self.fps;
    cfg.bitrateKbps = self.bitrateKbps;
    cfg.specs = self.requestedSpecs ?: @[ @{ @"w": @1920, @"h": @1080,
                                             @"hidpi": @NO, @"refresh": @60 } ];
    cfg.features = self.features ?: @[];
    cfg.heartbeatIntervalMs = 1000;
    self.session = [[M1ControlSession alloc] initWithChannel:self.channel config:cfg];
    self.session.delegate = self;
    self.sessionClosedNotified = NO;
    [self.session begin];
}

- (BOOL)waitForStreamingTimeoutMs:(uint32_t)timeoutMs {
    // timeoutMs == 0 → 无限等待，直到对端接入（自动化联调时 host 常无人值守）。
    if (timeoutMs == 0) {
        for (;;) {
            if (dispatch_semaphore_wait(self.streamingSem,
                    dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0) {
                if (self.streaming && self.error == nil) return YES;
                if (self.error) {
                    printf("  [%s] 本次尝试失败：%s（交上层清理后继续等待重试）\n",
                           self.isHost ? "host" : "client",
                           self.error.localizedDescription.UTF8String ?: "unknown");
                    if (self.onAttemptFailed) self.onAttemptFailed();
                    fflush(stdout);
                    // 关键：不能在内部吞掉错误无限循环。返回 NO 让 AgentRunServe 的
                    // 失败分支执行 prepareForNextSession / failedAttempts / 熔断，
                    // 否则 5 次熔断永远不触发，失败连接对象也没有机会被清理。
                    return NO;
                }
                continue;
            }
            printf("  [%s] 仍在等待对端…（--wait-ms 0 = 无限等待，Ctrl-C 结束）\n",
                   self.isHost ? "host" : "client");
            fflush(stdout);
        }
    }
    if (dispatch_semaphore_wait(self.streamingSem,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutMs * NSEC_PER_MSEC)) != 0) {
        return NO;
    }
    return self.streaming && self.error == nil;
}

#pragma mark M1DatagramSink（帧管线出口）

- (double)simRandom {
    uint64_t x = self.simState;
    x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
    self.simState = x;
    return (double)((x * 0x2545F4914F6CDD1Dull) >> 11) / 9007199254740992.0;
}

- (BOOL)sendDatagram:(NSData *)datagram error:(NSError **)error {
    M1QuicTransport *conn = self.streamConn;
    if (!conn) {
        if (error) *error = [NSError errorWithDomain:@"M1StreamSession" code:3
            userInfo:@{NSLocalizedDescriptionKey: @"连接未就绪"}];
        return NO;
    }
    if (self.isHost && (self.simLossPct > 0 || self.simReorderPct > 0)) {
        if (self.simLossPct > 0 && [self simRandom] * 100.0 < self.simLossPct) {
            self.simFragmentsDropped += 1;
            return YES;
        }
        if (self.simReorderPct > 0) {
            if (self.simHeld) {
                NSData *held = self.simHeld;
                self.simHeld = nil;
                self.simReordered += 1;
                if (![conn sendDatagram:datagram error:error]) return NO;
                return [conn sendDatagram:held error:error];
            }
            if ([self simRandom] * 100.0 < self.simReorderPct) {
                self.simHeld = datagram;
                return YES;
            }
        }
    }
    return [conn sendDatagram:datagram error:error];
}

- (void)flushSimulatedHeld {
    if (!self.simHeld) return;
    NSData *held = self.simHeld;
    self.simHeld = nil;
    if (self.streamConn) [self.streamConn sendDatagram:held error:NULL];
}

#pragma mark 光标上报（M4.1，FR-10）

- (BOOL)startCursorReportingForDisplayIDs:(NSArray<NSNumber *> *)displayIDs {
    if (!self.isHost) return NO;
    M1ControlSession *sess = self.session;
    if (!sess || sess.stateMachine.state != P1SessionStateStreaming) return NO;
    NSArray<NSString *> *enabled = sess.enabledFeatures ?: @[];
    if (![enabled containsObject:M1FeatureCursor]) {
        printf("  [光标] 本会话未启用 cursor，不上报位置\n");
        return NO;
    }
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    for (NSNumber *n in displayIDs) {
        if ([n isKindOfClass:[NSNumber class]] && n.unsignedIntValue != 0) [ids addObject:n];
    }
    if (ids.count == 0) return NO;
    [self stopCursorReporting];
    self.cursorDisplayIDs = ids;
    self.cursorSeq = 0;
    self.cursorLastDisplayID = 0;
    self.cursorLastVisible = NO;
    self.cursorLastButton = NO;
    self.cursorLastSentMs = 0;
    self.cursorPrimed = NO;
    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.cursorQueue);
    self.cursorTimer = t;
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0),
                              10ull * NSEC_PER_MSEC, 2ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{ [weakSelf cursorReportTick]; });
    dispatch_resume(t);
    [self startCursorShapeSampling];
    printf("  [光标] 开始上报 %lu 块屏（100Hz 轮询 / 0.5pt 阈值 / 200ms 保活）\n",
           (unsigned long)ids.count);
    return YES;
}

- (void)stopCursorReporting {
    dispatch_source_t t = self.cursorTimer;
    if (t) {
        self.cursorTimer = nil;
        self.cursorDisplayIDs = nil;
        dispatch_source_cancel(t);
    }
    dispatch_source_t st = self.cursorShapeTimer;
    if (st) {
        self.cursorShapeTimer = nil;
        self.cursorShapeSignature = nil;
        dispatch_source_cancel(st);
    }
}

// 形状低频（4Hz）可靠同步：主队列上比对当前系统光标与内置表，变化才发一条。
- (void)startCursorShapeSampling {
    if (self.cursorShapeTimer) return;
    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 dispatch_get_main_queue());
    self.cursorShapeTimer = t;
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0),
                              250ull * NSEC_PER_MSEC, 50ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{ [weakSelf cursorShapeTick]; });
    dispatch_resume(t);
}

- (void)cursorShapeTick {
    if (!self.isHost || !self.streaming) { [self stopCursorReporting]; return; }
    M1ControlSession *sess = self.session;
    if (!sess || sess.stateMachine.state != P1SessionStateStreaming) {
        [self stopCursorReporting];
        return;
    }
    NSNumber *hx = nil, *hy = nil;
    NSString *name = M1CurrentCursorBuiltinName(&hx, &hy);
    if (name.length == 0) return;
    NSString *sig = [NSString stringWithFormat:@"%@:%@x%@", name, hx, hy];
    if ([sig isEqualToString:self.cursorShapeSignature]) return;
    NSDictionary *shape = @{
        @"shapeID": [@"builtin-" stringByAppendingString:name],
        @"hotspotX": hx,
        @"hotspotY": hy,
        @"builtin": name,
    };
    NSError *err = nil;
    if ([sess sendCursorShape:shape error:&err]) {
        self.cursorShapeSignature = sig;
    }
}

// 与 M1InputInjector 同一坐标约定：CGEvent 位置与 CGDisplayBounds 都在全局 Quartz
// 显示空间（原点在主屏左上），归一化后即为协议用的 [0,1]，不要再翻 y。
- (void)cursorReportTick {
    if (!self.isHost || !self.streaming) { [self stopCursorReporting]; return; }
    M1ControlSession *sess = self.session;
    if (!sess || sess.stateMachine.state != P1SessionStateStreaming) {
        [self stopCursorReporting];
        return;
    }
    NSArray<NSNumber *> *ids = self.cursorDisplayIDs;
    if (ids.count == 0) return;

    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return;
    CGPoint p = CGEventGetLocation(ev);
    CFRelease(ev);
    BOOL button = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState,
                                           kCGMouseButtonLeft);

    uint32_t did = 0;
    CGRect bounds = CGRectZero;
    for (NSNumber *n in ids) {
        CGRect b = CGDisplayBounds((CGDirectDisplayID)n.unsignedIntValue);
        if (!CGRectIsEmpty(b) && CGRectContainsPoint(b, p)) {
            did = n.unsignedIntValue;
            bounds = b;
            break;
        }
    }
    BOOL visible = did != 0;
    double nx = 0, ny = 0;
    if (visible && bounds.size.width > 0 && bounds.size.height > 0) {
        nx = (p.x - bounds.origin.x) / bounds.size.width;
        ny = (p.y - bounds.origin.y) / bounds.size.height;
        nx = nx < 0 ? 0 : (nx > 1 ? 1 : nx);
        ny = ny < 0 ? 0 : (ny > 1 ? 1 : ny);
    }

    double now = M1StreamNowMs();
    BOOL stateChanged = visible != self.cursorLastVisible ||
                        button != self.cursorLastButton ||
                        did != self.cursorLastDisplayID;
    BOOL moved = visible && (fabs(p.x - self.cursorLastPointX) >= 0.5 ||
                             fabs(p.y - self.cursorLastPointY) >= 0.5);
    // 静止时 200ms 保活：客户端按「250ms 内有包」维持叠加层并隐藏本机指针，
    // 主机光标不动不等于光标消失。
    BOOL keepalive = visible && (now - self.cursorLastSentMs >= 200.0);
    if (!stateChanged && !moved && !keepalive && self.cursorPrimed) return;

    P1CursorPacket pkt = {0};
    pkt.flags = (visible ? P1CursorFlagVisible : 0) |
                (button ? P1CursorFlagButtonDown : 0);
    pkt.displayID = did;
    pkt.x = P1CursorCoordinateToWire(nx);
    pkt.y = P1CursorCoordinateToWire(ny);
    pkt.seq = self.cursorSeq + 1;
    pkt.capturedAtUs = (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000000.0);
    // 光标包走优先队列（与心跳同路）：排在整帧分片后面时，视频突发会让
    // 光标明显滞后（A-14）。100Hz × 24B 对带宽的影响可忽略。
    NSError *err = nil;
    M1QuicTransport *conn = self.streamConn;
    if (conn && [conn sendPriorityDatagram:P1PackCursorPacket(pkt) error:&err]) {
        self.cursorSeq = pkt.seq;
        self.cursorPacketsSent += 1;
        self.cursorPrimed = YES;
    } else {
        self.cursorSendFailures += 1;
    }
    self.cursorLastDisplayID = did;
    self.cursorLastVisible = visible;
    self.cursorLastButton = button;
    self.cursorLastPointX = p.x;
    self.cursorLastPointY = p.y;
    self.cursorLastSentMs = now;
}

- (void)onCursorDatagram:(NSData *)datagram { (void)datagram; }

#pragma mark 传输回调

- (void)quicTransportDidBecomeReady:(M1QuicTransport *)transport {
    if (transport == self.listener) {
        dispatch_semaphore_signal(self.readySem);
        return;
    }
    // 子连接（音频等）ready 不参与会话 attach，也不叫醒握手等待者。
    if (transport.negotiatedALPN.length > 0 &&
        ![transport.negotiatedALPN isEqualToString:self.alpn]) {
        return;
    }
    if (transport != self.streamConn) {
        dispatch_semaphore_signal(self.readySem);
    }
    // 就地 attach：控制面握手不能被上一轮的显示收尾（秒级）挡住。
    // 上一轮的对象在 notifySessionClosedOnce 里已同步摘除，这里拆不到新会话；
    // 显示事务的互斥交给入口的显示事务队列（displayProvider 里串行）。
    [self attachSessionTo:transport];
}

- (void)quicTransport:(M1QuicTransport *)transport
   didAcceptConnection:(M1QuicTransport *)connection
                  alpn:(NSString *)alpn {
    if (![alpn isEqualToString:self.alpn]) {
        @synchronized (self.auxConnections) {
            self.auxConnections[alpn] = connection;
        }
        printf("  [host] 子连接 alpn=%s ready from %s\n", alpn.UTF8String,
               connection.peerDescription.UTF8String ?: "?");
        fflush(stdout);
        if (self.onAuxConnection) self.onAuxConnection(alpn, connection);
        return;
    }
    if (self.streamConn != connection) self.streamConn = connection;
    const char *peer = connection.peerDescription.UTF8String;
    printf("  [host] 已接受连接%s%s（alpn=%s）\n", peer ? " from " : "", peer ?: "",
           alpn.UTF8String);
    fflush(stdout);
}

- (nullable M1QuicTransport *)hostConnectionForALPN:(NSString *)alpn {
    @synchronized (self.auxConnections) {
        return self.auxConnections[alpn];
    }
}

- (nullable M1QuicTransport *)makeClientAuxTransportWithALPN:(NSString *)alpn {
    if (self.isHost || self.host.length == 0 || self.port == 0) return nil;
    M1QuicTransport *t = [[M1QuicTransport alloc] initAsClientToHost:self.host
                                                                port:self.port
                                                                alpn:alpn
                                                        identityPath:self.identityPath
                                                        identityPass:self.identityPass
                                                          verifyPeer:YES];
    t.expectedPeerFingerprint = self.expectedFingerprint;
    return t;
}

- (void)quicTransport:(M1QuicTransport *)transport didFailWithError:(NSError *)error {
    // 子连接失败只影响该子通道，不记到会话头上（D-26：失败降级不掀会话）。
    if (transport != self.listener && transport != self.streamConn) {
        NSString *key = transport.negotiatedALPN;
        BOOL wasAux = NO;
        if (key) {
            @synchronized (self.auxConnections) {
                if (self.auxConnections[key] == transport) {
                    [self.auxConnections removeObjectForKey:key];
                    wasAux = YES;
                }
            }
        }
        if (wasAux) {
            printf("  [host] 子连接 alpn=%s 断开\n", key.UTF8String);
            fflush(stdout);
            if (self.onAuxConnectionClosed) self.onAuxConnectionClosed(key);
        }
        return;
    }
    if (!self.error) self.error = error;
    // 会话中途传输断掉（客户端来不及挥手）：也按会话结束通知一次，
    // 否则 host 只能干等到 --duration-ms 才清理旧管线。
    if (self.streaming) {
        self.streaming = NO;
        [self notifySessionClosedOnce];
    } else if (transport == self.streamConn && transport != self.listener) {
        // 握手/接入失败的连接只挂在 streamConn 上。不清掉它，下一轮失败时
        // 旧 nw_connection 既不 cancel 也不释放，socket 会一条条累积。
        self.streamConn = nil;
        [transport cancel];
    }
    dispatch_semaphore_signal(self.readySem);
    dispatch_semaphore_signal(self.streamingSem);
}

- (void)quicTransport:(M1QuicTransport *)transport didReceiveDatagram:(NSData *)datagram {
    if (datagram.length == 0) return;
    // 子连接的数据不归会话层管（音频是 Host→Client 单向下行，客户端上行的包不计入 C0 分流）。
    if (transport != self.listener && transport != self.streamConn) {
        NSString *key = transport.negotiatedALPN;
        if (key.length > 0 && self.onAuxDatagram) {
            self.onAuxDatagram(key, transport, datagram);
            return;
        }
        self.unroutedDatagrams += 1;
        return;
    }
    uint8_t magic = ((const uint8_t *)datagram.bytes)[0];
    if (magic == kMagicControl) {
        self.controlDatagrams += 1;
        [self.link feedDatagram:datagram];
        return;
    }
    if (magic == kMagicFrame) {
        self.frameDatagrams += 1;
        [self onFrameDatagram:datagram];
        return;
    }
    if (magic == kMagicCursor) {
        self.cursorDatagrams += 1;
        [self onCursorDatagram:datagram];
        return;
    }
    self.unroutedDatagrams += 1;
}

- (void)onFrameDatagram:(NSData *)datagram { (void)datagram; }

- (void)controlLink:(M1ControlLink *)link didDeliverMessage:(NSData *)message {
    double now = M1StreamNowMs();
    if (self.streaming && self.lastControlArrivalMs > 0) {
        double gap = now - self.lastControlArrivalMs;
        if (gap > self.maxControlGapMs) {
            self.maxControlGapMs = gap;
            self.maxGapAtOffsetMs = self.streamStartMs > 0 ? now - self.streamStartMs : 0;
        }
    }
    self.lastControlArrivalMs = now;
    @synchronized (self.controlArrivals) {
        if (self.streamStartMs > 0 && self.controlArrivals.count < 256) {
            [self.controlArrivals addObject:@(round(now - self.streamStartMs))];
        }
    }
    // 交付切到专用串行队列（见 controlDeliveryQueue 注释）；link 端已先回 ACK。
    NSData *msg = message;
    dispatch_async(self.controlDeliveryQueue, ^{
        [self.channel feedBytes:msg];
    });
}

- (void)controlLink:(M1ControlLink *)link didFailWithError:(NSError *)error {
    // 对端已挥手后的残余重传耗尽属正常收尾，不当故障报。
    if (self.session.stateMachine.state != P1SessionStateClosed) {
        fprintf(stderr, "  [%s] 控制链路失败: %s\n", self.isHost ? "host" : "client",
                error.localizedDescription.UTF8String);
        fflush(stderr);
        if (!self.error) self.error = error;
    }
    [self stopLivenessWatchdog];
    // 重传耗尽即本轮控制面已死：不仅记错误，还要把会话收口（本地转 Closed），
    // 否则会话停在 Streaming 假在线，客户端不会触发重连（FR-08 对称断路实测）。
    M1ControlSession *sess = self.session;
    if (sess && sess.stateMachine.state != P1SessionStateClosed) {
        [sess abortWithReason:@"control-link-failed"];
    }
    dispatch_semaphore_signal(self.streamingSem);
}

- (NSDictionary<NSString *, id> *)controlDiagnostics {
    M1ControlLink *link = self.link;
    if (!link) return self.lastControlDiagnostics ?: @{};
    NSMutableDictionary *d = [[link diagnostics] mutableCopy];
    d[@"dgramControl"] = @(self.controlDatagrams);
    d[@"dgramFrame"] = @(self.frameDatagrams);
    d[@"dgramCursor"] = @(self.cursorDatagrams);
    d[@"dgramUnrouted"] = @(self.unroutedDatagrams);
    d[@"cursorRejected"] = @(self.cursorRejected);
    d[@"cursorStale"] = @(self.cursorStale);
    d[@"cursorSent"] = @(self.cursorPacketsSent);
    d[@"cursorSendFailures"] = @(self.cursorSendFailures);
    d[@"cursorShapesSent"] = @(self.session.cursorShapesSent);
    d[@"cursorShapesReceived"] = @(self.session.cursorShapesReceived);
    d[@"cursorShapesRejected"] = @(self.session.cursorShapesRejected);
    d[@"cursorShapeCached"] = @(self.cursorShapeCache.count);
    d[@"cursorShapeEvicted"] = @(self.cursorShapeCache.evictions);
    d[@"cursorSPI"] = @(self.cursorSPIAvailable);
    M1ControlChannel *ch = self.channel;
    d[@"chanSent"] = @(ch.sentCount);
    d[@"chanReceived"] = @(ch.receivedCount);
    d[@"chanErrors"] = @(ch.protocolErrors);
    return d;
}

#pragma mark 会话回调

- (void)controlSession:(M1ControlSession *)session didChangeState:(P1SessionState)state {
    printf("  [%s] %s\n", self.isHost ? "host" : "client", P1SessionStateName(state).UTF8String);
    if (state == P1SessionStateClosed) {
        // 对端挥手后控制通道不再有消息。继续记账会把「客户端断开 → 本端
        // --duration 结束」的空窗算成心跳被挤（§5.36 r2 host 15.1 s 即此）。
        self.streaming = NO;
        self.lastControlArrivalMs = 0;
        [self stopLivenessWatchdog];
        [self stopCursorReporting];
        [self notifySessionClosedOnce];
    }
}

- (void)controlSessionDidReachStreaming:(M1ControlSession *)session {
    self.streaming = YES;
    // 建屏/守护进程握手期间最后一包控制消息可能在 STREAMING 前十几秒就到，
    // 首包心跳会把它算成一次巨大间隔（§5.36 r3 host 18.1 s 即此）。进入
    // STREAMING 时清零，首个心跳只播种、不记账。
    self.lastControlArrivalMs = 0;
    if (self.streamStartMs == 0) self.streamStartMs = M1StreamNowMs();
    dispatch_semaphore_signal(self.streamingSem);
    [self startLivenessWatchdog];

    // A-02：进入 STREAMING 后打 8 个时钟同步探针（200ms 起步、150ms 间隔）。
    // 取 RTT 最小的样本，避免控制队列排队时间被误算成时钟差。
    if (!self.isHost) {
        for (int i = 0; i < 8; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(200 + i * 150) * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                if (session.stateMachine.state == P1SessionStateStreaming) {
                    [session requestTimeSyncWithError:NULL];
                }
            });
        }
    }
}

- (void)controlSession:(M1ControlSession *)session didFailWithError:(NSError *)error {
    // 主动挥手后的 bye 发送失败等收尾错误不算会话故障。
    if (self.session.stateMachine.state != P1SessionStateClosed) {
        fprintf(stderr, "  [%s] 控制会话失败: %s\n", self.isHost ? "host" : "client",
                error.localizedDescription.UTF8String);
        fflush(stderr);
        if (!self.error) self.error = error;
    }
    [self stopLivenessWatchdog];
    dispatch_semaphore_signal(self.streamingSem);
}

- (void)controlSession:(M1ControlSession *)session didReceiveInputEvent:(NSDictionary *)event {
    if (self.onInputEvent) self.onInputEvent(event);
}

- (void)controlSession:(M1ControlSession *)session didReceiveCursorShape:(NSDictionary *)shape {
    if (session != self.session) return;
    [self.cursorShapeCache storeShape:shape];
    if (self.onCursorShape) self.onCursorShape(shape);
}

- (void)controlSession:(M1ControlSession *)session
    didRequestKeyframeForDisplay:(uint32_t)displayID {
    if (self.onKeyframeRequest) self.onKeyframeRequest(displayID);
}

- (void)controlSession:(M1ControlSession *)session
 didRequestFragmentsForDisplay:(uint32_t)displayID
             frameSeq:(uint32_t)frameSeq
             fragCount:(uint16_t)fragCount
               indices:(NSIndexSet *)indices {
    if (self.onFrameNack) self.onFrameNack(displayID, frameSeq, fragCount, indices);
}

- (NSArray<NSDictionary *> *)controlSession:(M1ControlSession *)session
                 prepareDisplaysForSessionStart:(NSDictionary *)message
                                       error:(NSError **)error {
    if (!self.displayProvider) return @[];
    return self.displayProvider(message, error);
}

- (NSArray<NSDictionary *> *)controlSession:(M1ControlSession *)session
                    applySessionUpdateSpecs:(NSArray<NSDictionary *> *)specs
                                     error:(NSError **)error {
    if (!self.onSessionUpdateSpecs) return nil;
    return self.onSessionUpdateSpecs(specs, error);
}

- (void)controlSession:(M1ControlSession *)session
 didCompleteSessionUpdate:(int64_t)updateID
                     ok:(BOOL)ok
               displays:(NSArray<NSDictionary *> *)displays
            errorDetail:(NSString *)detail {
    if (self.onSessionUpdateResult) {
        self.onSessionUpdateResult(updateID, ok, displays, detail);
    }
}

- (int64_t)requestSessionUpdateWithSpecs:(NSArray<NSDictionary *> *)specs
                                   error:(NSError **)error {
    if (!self.session) {
        if (error) *error = [NSError errorWithDomain:@"M1StreamSession" code:1
            userInfo:@{ NSLocalizedDescriptionKey: @"会话未建立" }];
        return 0;
    }
    return [self.session requestSessionUpdateWithSpecs:specs error:error];
}

- (NSArray<NSString *> *)stateLog { return self.session ? self.session.stateLog : @[]; }

- (void)shutdown {
    [self stopLivenessWatchdog];
    [self stopCursorReporting];
    [self.session closeWithReason:@"session-done"];
    [NSThread sleepForTimeInterval:0.25];   // 让 bye 真的出去
    [self.streamConn cancel];
    [self.listener cancel];
}

@end

#pragma mark - M1StreamClientNode

@implementation M1StreamClientNode {
    // displayID → 串行帧队列。每屏独立解码，互不阻塞（首帧建 VT 会话可达 1s）。
    NSMutableDictionary<NSNumber *, dispatch_queue_t> *_frameQueues;
    // 出现第二块屏后 PNG 文件名带 displayID，避免不同屏的同序号帧互相覆盖。
    BOOL _multiDisplay;
}

- (instancetype)init {
    if ((self = [super init])) {
        _savedPaths = [NSMutableArray array];
        _receivers = [NSMutableDictionary dictionary];
        _frameQueues = [NSMutableDictionary dictionary];
        _saveFrames = 5;
        _saveQueue = dispatch_queue_create("m1.stream.png", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (M1FrameReceiver *)receiverForDisplayID:(uint32_t)displayID {
    @synchronized (self) { return self.receivers[@(displayID)]; }
}

- (NSArray<NSNumber *> *)receiverDisplayIDs {
    @synchronized (self) {
        return [self.receivers.allKeys sortedArrayUsingSelector:@selector(compare:)];
    }
}

- (dispatch_queue_t)frameQueueForDisplayID:(uint32_t)displayID {
    NSNumber *key = @(displayID);
    @synchronized (self) {
        dispatch_queue_t q = _frameQueues[key];
        if (!q) {
            q = dispatch_queue_create("m1.stream.frames", DISPATCH_QUEUE_SERIAL);
            _frameQueues[key] = q;
        }
        return q;
    }
}

// 懒建：第一片到达才知道帧头 displayID。创建后立即登记，后续分片复用同一解码器。
- (M1FrameReceiver *)ensureReceiverForDisplayID:(uint32_t)displayID {
    M1FrameReceiver *rx = nil;
    @synchronized (self) {
        rx = self.receivers[@(displayID)];
        if (rx) return rx;
    }

    __weak typeof(self) weakSelf = self;
    rx = [[M1FrameReceiver alloc]
        initWithOnFrame:^(CVPixelBufferRef pb, uint32_t frameSeq, uint64_t capturedAtUs) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            double now = M1StreamNowMs();
            BOOL multi;
            @synchronized (self) {
                if (self.firstFrameMs == 0) self.firstFrameMs = now;
                self.lastFrameMs = now;
                self.decodedWidth = (int32_t)CVPixelBufferGetWidth(pb);
                self.decodedHeight = (int32_t)CVPixelBufferGetHeight(pb);
                multi = self->_multiDisplay;
            }
            // A-02 跨机：帧头的 capturedAtUs 是 host epoch，结算前换算到本机钟，
            // 否则直方图（不减钟差）会把跨机样本整批丢弃或算错。
            uint64_t adjustedUs = capturedAtUs;
            M1ControlSession *ctrl = self.session;
            if (capturedAtUs > 0 && ctrl && ctrl.role == M1ControlRoleClient &&
                ctrl.hasClockOffset) {
                int64_t off = ctrl.clockOffsetUs;   // host epoch − client epoch
                uint64_t conv = (uint64_t)((int64_t)capturedAtUs - off);
                if (conv > 0) adjustedUs = conv;
            }
            if (self.onPixelBuffer) self.onPixelBuffer(displayID, pb, frameSeq, adjustedUs);

            // PNG 编码离开接收/解码线程：实测 6 张同步 PNG 让心跳断了 4.5s。
            BOOL reserve = NO;
            if (self.outdir.length > 0) {
                @synchronized (self) {
                    if (self.reservedSaves < self.saveFrames) {
                        self.reservedSaves += 1;
                        reserve = YES;
                    }
                }
            }
            if (reserve) {
                CVPixelBufferRef held = CVPixelBufferRetain(pb);
                NSString *name = multi
                    ? [NSString stringWithFormat:@"frame-d%u-%03u.png", displayID, frameSeq]
                    : [NSString stringWithFormat:@"frame-%03u.png", frameSeq];
                NSString *path = [self.outdir stringByAppendingPathComponent:name];
                dispatch_async(self.saveQueue, ^{
                    if (M1SavePixelBufferPNG(held, path)) {
                        @synchronized (self) {
                            self.savedFrames += 1;
                            [self.savedPaths addObject:path];
                        }
                    }
                    CVPixelBufferRelease(held);
                });
            }
        }
        onNeedKeyframe:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            @synchronized (self) { self.keyframeRequests += 1; }
            NSError *kfErr = nil;
            if ([self.session requestKeyframeForDisplay:displayID error:&kfErr]) {
                @synchronized (self) { self.keyframeRequestsSent += 1; }
                [[self receiverForDisplayID:displayID] noteKeyframeRequestSent];
            } else if (kfErr.code != M1ControlSessionErrorRateLimited) {
                @synchronized (self) { self.keyframeRequestFailures += 1; }
            }
        }];

    // 缺 1~3 片先走定向补片，比整帧 IDR 快一个量级；整帧零分片改请求整帧重发。
    rx.onNeedRepair = ^(uint32_t frameSeq, uint16_t fragCount,
                        NSIndexSet *missingIndices, BOOL keyframe) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        (void)keyframe;
        @synchronized (self) { self.repairRequests += 1; }
        NSError *nackErr = nil;
        BOOL sent;
        if (missingIndices.count == 0) {
            @synchronized (self) { self.repairWholeFrameRequests += 1; }
            sent = [self.session requestWholeFrameForDisplay:displayID
                                                    frameSeq:frameSeq
                                                       error:&nackErr];
        } else {
            sent = [self.session requestFragmentsForDisplay:displayID
                                                   frameSeq:frameSeq
                                                   fragCount:fragCount
                                                     indices:missingIndices
                                                       error:&nackErr];
        }
        if (sent) {
            @synchronized (self) { self.repairRequestsSent += 1; }
        }
    };

    @synchronized (self) {
        if (!self.receivers[@(displayID)]) {
            self.receivers[@(displayID)] = rx;
            if (!self.receiver) self.receiver = rx;
            if (self.receivers.count > 1) _multiDisplay = YES;
        }
        return self.receivers[@(displayID)];
    }
}

- (void)flushFrames {
    NSArray<dispatch_queue_t> *queues;
    @synchronized (self) { queues = _frameQueues.allValues; }
    for (dispatch_queue_t q in queues) dispatch_sync(q, ^{});
}

- (void)flushSaves { dispatch_sync(self.saveQueue, ^{}); }

- (void)onFrameDatagram:(NSData *)datagram {
    // 先解帧头拿 displayID，再投到该屏的帧队列。绝不在这里做重组/解码：
    // 首帧建 VT 解码会话实测 1092ms，同步做会堵住控制心跳。
    P1FrameHeader hdr;
    uint32_t displayID = 0;
    if (P1UnpackFrameHeader(datagram, &hdr, NULL)) displayID = hdr.displayID;
    dispatch_queue_t q = [self frameQueueForDisplayID:displayID];
    dispatch_async(q, ^{
        M1FrameReceiver *rx = [self ensureReceiverForDisplayID:displayID];
        double t0 = M1StreamNowMs();
        [rx acceptDatagram:datagram error:NULL];
        double dt = M1StreamNowMs() - t0;
        @synchronized (self) {
            if (dt > self.maxAcceptBlockMs) {
                self.maxAcceptBlockMs = dt;
                self.maxAcceptBlockAtMs = self.streamStartMs > 0 ? t0 - self.streamStartMs : 0;
            }
        }
    });
}

- (void)onCursorDatagram:(NSData *)datagram {
    P1CursorPacket pkt;
    if (!P1UnpackCursorPacket(datagram, &pkt, NULL)) {
        self.cursorRejected += 1;
        return;
    }
    // 位置包是绝对值：seq 没前进说明乱序/重复，直接丢弃以免叠加层倒退。
    if (self.cursorLastSeq != 0 && (int32_t)(pkt.seq - self.cursorLastSeq) <= 0) {
        self.cursorStale += 1;
        return;
    }
    self.cursorLastSeq = pkt.seq;
    if (self.onCursorEvent) {
        self.onCursorEvent(pkt.displayID,
                           P1CursorCoordinateFromWire(pkt.x),
                           P1CursorCoordinateFromWire(pkt.y),
                           (pkt.flags & P1CursorFlagVisible) != 0,
                           (pkt.flags & P1CursorFlagButtonDown) != 0,
                           pkt.capturedAtUs);
    }
}

@end
