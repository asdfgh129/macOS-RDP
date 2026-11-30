//
//  M1AudioChannel.m
//  VeilRD — RDPKit
//

#import "M1AudioChannel.h"
#import "M1StreamSession.h"
#import "M1AudioEncoder.h"
#import "M1AudioDecoder.h"
#import "M1AudioJitterBuffer.h"
#import "M1AudioPlayer.h"
#import <CoreMedia/CoreMedia.h>
#import <math.h>

static uint64_t M1AudioNowUs(void) {
    return (uint64_t)llround([[NSDate date] timeIntervalSince1970] * 1e6);
}

static double M1AudioNowMs(void) {
    return [[NSDate date] timeIntervalSince1970] * 1000.0;
}

#pragma mark - Host

@interface M1AudioHostChannel ()
@property (nonatomic, strong) M1QuicTransport *transport;
@property (nonatomic, strong) M1AudioEncoder *encoder;
@property (nonatomic, readwrite) BOOL active;
@property (nonatomic, readwrite) P1AudioCodec codec;
@property (nonatomic, readwrite) uint32_t framesPerPacket;
@property (nonatomic, readwrite) uint64_t packetsSent;
@property (nonatomic, readwrite) uint64_t sendFailures;
@property (nonatomic, readwrite) uint64_t encodedBytes;
@property (nonatomic, readwrite) uint64_t encodedPackets;
- (void)sendEncodedPackets:(NSArray<NSDictionary<NSString *, id> *> *)packets;
@end

@implementation M1AudioHostChannel

- (instancetype)initWithTransport:(M1QuicTransport *)transport {
    if ((self = [super init])) {
        _transport = transport;
        _encoder = [[M1AudioEncoder alloc] initWithSampleRate:48000 channels:2];
    }
    return self;
}

- (BOOL)startWithError:(NSError **)error {
    NSError *encErr = nil;
    if (![self.encoder prepareWithError:&encErr]) {
        if (error) *error = encErr;
        if (self.onFeatureStatus) self.onFeatureStatus(@"failed", encErr.localizedDescription);
        return NO;
    }
    self.codec = self.encoder.codec;
    self.framesPerPacket = self.encoder.framesPerPacket;
    self.active = YES;
    if (self.onFeatureStatus) {
        self.onFeatureStatus(@"opening", self.codec == P1AudioCodecAACELD ? @"AAC-ELD 48k/2ch"
                                                                         : @"AAC-LC 48k/2ch");
    }
    return YES;
}

- (void)handleAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!self.active) return;
    NSError *encErr = nil;
    NSArray<NSDictionary<NSString *, id> *> *packets =
        [self.encoder encodeSampleBuffer:sampleBuffer error:&encErr];
    if (!packets) return;
    [self sendEncodedPackets:packets];
}

- (void)handleInterleavedPCM:(NSData *)pcm frames:(uint32_t)frames startTsUs:(uint64_t)tsUs {
    if (!self.active) return;
    NSError *encErr = nil;
    NSArray<NSDictionary<NSString *, id> *> *packets =
        [self.encoder encodeInterleavedPCM:pcm frames:frames startTsUs:tsUs error:&encErr];
    if (!packets) return;
    [self sendEncodedPackets:packets];
}

- (void)sendEncodedPackets:(NSArray<NSDictionary<NSString *, id> *> *)packets {
    BOOL firstOfThisBatch = (self.packetsSent == 0);
    for (NSDictionary *pkt in packets) {
        P1AudioPacket hdr = {
            .codec = (uint8_t)self.codec,
            .flags = 0,
            .seq = [pkt[@"seq"] unsignedIntValue],
            .tsUs = [pkt[@"tsUs"] unsignedLongLongValue],
        };
        NSData *datagram = P1PackAudioPacket(hdr, pkt[@"data"], NULL);
        if (!datagram) { self.sendFailures += 1; continue; }
        NSError *sendErr = nil;
        if ([self.transport sendDatagram:datagram error:&sendErr]) {
            self.packetsSent += 1;
            self.encodedPackets += 1;
            self.encodedBytes += datagram.length;
        } else {
            self.sendFailures += 1;
        }
    }
    if (firstOfThisBatch && self.packetsSent > 0 && self.onFeatureStatus) {
        self.onFeatureStatus(@"active", nil);
    }
}

- (void)stop {
    self.active = NO;
    [self.encoder invalidate];
}

@end

#pragma mark - Client

@interface M1AudioClientChannel ()
@property (nonatomic, strong) M1StreamNode *node;
@property (nonatomic, strong) M1QuicTransport *transport;
@property (nonatomic, strong) M1AudioJitterBuffer *jitter;
@property (nonatomic, strong, nullable) M1AudioDecoder *decoder;
@property (nonatomic, strong, nullable) M1AudioPlayer *player;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong, nullable) dispatch_source_t tickTimer;
@property (nonatomic, assign) BOOL stopping;
@property (nonatomic, assign) BOOL playerFailed;
@property (nonatomic, assign) BOOL haveLastSeq;
@property (nonatomic, assign) uint32_t lastSeq;
@property (nonatomic, readwrite, getter=isActive) BOOL active;
@property (nonatomic, readwrite) BOOL playing;
@property (nonatomic, readwrite) double targetBufferMs;
@property (nonatomic, readwrite) uint64_t retryAttempts;
@property (nonatomic, readwrite) uint64_t datagramsReceived;
@property (nonatomic, readwrite) uint64_t packetsRejected;
@property (nonatomic, readwrite) uint64_t packetsLost;
@property (nonatomic, readwrite) uint64_t packetsDecoded;
@property (nonatomic, readwrite) uint64_t lateDrops;
@property (nonatomic, readwrite) uint64_t underruns;
@property (nonatomic, readwrite) uint64_t playoutFrames;
@property (nonatomic, readwrite) uint64_t duplicatePackets;
@end

@implementation M1AudioClientChannel

- (instancetype)initWithNode:(M1StreamNode *)node {
    if ((self = [super init])) {
        _node = node;
        _jitter = [[M1AudioJitterBuffer alloc] init];
        _queue = dispatch_queue_create("m1.audio.client", DISPATCH_QUEUE_SERIAL);
        _audioDelayMs = 0;
        _playbackEnabled = YES;
    }
    return self;
}

- (BOOL)startWithError:(NSError **)error {
    M1QuicTransport *t = [self.node makeClientAuxTransportWithALPN:@"rdp1-audio"];
    if (!t) {
        if (error) {
            *error = [NSError errorWithDomain:M1AudioErrorDomain code:M1AudioErrorPlayerFailed
                                    userInfo:@{NSLocalizedDescriptionKey:
                @"无法创建音频子连接（会话未记录 host/port）"}];
        }
        return NO;
    }
    t.delegate = self;
    t.connectTimeoutMs = 3000;
    self.transport = t;
    [t start];
    self.active = NO;
    if (self.onStateChange) self.onStateChange(@"opening", nil);
    return YES;
}

- (void)stop {
    self.stopping = YES;
    dispatch_sync(self.queue, ^{
        [self stopTick];
        [self.transport cancel];
        self.transport = nil;
        [self.player stop];
        self.player = nil;
    });
    self.active = NO;
    self.playing = NO;
}

#pragma mark 子连接生命周期
// 回调都切到串行 queue：收包（transport 队列）与播放调度（tick）不能并发动
// jitter/decoder，否则会出现「边入队边出队」的数据竞争。

- (void)quicTransportDidBecomeReady:(M1QuicTransport *)transport {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong.stopping || transport != strong.transport) return;
        strong.active = YES;
        if (strong.onStateChange) strong.onStateChange(@"active", transport.peerDescription);
        [strong startTick];
    });
}

- (void)quicTransport:(M1QuicTransport *)transport didFailWithError:(NSError *)error {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong.stopping || transport != strong.transport) return;
        [strong handleTransportFailure:error];
    });
}

- (void)handleTransportFailure:(NSError *)error {
    self.active = NO;
    [self stopTick];
    uint64_t attempt = self.retryAttempts + 1;
    if (attempt > 3) {
        if (self.onStateChange) {
            self.onStateChange(@"failed", error.localizedDescription ?: @"音频子连接重拨耗尽");
        }
        return;
    }
    self.retryAttempts = attempt;
    double delay = pow(2.0, (double)(attempt - 1));   // 1s / 2s / 4s
    if (self.onStateChange) {
        self.onStateChange(@"opening", [NSString stringWithFormat:@"重拨 %.0fs（%lu/3）: %@",
                                       delay, (unsigned long)attempt,
                                       error.localizedDescription ?: @"unknown"]);
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong.stopping) return;
        [strong redial];
    });
}

- (void)redial {
    M1QuicTransport *t = [self.node makeClientAuxTransportWithALPN:@"rdp1-audio"];
    if (!t) return;
    t.delegate = self;
    t.connectTimeoutMs = 3000;
    self.transport = t;
    [t start];
}

- (void)quicTransport:(M1QuicTransport *)transport didReceiveDatagram:(NSData *)datagram {
    if (transport != self.transport) return;
    self.datagramsReceived += 1;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong.stopping) return;
        [strong handleDatagram:datagram];
    });
}

- (void)handleDatagram:(NSData *)datagram {
    P1AudioPacket pkt = {0};
    NSData *payload = nil;
    NSError *err = nil;
    if (!P1UnpackAudioPacket(datagram, &pkt, &payload, &err) || payload.length == 0) {
        self.packetsRejected += 1;
        return;
    }

    if (!self.decoder || self.decoder.codec != (P1AudioCodec)pkt.codec) {
        [self.jitter flush];
        self.haveLastSeq = NO;
        self.decoder = [[M1AudioDecoder alloc] initWithCodec:(P1AudioCodec)pkt.codec
                                                   sampleRate:P1AudioSampleRate
                                                     channels:P1AudioChannels];
    }
    if (pkt.flags & P1AudioFlagDiscontinuity) {
        [self.jitter flush];
        self.haveLastSeq = NO;
    } else if (self.haveLastSeq) {
        uint32_t gap = pkt.seq - self.lastSeq;
        if (gap > 1 && gap < 1000) self.packetsLost += gap - 1;
    }
    if (!self.haveLastSeq || (int32_t)(pkt.seq - self.lastSeq) > 0) {
        self.lastSeq = pkt.seq;
        self.haveLastSeq = YES;
    }

    [self.jitter enqueuePayload:payload seq:pkt.seq tsUs:pkt.tsUs arrivalMs:M1AudioNowMs()];
    self.duplicatePackets = self.jitter.duplicates;
    self.targetBufferMs = self.jitter.targetMs;
}

#pragma mark 播放调度

- (void)startTick {
    if (self.tickTimer) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC),
                              10 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{ [weakSelf tick]; });
    dispatch_resume(timer);
    self.tickTimer = timer;
}

- (void)stopTick {
    if (self.tickTimer) {
        dispatch_source_cancel(self.tickTimer);
        self.tickTimer = nil;
    }
}

- (void)tick {
    if (!self.active || self.stopping) return;
    int64_t offset = self.node.session ? self.node.session.clockOffsetUs : 0;
    double delay = MAX(-200.0, MIN(200.0, self.audioDelayMs));

    for (int i = 0; i < 3; i++) {
        NSData *payload = [self.jitter dequeueDueAtLocalUs:M1AudioNowUs()
                                            clockOffsetUs:offset
                                                  delayMs:delay];
        if (!payload) break;
        if (!self.decoder) break;
        uint32_t frames = 0;
        NSData *pcm = [self.decoder decodePacket:payload frames:&frames error:NULL];
        if (!pcm || frames == 0) continue;
        self.packetsDecoded += 1;

        if (!self.player && !self.playerFailed && self.playbackEnabled) {
            M1AudioPlayer *p = [[M1AudioPlayer alloc] initWithSampleRate:P1AudioSampleRate
                                                                channels:P1AudioChannels];
            NSError *perr = nil;
            if ([p startWithError:&perr]) {
                self.player = p;
                self.playing = YES;
            } else {
                self.playerFailed = YES;
                if (self.onStateChange) {
                    self.onStateChange(@"failed", [NSString stringWithFormat:@"播放设备不可用: %@",
                                                  perr.localizedDescription ?: @"unknown"]);
                }
            }
        }
        if (self.player) {
            [self.player enqueuePCM:pcm frames:frames];
            self.playoutFrames += frames;
        }
    }
    self.lateDrops = self.jitter.lateDrops;
    self.underruns = self.jitter.underruns + (self.player ? self.player.underrunFrames : 0);
    self.targetBufferMs = self.jitter.targetMs;
    if (self.player) self.playing = YES;
}

@end
