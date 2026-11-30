//
//  M1AudioPlayer.h
//  VeilRD — RDPKit
//
//  FR-11（M4.2）客户端 PCM 播放：AudioUnit DefaultOutput，48 kHz 立体声交错 float32。
//  上游（解码 + 抖动缓冲调度）按 10ms 节奏 enqueuePCM:frames:，渲染回调从 FIFO 取；
//  欠载补零（PLC-lite：静音，不做波形外推），并计入 underrunFrames。
//
//  FIFO 上限 200ms：远端节奏异常时丢最旧数据，避免播放延迟越拖越大。
//  线程：enqueue 可在任意线程；渲染回调在实时线程，内部用 unfair lock 保护。
//

#ifndef M1AudioPlayer_h
#define M1AudioPlayer_h

#import <Foundation/Foundation.h>
#import "M1AudioEncoder.h"   // M1AudioErrorDomain / M1AudioErrorCode

NS_ASSUME_NONNULL_BEGIN

@interface M1AudioPlayer : NSObject

- (instancetype)initWithSampleRate:(uint32_t)sampleRate channels:(uint32_t)channels;
- (instancetype)init;   // 48000/2

// 打开默认输出设备并开始渲染。无声卡/无输出设备时返回 NO（音视频应继续，仅音频降级）。
- (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;
- (void)stop;

@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) uint32_t sampleRate;
@property (nonatomic, readonly) uint32_t channels;

// pcm 为交错 float32，长度必须 = frames × channels × 4。
- (void)enqueuePCM:(NSData *)pcm frames:(uint32_t)frames;

@property (nonatomic, readonly) uint64_t framesPlayed;
@property (nonatomic, readonly) uint64_t enqueuedFrames;
@property (nonatomic, readonly) uint64_t droppedFrames;     // FIFO 超上限丢弃
@property (nonatomic, readonly) uint64_t underrunFrames;    // 渲染时补零的帧数

@end

NS_ASSUME_NONNULL_END

#endif /* M1AudioPlayer_h */
