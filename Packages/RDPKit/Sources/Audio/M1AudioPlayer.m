//
//  M1AudioPlayer.m
//  VeilRD — RDPKit
//

#import "M1AudioPlayer.h"
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#import <os/lock.h>
#import <string.h>

static OSStatus M1AudioRenderProc(void *inRefCon,
                                  AudioUnitRenderActionFlags *ioActionFlags,
                                  const AudioTimeStamp *inTimeStamp,
                                  UInt32 inBusNumber,
                                  UInt32 inNumberFrames,
                                  AudioBufferList *ioData);

@interface M1AudioPlayer () {
    AudioUnit _unit;
    os_unfair_lock _lock;
    NSMutableData *_fifo;
    uint32_t _maxFifoBytes;
}
@property (nonatomic, readwrite) BOOL running;
@property (nonatomic, readwrite) uint32_t sampleRate;
@property (nonatomic, readwrite) uint32_t channels;
@property (nonatomic, readwrite) uint64_t framesPlayed;
@property (nonatomic, readwrite) uint64_t enqueuedFrames;
@property (nonatomic, readwrite) uint64_t droppedFrames;
@property (nonatomic, readwrite) uint64_t underrunFrames;
- (void)renderInto:(AudioBufferList *)ioData frames:(UInt32)frames;
@end

@implementation M1AudioPlayer

- (instancetype)init { return [self initWithSampleRate:48000 channels:2]; }

- (instancetype)initWithSampleRate:(uint32_t)sampleRate channels:(uint32_t)channels {
    if ((self = [super init])) {
        _sampleRate = sampleRate > 0 ? sampleRate : 48000;
        _channels = channels > 0 ? channels : 2;
        _lock = OS_UNFAIR_LOCK_INIT;
        _fifo = [NSMutableData data];
        _maxFifoBytes = (uint32_t)(self.sampleRate * self.channels * 4 / 5);   // 200ms
    }
    return self;
}

- (void)dealloc { [self stop]; }

- (uint32_t)bytesPerFrame { return 4 * self.channels; }

- (BOOL)startWithError:(NSError **)error {
    if (self.running) return YES;
    if (error) *error = nil;

    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_DefaultOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) {
        if (error) *error = [NSError errorWithDomain:M1AudioErrorDomain code:M1AudioErrorPlayerFailed
                                            userInfo:@{NSLocalizedDescriptionKey: @"找不到默认输出 AudioUnit"}];
        return NO;
    }
    AudioUnit unit = NULL;
    OSStatus st = AudioComponentInstanceNew(comp, &unit);
    if (st != noErr || !unit) {
        if (error) *error = [NSError errorWithDomain:M1AudioErrorDomain code:M1AudioErrorPlayerFailed
                                            userInfo:@{NSLocalizedDescriptionKey:
            [NSString stringWithFormat:@"创建输出 AudioUnit 失败（OSStatus=%d）", (int)st]}];
        return NO;
    }

    AudioStreamBasicDescription asbd = {
        .mSampleRate = (Float64)self.sampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4 * self.channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4 * self.channels,
        .mChannelsPerFrame = self.channels,
        .mBitsPerChannel = 32,
    };
    st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                              kAudioUnitScope_Input, 0, &asbd, sizeof(asbd));
    if (st == noErr) {
        AURenderCallbackStruct cb = { M1AudioRenderProc, (__bridge void *)self };
        st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                  kAudioUnitScope_Input, 0, &cb, sizeof(cb));
    }
    if (st == noErr) st = AudioUnitInitialize(unit);
    if (st == noErr) st = AudioOutputUnitStart(unit);
    if (st != noErr) {
        AudioComponentInstanceDispose(unit);
        if (error) *error = [NSError errorWithDomain:M1AudioErrorDomain code:M1AudioErrorPlayerFailed
                                            userInfo:@{NSLocalizedDescriptionKey:
            [NSString stringWithFormat:@"输出设备启动失败（OSStatus=%d，可能无音频输出设备）", (int)st]}];
        return NO;
    }

    _unit = unit;
    self.running = YES;
    return YES;
}

- (void)stop {
    if (_unit) {
        AudioOutputUnitStop(_unit);
        AudioUnitUninitialize(_unit);
        AudioComponentInstanceDispose(_unit);
        _unit = NULL;
    }
    self.running = NO;
    os_unfair_lock_lock(&_lock);
    [_fifo setLength:0];
    os_unfair_lock_unlock(&_lock);
}

- (void)enqueuePCM:(NSData *)pcm frames:(uint32_t)frames {
    if (!self.running || frames == 0 || !pcm) return;
    NSUInteger want = (NSUInteger)frames * [self bytesPerFrame];
    if (pcm.length < want) return;
    if (pcm.length > want) pcm = [pcm subdataWithRange:NSMakeRange(0, want)];

    os_unfair_lock_lock(&_lock);
    [_fifo appendData:pcm];
    self.enqueuedFrames += frames;
    if (_fifo.length > _maxFifoBytes) {
        NSUInteger excess = _fifo.length - _maxFifoBytes;
        excess -= excess % [self bytesPerFrame];
        [_fifo replaceBytesInRange:NSMakeRange(0, excess) withBytes:NULL length:0];
        self.droppedFrames += excess / [self bytesPerFrame];
    }
    os_unfair_lock_unlock(&_lock);
}

// 实时线程：只做拷贝与计数，不加锁以外的工作。
- (void)renderInto:(AudioBufferList *)ioData frames:(UInt32)frames {
    uint32_t bpf = [self bytesPerFrame];
    NSUInteger want = (NSUInteger)frames * bpf;
    os_unfair_lock_lock(&_lock);
    NSUInteger avail = _fifo.length;
    NSUInteger take = MIN(avail, want);
    take -= take % bpf;
    const uint8_t *src = _fifo.bytes;
    for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
        AudioBuffer *buf = &ioData->mBuffers[b];
        if (!buf->mData) continue;
        // 交错格式下所有输出落在第 0 个 buffer；多 buffer 时按通道摊分的情况不支持。
        NSUInteger copy = (b == 0) ? MIN(take, buf->mDataByteSize) : 0;
        if (copy > 0) memcpy(buf->mData, src, copy);
        memset((uint8_t *)buf->mData + copy, 0, buf->mDataByteSize - copy);
    }
    if (take > 0) [_fifo replaceBytesInRange:NSMakeRange(0, take) withBytes:NULL length:0];
    os_unfair_lock_unlock(&_lock);

    if (take < want) self.underrunFrames += (want - take) / bpf;
    if (take > 0) self.framesPlayed += take / bpf;
}

@end

static OSStatus M1AudioRenderProc(void *inRefCon,
                                  AudioUnitRenderActionFlags *ioActionFlags,
                                  const AudioTimeStamp *inTimeStamp,
                                  UInt32 inBusNumber,
                                  UInt32 inNumberFrames,
                                  AudioBufferList *ioData) {
    (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;
    M1AudioPlayer *player = (__bridge M1AudioPlayer *)inRefCon;
    if (player) [player renderInto:ioData frames:inNumberFrames];
    return noErr;
}
