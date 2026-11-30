//
//  M1AudioEncoder.h
//  VeilRD — RDPKit
//
//  FR-11（M4.2）主机侧音频编码：AudioToolbox AudioConverter → AAC。
//  首选 AAC-ELD 48kHz 立体声、480 帧/包（10ms，128kbps 目标档）；
//  ELD 不可用时降 AAC-LC（1024 帧/包 ≈21.3ms），codec 字段如实上报。
//
//  输入：SCK 音频 sample buffer（LPCM，float32 非交错最常见），或测试用的
//  交错 float32 PCM（encodeInterleavedPCM:frames:startTsUs:error:）。
//  内部按帧长攒包（跨 sample buffer 的余量会被保留），输出每包带 seq/tsUs——
//  seq 从 0 单调递增，tsUs 是采集时刻（epoch 微秒），按 10ms（ELD）或实际帧长推进。
//
//  线程：非线程安全，调用方须串行（Host 侧在采集串行队列上调用）。
//

#ifndef M1AudioEncoder_h
#define M1AudioEncoder_h

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import "ProtocolCodec.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString * const M1AudioErrorDomain;

typedef NS_ENUM(NSInteger, M1AudioErrorCode) {
    M1AudioErrorConverterCreate = 1,
    M1AudioErrorUnsupportedFormat,
    M1AudioErrorEncodeFailed,
    M1AudioErrorPlayerFailed,
    M1AudioErrorDecodeFailed,
};

@interface M1AudioEncoder : NSObject

- (instancetype)initWithSampleRate:(uint32_t)sampleRate
                          channels:(uint32_t)channels;   // 默认 48000 / 2
- (instancetype)init;

// 创建 AudioConverter（ELD，失败再试 LC）。已就绪时直接返回 YES。
- (BOOL)prepareWithError:(NSError * _Nullable * _Nullable)error;
- (void)invalidate;

@property (nonatomic, readonly) BOOL prepared;
@property (nonatomic, readonly) uint32_t sampleRate;
@property (nonatomic, readonly) uint32_t channels;
@property (nonatomic, readonly) uint32_t framesPerPacket;   // ELD=480，LC=1024
@property (nonatomic, readonly) P1AudioCodec codec;         // 实际启用

// 把 SCK 音频 sample buffer 编码成若干包。返回 @{@"data":NSData, @"seq":@(n), @"tsUs":@(n)}。
// 时间戳优先用 sample buffer 的 PTS（若像 epoch 秒）；否则按到达时刻回推缓冲时长。
- (nullable NSArray<NSDictionary<NSString *, id> *> *)encodeSampleBuffer:(CMSampleBufferRef)sampleBuffer
                                                                   error:(NSError * _Nullable * _Nullable)error;

// 测试/备用入口：交错 float32 PCM。
- (nullable NSArray<NSDictionary<NSString *, id> *> *)encodeInterleavedPCM:(NSData *)pcm
                                                                    frames:(uint32_t)frames
                                                                 startTsUs:(uint64_t)tsUs
                                                                     error:(NSError * _Nullable * _Nullable)error;

@property (nonatomic, readonly) uint64_t packetsEncoded;
@property (nonatomic, readonly) uint64_t encodeFailures;
@property (nonatomic, readonly) uint64_t sampleBuffersDropped;   // 非 LPCM/超规格

@end

NS_ASSUME_NONNULL_END

#endif /* M1AudioEncoder_h */
