//
//  M1AudioEncoder.m
//  VeilRD — RDPKit
//

#import "M1AudioEncoder.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <string.h>

NSString * const M1AudioErrorDomain = @"veilrd.audio";

static NSError *M1AudioErr(M1AudioErrorCode code, NSString *msg) {
    return [NSError errorWithDomain:M1AudioErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

// FillComplexBuffer 的输入游标：只读本次调用要消费的帧，提交在返回值检查之后，
// 避免「转换器内部失败但输入已被计为消费」造成的静默丢样。
typedef struct {
    const uint8_t *bytes;
    uint32_t frames;
    uint32_t bytesPerFrame;
} M1EncCursor;

static OSStatus M1EncInputProc(AudioConverterRef converter,
                               UInt32 *ioNumberDataPackets,
                               AudioBufferList *ioData,
                               AudioStreamPacketDescription **outDesc,
                               void *inUserData) {
    (void)converter; (void)outDesc;
    M1EncCursor *cur = (M1EncCursor *)inUserData;
    uint32_t want = *ioNumberDataPackets;
    uint32_t have = cur->frames;
    uint32_t give = MIN(want, have);
    if (give == 0) {
        *ioNumberDataPackets = 0;
        return noErr;
    }
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 1;   // 交错数据不按通道拆分
    ioData->mBuffers[0].mData = (void *)cur->bytes;
    ioData->mBuffers[0].mDataByteSize = give * cur->bytesPerFrame;
    cur->bytes += give * cur->bytesPerFrame;
    cur->frames -= give;
    *ioNumberDataPackets = give;
    return noErr;
}

@interface M1AudioEncoder () {
    AudioConverterRef _converter;
    AudioStreamBasicDescription _inASBD;
    AudioStreamBasicDescription _outASBD;
    NSMutableData *_pending;        // 交错 float32，未凑满一包的余量
    uint32_t _pendingFrames;
    uint64_t _pendingStartTsUs;
    uint32_t _nextSeq;
    uint32_t _maxPacketBytes;
}
@property (nonatomic, readwrite) BOOL prepared;
@property (nonatomic, readwrite) uint32_t sampleRate;
@property (nonatomic, readwrite) uint32_t channels;
@property (nonatomic, readwrite) uint32_t framesPerPacket;
@property (nonatomic, readwrite) P1AudioCodec codec;
@property (nonatomic, readwrite) uint64_t packetsEncoded;
@property (nonatomic, readwrite) uint64_t encodeFailures;
@property (nonatomic, readwrite) uint64_t sampleBuffersDropped;
@end

@implementation M1AudioEncoder

- (instancetype)init { return [self initWithSampleRate:48000 channels:2]; }

- (instancetype)initWithSampleRate:(uint32_t)sampleRate channels:(uint32_t)channels {
    if ((self = [super init])) {
        _sampleRate = sampleRate > 0 ? sampleRate : 48000;
        _channels = channels > 0 ? channels : 2;
        _framesPerPacket = 480;
        _codec = P1AudioCodecAACELD;
        _pending = [NSMutableData data];
        _maxPacketBytes = 2048;
    }
    return self;
}

- (void)dealloc { [self invalidate]; }

- (void)invalidate {
    if (_converter) {
        AudioConverterDispose(_converter);
        _converter = NULL;
    }
    self.prepared = NO;
}

- (BOOL)prepareWithError:(NSError **)error {
    if (self.prepared) return YES;
    if (error) *error = nil;

    _inASBD = (AudioStreamBasicDescription){
        .mSampleRate = (Float64)self.sampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4 * self.channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4 * self.channels,
        .mChannelsPerFrame = self.channels,
        .mBitsPerChannel = 32,
    };

    // ELD 优先：10ms 帧、无编码延迟（实测 decoder frames=480、无 delay）。
    // ELD 建不出来才降 LC；LC 是 1024 帧/包，播放节奏随之变化，codec 字段如实上报。
    P1AudioCodec tryCodecs[2] = { P1AudioCodecAACELD, P1AudioCodecAACLC };
    OSStatus lastStatus = noErr;
    for (int i = 0; i < 2; i++) {
        P1AudioCodec codec = tryCodecs[i];
        AudioStreamBasicDescription out = (AudioStreamBasicDescription){
            .mSampleRate = (Float64)self.sampleRate,
            .mFormatID = (codec == P1AudioCodecAACELD) ? kAudioFormatMPEG4AAC_ELD
                                                       : kAudioFormatMPEG4AAC,
            .mChannelsPerFrame = self.channels,
            .mFramesPerPacket = (codec == P1AudioCodecAACELD) ? 480 : 1024,
        };
        AudioConverterRef conv = NULL;
        OSStatus st = AudioConverterNew(&_inASBD, &out, &conv);
        if (st != noErr || !conv) { lastStatus = st; continue; }

        _converter = conv;
        _outASBD = out;
        _codec = codec;
        _framesPerPacket = out.mFramesPerPacket;
        UInt32 maxBytes = 2048, size = sizeof(maxBytes);
        if (AudioConverterGetProperty(conv,
                                      kAudioConverterPropertyMaximumOutputPacketSize,
                                      &size, &maxBytes) != noErr || maxBytes < 128) {
            maxBytes = 2048;
        }
        _maxPacketBytes = maxBytes;
        [_pending setLength:0];
        _pendingFrames = 0;
        self.prepared = YES;
        return YES;
    }

    if (error) {
        *error = M1AudioErr(M1AudioErrorConverterCreate,
            [NSString stringWithFormat:@"AAC-ELD/LC AudioConverter 均创建失败（OSStatus=%d）",
             (int)lastStatus]);
    }
    return NO;
}

#pragma mark - 编码

- (uint32_t)bytesPerFrame { return 4 * self.channels; }

- (void)appendInterleavedPCM:(NSData *)pcm
                      frames:(uint32_t)frames
                   startTsUs:(uint64_t)tsUs {
    if (frames == 0 || pcm.length < (NSUInteger)frames * [self bytesPerFrame]) return;
    if (_pendingFrames == 0) _pendingStartTsUs = tsUs;
    [_pending appendBytes:pcm.bytes length:(NSUInteger)frames * [self bytesPerFrame]];
    _pendingFrames += frames;
}

- (NSArray<NSDictionary<NSString *, id> *> *)drainPacketsWithError:(NSError **)error {
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    uint32_t fpp = self.framesPerPacket;
    uint32_t bpf = [self bytesPerFrame];
    if (fpp == 0 || bpf == 0) return out;

    uint8_t *encoded = malloc(_maxPacketBytes);
    if (!encoded) return out;

    while (_pendingFrames >= fpp) {
        M1EncCursor cursor = { (const uint8_t *)_pending.bytes, _pendingFrames, bpf };
        AudioBufferList outABL;
        outABL.mNumberBuffers = 1;
        outABL.mBuffers[0].mNumberChannels = self.channels;
        outABL.mBuffers[0].mData = encoded;
        outABL.mBuffers[0].mDataByteSize = _maxPacketBytes;
        UInt32 ioPackets = 1;

        OSStatus st = AudioConverterFillComplexBuffer(_converter, M1EncInputProc,
                                                      &cursor, &ioPackets, &outABL, NULL);
        if (st != noErr || ioPackets != 1 || outABL.mBuffers[0].mDataByteSize == 0) {
            self.encodeFailures += 1;
            if (error) {
                *error = M1AudioErr(M1AudioErrorEncodeFailed,
                    [NSString stringWithFormat:@"AudioConverterFillComplexBuffer 失败 OSStatus=%d packets=%u",
                     (int)st, ioPackets]);
            }
            // 丢弃这一包的输入，避免同一段坏数据无限重试。
            NSUInteger drop = (NSUInteger)fpp * bpf;
            if (drop > _pending.length) drop = _pending.length;
            [_pending replaceBytesInRange:NSMakeRange(0, drop) withBytes:NULL length:0];
            _pendingFrames = (uint32_t)(_pending.length / bpf);
            if (_pendingFrames > 0) _pendingStartTsUs += (uint64_t)llround((double)fpp * 1e6 / self.sampleRate);
            continue;
        }

        NSData *aac = [NSData dataWithBytes:encoded length:outABL.mBuffers[0].mDataByteSize];
        [out addObject:@{ @"data": aac,
                          @"seq": @(_nextSeq),
                          @"tsUs": @(_pendingStartTsUs) }];
        _nextSeq += 1;
        self.packetsEncoded += 1;

        NSUInteger consume = (NSUInteger)fpp * bpf;
        [_pending replaceBytesInRange:NSMakeRange(0, consume) withBytes:NULL length:0];
        _pendingFrames -= fpp;
        _pendingStartTsUs += (uint64_t)llround((double)fpp * 1e6 / self.sampleRate);
    }
    free(encoded);
    return out;
}

- (NSArray<NSDictionary<NSString *, id> *> *)encodeInterleavedPCM:(NSData *)pcm
                                                           frames:(uint32_t)frames
                                                        startTsUs:(uint64_t)tsUs
                                                            error:(NSError **)error {
    if (!self.prepared && ![self prepareWithError:error]) return nil;
    [self appendInterleavedPCM:pcm frames:frames startTsUs:tsUs];
    return [self drainPacketsWithError:error];
}

- (NSArray<NSDictionary<NSString *, id> *> *)encodeSampleBuffer:(CMSampleBufferRef)sampleBuffer
                                                          error:(NSError **)error {
    if (!sampleBuffer) return @[];
    if (!self.prepared && ![self prepareWithError:error]) return nil;

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
    const AudioStreamBasicDescription *asbd =
        fmt ? CMAudioFormatDescriptionGetStreamBasicDescription(fmt) : NULL;
    uint32_t frames = (uint32_t)CMSampleBufferGetNumSamples(sampleBuffer);
    if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM ||
        !(asbd->mFormatFlags & kAudioFormatFlagIsFloat) ||
        asbd->mChannelsPerFrame != self.channels || frames == 0) {
        self.sampleBuffersDropped += 1;
        if (error) {
            *error = M1AudioErr(M1AudioErrorUnsupportedFormat,
                @"音频 sample buffer 不是目标规格的 float32 LPCM");
        }
        return @[];
    }

    // 时间戳：PTS 若像 epoch 秒就用它（SCK 音频 PTS 通常是主机时间基，不像 epoch）；
    // 否则用到达时刻回推本缓冲时长，保证与视频 capturedAtUs 同一 epoch 时基。
    uint64_t tsUs = 0;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (CMTIME_IS_VALID(pts) && pts.timescale > 0) {
        double sec = CMTimeGetSeconds(pts);
        if (sec > 1.6e9) tsUs = (uint64_t)llround(sec * 1e6);
    }
    double nowMs = [[NSDate date] timeIntervalSince1970] * 1000.0;
    uint64_t arrivalUs = (uint64_t)llround(nowMs * 1000.0);
    uint64_t bufferUs = (uint64_t)llround((double)frames * 1e6 / self.sampleRate);
    if (tsUs == 0) tsUs = arrivalUs > bufferUs ? arrivalUs - bufferUs : arrivalUs;

    // 取 AudioBufferList（可能非交错：每通道一个 buffer）。
    uint8_t storage[sizeof(AudioBufferList) + 2 * sizeof(AudioBuffer)];
    AudioBufferList *abl = (AudioBufferList *)storage;
    abl->mNumberBuffers = 2;
    CMBlockBufferRef block = NULL;
    OSStatus st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer, NULL, abl, sizeof(storage), NULL, NULL,
        kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &block);
    if (st != noErr) {
        self.sampleBuffersDropped += 1;
        if (error) *error = M1AudioErr(M1AudioErrorUnsupportedFormat, @"取 AudioBufferList 失败");
        return @[];
    }

    NSMutableData *pcm = [NSMutableData dataWithLength:(NSUInteger)frames * [self bytesPerFrame]];
    float *dst = pcm.mutableBytes;
    uint32_t ch = self.channels;
    if (abl->mNumberBuffers >= ch && (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved)) {
        // 非交错 → 交错。
        for (uint32_t c = 0; c < ch; c++) {
            const float *src = abl->mBuffers[c].mData;
            size_t avail = abl->mBuffers[c].mDataByteSize / sizeof(float);
            if (!src || avail < frames) { dst = NULL; break; }
            for (uint32_t i = 0; i < frames; i++) dst[i * ch + c] = src[i];
        }
    } else {
        const uint8_t *src = abl->mBuffers[0].mData;
        size_t want = (size_t)frames * [self bytesPerFrame];
        if (!src || abl->mBuffers[0].mDataByteSize < want) dst = NULL;
        else memcpy(dst, src, want);
    }
    if (block) CFRelease(block);
    if (!dst) {
        self.sampleBuffersDropped += 1;
        if (error) *error = M1AudioErr(M1AudioErrorUnsupportedFormat, @"音频缓冲长度不足");
        return @[];
    }

    [self appendInterleavedPCM:pcm frames:frames startTsUs:tsUs];
    return [self drainPacketsWithError:error];
}

@end
