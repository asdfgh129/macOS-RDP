//
//  M1AudioDecoder.m
//  VeilRD — RDPKit
//

#import "M1AudioDecoder.h"
#import <AudioToolbox/AudioToolbox.h>

typedef struct {
    const uint8_t *bytes;
    uint32_t length;
    uint32_t framesPerPacket;
    BOOL supplied;
    AudioStreamPacketDescription desc;   // 必须提供：VBR AAC 无 mBytesPerPacket，缺描述 Fill 返回 !dat
} M1DecCursor;

static OSStatus M1DecInputProc(AudioConverterRef converter,
                               UInt32 *ioNumberDataPackets,
                               AudioBufferList *ioData,
                               AudioStreamPacketDescription **outDesc,
                               void *inUserData) {
    (void)converter;
    M1DecCursor *cur = (M1DecCursor *)inUserData;
    if (cur->supplied || cur->length == 0) {
        *ioNumberDataPackets = 0;
        return noErr;
    }
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 1;
    ioData->mBuffers[0].mData = (void *)cur->bytes;
    ioData->mBuffers[0].mDataByteSize = cur->length;
    cur->desc.mStartOffset = 0;
    cur->desc.mVariableFramesInPacket = cur->framesPerPacket;
    cur->desc.mDataByteSize = cur->length;
    if (outDesc) *outDesc = &cur->desc;
    cur->supplied = YES;
    *ioNumberDataPackets = 1;
    return noErr;
}

@interface M1AudioDecoder () {
    AudioConverterRef _converter;
    AudioStreamBasicDescription _inASBD;
    AudioStreamBasicDescription _outASBD;
}
@property (nonatomic, readwrite) BOOL prepared;
@property (nonatomic, readwrite) P1AudioCodec codec;
@property (nonatomic, readwrite) uint32_t sampleRate;
@property (nonatomic, readwrite) uint32_t channels;
@property (nonatomic, readwrite) uint32_t framesPerPacket;
@property (nonatomic, readwrite) uint64_t packetsDecoded;
@property (nonatomic, readwrite) uint64_t decodeFailures;
@end

@implementation M1AudioDecoder

- (instancetype)init { return [self initWithCodec:P1AudioCodecAACELD sampleRate:48000 channels:2]; }

- (instancetype)initWithCodec:(P1AudioCodec)codec
                   sampleRate:(uint32_t)sampleRate
                     channels:(uint32_t)channels {
    if ((self = [super init])) {
        _codec = codec;
        _sampleRate = sampleRate > 0 ? sampleRate : 48000;
        _channels = channels > 0 ? channels : 2;
        _framesPerPacket = (codec == P1AudioCodecAACLC) ? 1024 : 480;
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
        .mFormatID = (self.codec == P1AudioCodecAACELD) ? kAudioFormatMPEG4AAC_ELD
                                                        : kAudioFormatMPEG4AAC,
        .mChannelsPerFrame = self.channels,
        .mFramesPerPacket = self.framesPerPacket,
    };
    // 输出必须交错：实测非交错 float32 输出在此环境返回 -50。
    _outASBD = (AudioStreamBasicDescription){
        .mSampleRate = (Float64)self.sampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4 * self.channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4 * self.channels,
        .mChannelsPerFrame = self.channels,
        .mBitsPerChannel = 32,
    };

    AudioConverterRef conv = NULL;
    OSStatus st = AudioConverterNew(&_inASBD, &_outASBD, &conv);
    if (st != noErr || !conv) {
        if (error) {
            *error = [NSError errorWithDomain:M1AudioErrorDomain
                                         code:M1AudioErrorConverterCreate
                                     userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"音频解码器创建失败（OSStatus=%d）", (int)st]}];
        }
        return NO;
    }
    _converter = conv;
    self.prepared = YES;
    return YES;
}

- (NSData *)decodePacket:(NSData *)aac frames:(uint32_t *)framesOut error:(NSError **)error {
    if (framesOut) *framesOut = 0;
    if (!self.prepared && ![self prepareWithError:error]) return nil;
    if (aac.length == 0) {
        self.decodeFailures += 1;
        return nil;
    }

    uint32_t cap = self.framesPerPacket;
    NSMutableData *pcm = [NSMutableData dataWithLength:(NSUInteger)cap * self.channels * 4];
    M1DecCursor cursor = { .bytes = aac.bytes, .length = (uint32_t)aac.length,
                           .framesPerPacket = self.framesPerPacket, .supplied = NO };
    AudioBufferList outABL;
    outABL.mNumberBuffers = 1;
    outABL.mBuffers[0].mNumberChannels = self.channels;
    outABL.mBuffers[0].mData = pcm.mutableBytes;
    outABL.mBuffers[0].mDataByteSize = (UInt32)pcm.length;
    // decoder 的 ioOutputDataPacketSize 是「输出帧容量」，不是包数（实测）。
    UInt32 ioPackets = cap;

    OSStatus st = AudioConverterFillComplexBuffer(_converter, M1DecInputProc,
                                                  &cursor, &ioPackets, &outABL, NULL);
    uint32_t bytes = outABL.mBuffers[0].mDataByteSize;
    if (st != noErr || bytes == 0 || bytes > pcm.length) {
        self.decodeFailures += 1;
        if (error) {
            *error = [NSError errorWithDomain:M1AudioErrorDomain
                                         code:M1AudioErrorDecodeFailed
                                     userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"音频解码失败（OSStatus=%d bytes=%u）", (int)st, bytes]}];
        }
        return nil;
    }
    [pcm setLength:bytes];
    self.packetsDecoded += 1;
    if (framesOut) *framesOut = bytes / (self.channels * 4);
    return pcm;
}

@end
