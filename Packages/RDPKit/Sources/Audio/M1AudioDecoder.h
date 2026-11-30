//
//  M1AudioDecoder.h
//  VeilRD — RDPKit
//
//  FR-11（M4.2）客户端音频解码：'A' 包载荷 → AudioToolbox AudioConverter → PCM。
//  输出固定为交错 float32 LPCM（实测非交错输出在此环境下返回 -50）。
//  解码器不需要 magic cookie（ELD/LC 均可无 cookie 解出）。
//
//  线程：非线程安全，调用方须串行（Client 音频调度队列）。
//

#ifndef M1AudioDecoder_h
#define M1AudioDecoder_h

#import <Foundation/Foundation.h>
#import "M1AudioEncoder.h"   // M1AudioErrorDomain / M1AudioErrorCode

NS_ASSUME_NONNULL_BEGIN

@interface M1AudioDecoder : NSObject

- (instancetype)initWithCodec:(P1AudioCodec)codec
                   sampleRate:(uint32_t)sampleRate
                     channels:(uint32_t)channels;
- (instancetype)init;   // AAC-ELD 48000/2

- (BOOL)prepareWithError:(NSError * _Nullable * _Nullable)error;
- (void)invalidate;

@property (nonatomic, readonly) BOOL prepared;
@property (nonatomic, readonly) P1AudioCodec codec;
@property (nonatomic, readonly) uint32_t sampleRate;
@property (nonatomic, readonly) uint32_t channels;
@property (nonatomic, readonly) uint32_t framesPerPacket;

@property (nonatomic, readonly) uint64_t packetsDecoded;
@property (nonatomic, readonly) uint64_t decodeFailures;

// 解一包。成功返回交错 float32 PCM（framesPerPacket × channels × 4 字节），
// framesOut 为实际帧数；失败返回 nil 并计数（坏包只丢该包，由播放侧 PLC 掩盖）。
- (nullable NSData *)decodePacket:(NSData *)aac
                           frames:(uint32_t * _Nullable)framesOut
                            error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END

#endif /* M1AudioDecoder_h */
