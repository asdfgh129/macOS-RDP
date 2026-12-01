//
//  M1ClipTransfer.m
//  VeilRD — RDPKit
//

#import "M1ClipTransfer.h"
#import "ProtocolCodec.h"

static double M1ClipNowMs(void) {
    return [[NSProcessInfo processInfo] systemUptime] * 1000.0;
}

static const NSUInteger M1ClipSendWindow = 128;      // 在飞未确认片上限
static const double M1ClipMsgRatePerSec = 4.0;       // 协议限速：≤4 条/s
static const double M1ClipByteRatePerSec = 8.0 * 1024 * 1024;  // ≤8 MiB/s
static const double M1ClipByteBurst = 2.0 * 1024 * 1024;
static const double M1ClipRtoMs = 200.0;
static const double M1ClipRtoMaxMs = 1600.0;
static const double M1ClipAckMinGapMs = 5.0;

@interface M1ClipTransfer ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, copy) M1ClipSendBlock sendBlock;
@property (nonatomic, strong, nullable) dispatch_source_t tickTimer;

@property (nonatomic, strong, nullable) NSData *sendMessage;
@property (nonatomic, assign) uint16_t sendID;
@property (nonatomic, assign) uint16_t sendFragCount;
@property (nonatomic, strong, nullable) NSMutableData *sendAcked;     // 1B/片
@property (nonatomic, strong, nullable) NSMutableData *sendSentAt;    // double/片
@property (nonatomic, assign) NSUInteger sendNext;
@property (nonatomic, assign) NSUInteger sendAckedCount;
@property (nonatomic, assign) double sendRtoMs;
@property (nonatomic, assign) double sendLastProgressMs;

@property (nonatomic, assign) BOOL recvActive;
@property (nonatomic, assign) uint16_t recvID;
@property (nonatomic, assign) uint16_t recvFragCount;
@property (nonatomic, strong, nullable) NSMutableArray *recvChunks;
@property (nonatomic, strong, nullable) NSMutableData *recvBits;
@property (nonatomic, assign) NSUInteger recvCount;
@property (nonatomic, assign) double recvLastAckMs;
@property (nonatomic, assign) BOOL haveCompleted;
@property (nonatomic, assign) uint16_t completedID;
@property (nonatomic, assign) uint16_t completedFragCount;

@property (nonatomic, assign) double msgTokens;
@property (nonatomic, assign) double byteTokens;
@property (nonatomic, assign) double tokenMs;

@property (nonatomic, readwrite) uint64_t messagesEnqueued;
@property (nonatomic, readwrite) uint64_t messagesSuperseded;
@property (nonatomic, readwrite) uint64_t messagesDelivered;
@property (nonatomic, readwrite) uint64_t messagesReceived;
@property (nonatomic, readwrite) uint64_t fragmentsSent;
@property (nonatomic, readwrite) uint64_t fragmentsRetransmitted;
@property (nonatomic, readwrite) uint64_t sendFailures;
@property (nonatomic, readwrite) uint64_t datagramsRejected;
@property (nonatomic, readwrite) uint64_t acksSent;
@end

@implementation M1ClipTransfer

- (instancetype)initWithSendBlock:(M1ClipSendBlock)sendBlock {
    if ((self = [super init])) {
        _sendBlock = [sendBlock copy];
        _queue = dispatch_queue_create("m1.clip.transfer", DISPATCH_QUEUE_SERIAL);
        _msgTokens = M1ClipMsgRatePerSec;
        _byteTokens = M1ClipByteBurst;
        _tokenMs = M1ClipNowMs();
        _sendRtoMs = M1ClipRtoMs;
    }
    return self;
}

- (NSUInteger)inFlightFragments {
    if (!self.sendMessage) return 0;
    return self.sendNext > self.sendAckedCount ? self.sendNext - self.sendAckedCount : 0;
}

#pragma mark - 发送

- (BOOL)enqueueMessage:(NSData *)message error:(NSError **)error {
    NSData *payload = nil;
    if (!P1UnpackClipMessage(message, &payload, error)) return NO;
    if (payload.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:P1ProtocolErrorDomain code:P1ProtocolErrorBadHeader
                                    userInfo:@{NSLocalizedDescriptionKey: @"剪贴板消息为空"}];
        }
        return NO;
    }
    if (message.length > P1ClipMaxFragments * P1ClipChunkMaxPayload) {
        if (error) {
            *error = [NSError errorWithDomain:P1ProtocolErrorDomain
                                        code:P1ProtocolErrorPayloadTooLarge
                                    userInfo:@{NSLocalizedDescriptionKey: @"剪贴板消息分片数超限"}];
        }
        return NO;
    }
    dispatch_async(self.queue, ^{ [self beginSendMessage:message]; });
    return YES;
}

- (void)beginSendMessage:(NSData *)message {
    _messagesEnqueued += 1;
    if (self.sendMessage) _messagesSuperseded += 1;   // latest-wins：旧消息直接作废
    uint16_t fid = (uint16_t)(self.sendID + 1);
    if (fid == 0) fid = 1;
    NSUInteger fragCount = (message.length + P1ClipChunkMaxPayload - 1) / P1ClipChunkMaxPayload;

    _sendID = fid;
    _sendMessage = message;
    _sendFragCount = (uint16_t)fragCount;
    _sendAcked = [NSMutableData dataWithLength:fragCount];
    _sendSentAt = [NSMutableData dataWithLength:fragCount * sizeof(double)];
    _sendNext = 0;
    _sendAckedCount = 0;
    _sendRtoMs = M1ClipRtoMs;
    _sendLastProgressMs = M1ClipNowMs() - M1ClipRtoMs;   // 立刻允许首发
    [self startTick];
    [self tick];
}

- (void)startTick {
    if (self.tickTimer) return;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC),
                              10 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(t, ^{ [weakSelf tick]; });
    dispatch_resume(t);
    self.tickTimer = t;
}

- (void)stopTick {
    if (self.tickTimer) {
        dispatch_source_cancel(self.tickTimer);
        self.tickTimer = nil;
    }
}

- (void)refillTokens {
    double now = M1ClipNowMs();
    double dt = (now - self.tokenMs) / 1000.0;
    self.tokenMs = now;
    if (dt <= 0) return;
    self.msgTokens = MIN(M1ClipMsgRatePerSec, self.msgTokens + dt * M1ClipMsgRatePerSec);
    self.byteTokens = MIN(M1ClipByteBurst, self.byteTokens + dt * M1ClipByteRatePerSec);
}

- (void)tick {
    if (!self.sendMessage) {
        [self stopTick];
        return;
    }
    [self refillTokens];
    double now = M1ClipNowMs();
    NSUInteger sentThisTick = 0;

    // 1) 重传：超时未确认且已发过的片
    const uint8_t *acked = self.sendAcked.bytes;
    const double *sentAt = self.sendSentAt.bytes;
    for (NSUInteger i = 0; i < self.sendFragCount && sentThisTick < 32; i++) {
        if (acked[i] || sentAt[i] <= 0) continue;
        if (now - sentAt[i] < self.sendRtoMs) continue;
        if (self.byteTokens < (double)P1ClipChunkMaxPayload) break;
        if (![self sendFragment:i]) continue;
        _fragmentsRetransmitted += 1;
        sentThisTick += 1;
    }

    // 2) 首发：受窗口与字节令牌桶约束
    while (self.sendMessage && self.sendNext < self.sendFragCount && sentThisTick < 64) {
        if (self.inFlightFragments >= M1ClipSendWindow) break;
        if (self.byteTokens < (double)P1ClipChunkMaxPayload) break;
        if (![self sendFragment:self.sendNext]) break;
        if (self.sendMessage) self.sendNext += 1;
        sentThisTick += 1;
    }

    // 3) 长时间无进展 → RTO 翻倍（封顶 1.6s）
    if (self.sendMessage && now - self.sendLastProgressMs > self.sendRtoMs) {
        self.sendRtoMs = MIN(M1ClipRtoMaxMs, self.sendRtoMs * 2.0);
        self.sendLastProgressMs = now;
    }
}

- (BOOL)sendFragment:(NSUInteger)index {
    NSData *msg = self.sendMessage;
    NSUInteger off = index * P1ClipChunkMaxPayload;
    if (off >= msg.length) return NO;
    NSUInteger n = MIN(P1ClipChunkMaxPayload, msg.length - off);
    P1ClipDataChunk c = {0};
    c.transferID = self.sendID;
    c.fragIndex = (uint16_t)index;
    c.fragCount = self.sendFragCount;
    c.flags = (uint8_t)((index == 0 ? P1ClipChunkFlagFirst : 0) |
                        (index + 1 == self.sendFragCount ? P1ClipChunkFlagLast : 0));
    c.chunk = [msg subdataWithRange:NSMakeRange(off, n)];
    NSData *dg = P1PackClipDataChunk(c, NULL);
    if (!dg) { _sendFailures += 1; return NO; }
    if (!self.sendBlock(dg)) { _sendFailures += 1; return NO; }
    self.byteTokens -= (double)dg.length;
    _fragmentsSent += 1;
    ((double *)self.sendSentAt.mutableBytes)[index] = M1ClipNowMs();
    return YES;
}

- (void)handleAck:(P1ClipAck)ack {
    if (!self.sendMessage || ack.transferID != self.sendID || ack.sack.length == 0) return;
    const uint64_t *words = ack.sack.bytes;
    NSUInteger wordCount = ack.sack.length / 8;
    uint8_t *acked = self.sendAcked.mutableBytes;
    NSUInteger progressed = 0;
    for (NSUInteger w = 0; w < wordCount; w++) {
        uint64_t bits = CFSwapInt64BigToHost(words[w]);
        if (bits == 0) continue;
        for (NSUInteger b = 0; b < 64; b++) {
            if ((bits & (1ULL << b)) == 0) continue;
            NSUInteger idx = w * 64 + b;
            if (idx >= self.sendFragCount || acked[idx]) continue;
            acked[idx] = 1;
            self.sendAckedCount += 1;
            progressed += 1;
        }
    }
    if (progressed > 0) {
        self.sendRtoMs = M1ClipRtoMs;
        self.sendLastProgressMs = M1ClipNowMs();
    }
    if (self.sendAckedCount >= self.sendFragCount) {
        NSUInteger bytes = self.sendMessage.length;
        _messagesDelivered += 1;
        _sendMessage = nil;
        _sendAcked = nil;
        _sendSentAt = nil;
        _sendNext = 0;
        _sendAckedCount = 0;
        [self stopTick];
        if (self.onMessageDelivered) self.onMessageDelivered(bytes);
    }
}

#pragma mark - 接收

- (void)handleData:(P1ClipDataChunk)c {
    double now = M1ClipNowMs();
    if (!self.recvActive) {
        if (self.haveCompleted && c.transferID == self.completedID) {
            [self sendAckForID:self.completedID fragCount:self.completedFragCount full:YES];
            return;
        }
        [self beginReceive:c];
    } else if (c.transferID != self.recvID) {
        if ((int16_t)(c.transferID - self.recvID) > 0) {
            [self beginReceive:c];   // 新消息顶掉旧的半成品（latest-wins）
        } else {
            _datagramsRejected += 1; // 旧消息的迟到分片
            return;
        }
    } else if (c.fragCount != self.recvFragCount) {
        [self beginReceive:c];
    }

    uint8_t *bits = self.recvBits.mutableBytes;
    if (!bits[c.fragIndex]) {
        bits[c.fragIndex] = 1;
        self.recvChunks[c.fragIndex] = c.chunk;
        self.recvCount += 1;
    }
    if (self.recvCount >= self.recvFragCount) {
        [self finishReceive];
    } else if (now - self.recvLastAckMs >= M1ClipAckMinGapMs) {
        [self sendAckForID:self.recvID fragCount:self.recvFragCount full:NO];
    }
}

- (void)beginReceive:(P1ClipDataChunk)c {
    self.recvActive = YES;
    self.recvID = c.transferID;
    self.recvFragCount = c.fragCount;
    self.recvChunks = [NSMutableArray arrayWithCapacity:c.fragCount];
    for (NSUInteger i = 0; i < c.fragCount; i++) [self.recvChunks addObject:[NSNull null]];
    self.recvBits = [NSMutableData dataWithLength:c.fragCount];
    self.recvCount = 0;
    self.recvLastAckMs = 0;
}

- (void)finishReceive {
    NSMutableData *assembled = [NSMutableData dataWithLength:0];
    for (NSUInteger i = 0; i < self.recvChunks.count; i++) {
        NSData *chunk = self.recvChunks[i];
        if (![chunk isKindOfClass:[NSData class]]) { assembled = nil; break; }
        [assembled appendData:chunk];
    }
    uint16_t fid = self.recvID;
    uint16_t fragCount = self.recvFragCount;
    self.recvActive = NO;
    self.recvChunks = nil;
    self.recvBits = nil;
    self.recvCount = 0;

    if (assembled) {
        NSData *payload = nil;
        if (P1UnpackClipMessage(assembled, &payload, NULL)) {
            _messagesReceived += 1;
            self.haveCompleted = YES;
            self.completedID = fid;
            self.completedFragCount = fragCount;
            if (self.onMessageReceived) self.onMessageReceived(assembled);
        } else {
            _datagramsRejected += 1;   // 拼出来的东西不是合法 CB 帧
        }
    }
    [self sendAckForID:fid fragCount:fragCount full:YES];
}

- (void)sendAckForID:(uint16_t)fid fragCount:(uint16_t)fragCount full:(BOOL)full {
    NSUInteger words = (fragCount + 63) / 64;
    NSMutableData *sack = [NSMutableData dataWithLength:words * 8];
    uint64_t *w = sack.mutableBytes;
    const uint8_t *bits = self.recvBits.bytes;
    for (NSUInteger word = 0; word < words; word++) {
        uint64_t v = 0;
        for (NSUInteger b = 0; b < 64; b++) {
            NSUInteger idx = word * 64 + b;
            if (idx >= fragCount) break;
            BOOL set = full || (bits && bits[idx] != 0);
            if (set) v |= (1ULL << b);
        }
        w[word] = CFSwapInt64HostToBig(v);
    }
    NSData *dg = P1PackClipAck(fid, sack, NULL);
    if (!dg) return;
    if (self.sendBlock(dg)) {
        _acksSent += 1;
    }
    self.recvLastAckMs = M1ClipNowMs();
}

#pragma mark - 入口

- (void)handleDatagram:(NSData *)datagram {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong) return;
        P1ClipDataChunk data = {0};
        P1ClipAck ack = {0};
        if (!P1UnpackClipChunk(datagram, &data, &ack, NULL)) {
            strong->_datagramsRejected += 1;
            return;
        }
        if (data.chunk) [strong handleData:data];
        else if (ack.sack) [strong handleAck:ack];
        else strong->_datagramsRejected += 1;
    });
}

- (void)stop {
    dispatch_async(self.queue, ^{
        [self stopTick];
        self.sendMessage = nil;
        self.sendAcked = nil;
        self.sendSentAt = nil;
        self.sendNext = 0;
        self.sendAckedCount = 0;
        self.recvActive = NO;
        self.recvChunks = nil;
        self.recvBits = nil;
        self.recvCount = 0;
    });
}

@end
