//
//  M1AudioJitterBuffer.m
//  VeilRD — RDPKit
//

#import "M1AudioJitterBuffer.h"

const double M1AudioFrameDurationMs = 10.0;

#pragma mark - 内部帧

@interface M1AudioJitterFrame : NSObject
@property (nonatomic, copy) NSData *payload;
@property (nonatomic, assign) uint32_t seq;
@property (nonatomic, assign) uint64_t tsUs;
@end

@implementation M1AudioJitterFrame
@end

#pragma mark -

@interface M1AudioJitterBuffer () {
    NSMutableArray<M1AudioJitterFrame *> *_queue;
    BOOL _hasArrivalSample;
    uint64_t _lastTsUs;
    double _lastArrivalMs;
    BOOL _hasPlayedSeq;
    uint32_t _lastPlayedSeq;
}
@property (nonatomic, assign) double minTargetMs;
@property (nonatomic, assign) double maxTargetMs;
@property (nonatomic, assign) double hardCapMs;
@property (nonatomic, readwrite) double targetMs;
@property (nonatomic, readwrite) double jitterMs;
@property (nonatomic, readwrite) double maxQueueMs;
@property (nonatomic, readwrite) uint64_t enqueued;
@property (nonatomic, readwrite) uint64_t duplicates;
@property (nonatomic, readwrite) uint64_t droppedOverflow;
@property (nonatomic, readwrite) uint64_t lateDrops;
@property (nonatomic, readwrite) uint64_t underruns;
@property (nonatomic, readwrite) uint64_t played;
@end

@implementation M1AudioJitterBuffer

- (instancetype)init {
    return [self initWithMinTargetMs:20.0 maxTargetMs:80.0 hardCapMs:120.0];
}

- (instancetype)initWithMinTargetMs:(double)minMs
                        maxTargetMs:(double)maxMs
                          hardCapMs:(double)capMs {
    if ((self = [super init])) {
        _queue = [NSMutableArray array];
        _minTargetMs = MAX(0.0, minMs);
        _maxTargetMs = MAX(_minTargetMs, maxMs);
        _hardCapMs = MAX(_maxTargetMs, capMs);
        _targetMs = _minTargetMs;
        _jitterMs = 0.0;
        _lateToleranceMs = 50.0;
        _maxQueueMs = 0.0;
    }
    return self;
}

- (NSUInteger)count { return _queue.count; }

- (void)flush {
    [_queue removeAllObjects];
    _hasArrivalSample = NO;
    _hasPlayedSeq = NO;
    // 编码器重建后节奏变了，旧的抖动估计不再代表新流，回到下限重新自适应。
    _jitterMs = 0.0;
    _targetMs = self.minTargetMs;
}

- (void)enqueuePayload:(NSData *)payload
                   seq:(uint32_t)seq
                  tsUs:(uint64_t)tsUs
             arrivalMs:(double)arrivalMs {
    if (![payload isKindOfClass:[NSData class]] || tsUs == 0) return;

    // 已播过的 seq 或重复 seq：直接丢（不参与抖动估计，重复包会把节奏算歪）。
    BOOL duplicate = NO;
    if (_hasPlayedSeq && (int32_t)(seq - _lastPlayedSeq) <= 0) duplicate = YES;
    for (M1AudioJitterFrame *f in _queue) {
        if (f.seq == seq) { duplicate = YES; break; }
    }
    if (duplicate) {
        self.duplicates += 1;
        return;
    }

    // 抖动估计：到达间隔与采集间隔的偏差 EWMA（1/16），目标 = min + 2*jitter。
    if (_hasArrivalSample) {
        double expectedDelta = ((double)tsUs - (double)_lastTsUs) / 1000.0;
        double actualDelta = arrivalMs - _lastArrivalMs;
        double err = fabs(actualDelta - expectedDelta);
        _jitterMs += (err - _jitterMs) / 16.0;
        double target = _minTargetMs + 2.0 * _jitterMs;
        _targetMs = MIN(_maxTargetMs, MAX(_minTargetMs, target));
    }
    _hasArrivalSample = YES;
    _lastTsUs = tsUs;
    _lastArrivalMs = arrivalMs;

    M1AudioJitterFrame *frame = [M1AudioJitterFrame new];
    frame.payload = payload;
    frame.seq = seq;
    frame.tsUs = tsUs;
    if (_queue.count == 0 || frame.tsUs >= _queue.lastObject.tsUs) {
        [_queue addObject:frame];
    } else {
        // 乱序到达：按 tsUs 插入，播放顺序以采集时刻为准。
        NSUInteger i = _queue.count;
        while (i > 0 && _queue[i - 1].tsUs > frame.tsUs) i--;
        [_queue insertObject:frame atIndex:i];
    }
    self.enqueued += 1;

    // 缓冲时长（按采集时刻跨度）：超过硬上限丢最旧，避免延迟无限增长。
    for (;;) {
        if (_queue.count < 2) break;
        double spanMs = ((double)_queue.lastObject.tsUs - (double)_queue.firstObject.tsUs) / 1000.0
                        + M1AudioFrameDurationMs;
        if (spanMs <= _hardCapMs) break;
        [_queue removeObjectAtIndex:0];
        self.droppedOverflow += 1;
    }
    if (_queue.count >= 2) {
        double spanMs = ((double)_queue.lastObject.tsUs - (double)_queue.firstObject.tsUs) / 1000.0
                        + M1AudioFrameDurationMs;
        if (spanMs > _maxQueueMs) _maxQueueMs = spanMs;
    }
}

static int64_t M1AudioPlayTimeUs(M1AudioJitterFrame *frame, double targetMs,
                                 int64_t clockOffsetUs, double delayMs) {
    int64_t playAt = (int64_t)frame.tsUs - clockOffsetUs
                     + (int64_t)llround(targetMs * 1000.0)
                     + (int64_t)llround(delayMs * 1000.0);
    return playAt;
}

- (uint64_t)nextPlayTimeAtLocalUs:(uint64_t)nowLocalUs
                    clockOffsetUs:(int64_t)clockOffsetUs
                          delayMs:(double)delayMs {
    (void)nowLocalUs;
    if (_queue.count == 0) return 0;
    int64_t playAt = M1AudioPlayTimeUs(_queue.firstObject, _targetMs, clockOffsetUs, delayMs);
    return playAt > 0 ? (uint64_t)playAt : 0;
}

- (NSData *)dequeueDueAtLocalUs:(uint64_t)nowLocalUs
                  clockOffsetUs:(int64_t)clockOffsetUs
                        delayMs:(double)delayMs {
    if (_queue.count == 0) {
        // 只有开始播放过之后才算 underrun：会话开始前的空缓冲是正常状态。
        if (_hasPlayedSeq) self.underruns += 1;
        return nil;
    }
    int64_t now = (int64_t)nowLocalUs;
    while (_queue.count > 0) {
        M1AudioJitterFrame *head = _queue.firstObject;
        int64_t playAt = M1AudioPlayTimeUs(head, _targetMs, clockOffsetUs, delayMs);
        if (now < playAt) return nil;
        [_queue removeObjectAtIndex:0];
        if ((double)(now - playAt) / 1000.0 > self.lateToleranceMs) {
            self.lateDrops += 1;
            continue;
        }
        _hasPlayedSeq = YES;
        _lastPlayedSeq = head.seq;
        self.played += 1;
        return head.payload;
    }
    return nil;
}

@end
