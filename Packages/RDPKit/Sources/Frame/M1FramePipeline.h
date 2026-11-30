//
//  M1FramePipeline.h
//  M1-Skeleton
//
//  帧管线编排（D-10）：SCK 采集 → VT H.264 编码 → 协议分片 → datagram 投递。
//  这是 Host 侧帧通道的唯一对外入口，上层（M1SessionCoordinator / RDPApp）只跟它打交道。
//
//  启动顺序（有意为之）：
//    capture.start → 读实际像素尺寸 → encoder.start(该尺寸) → 开始转发
//  采集先于编码启动，是因为 HiDPI 屏的真实像素尺寸只有 SCK 告诉我们才准；
//  启动瞬间到达的帧因编码器尚未就绪会被丢弃，属预期行为并计入 stats。
//

#ifndef M1FramePipeline_h
#define M1FramePipeline_h

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "M1PipelineTypes.h"
#import "M1DatagramSink.h"
#import "M1CapturePipeline.h"
#import "M1VideoEncoder.h"
#import "M1FrameSender.h"

NS_ASSUME_NONNULL_BEGIN

@interface M1FramePipelineConfig : NSObject
@property (nonatomic, assign) int32_t targetFps;            // 默认 20
@property (nonatomic, assign) double bitsPerPixel;          // 默认 0.12
@property (nonatomic, assign) int32_t maxBitrate;           // 0 = 按 bpp 推导
@property (nonatomic, assign) double keyframeIntervalSec;   // 默认 2.0
@property (nonatomic, assign) BOOL showsCursor;             // 默认 NO
// M4.2：随该屏的 SCK 流一并采集系统音频（同一次屏幕录制授权）。
// 只应在一块屏的管线上开启——多开会在 SCK 侧重复采同一份系统音频。
@property (nonatomic, assign) BOOL capturesAudio;           // 默认 NO
// >0 时降采样到该像素尺寸；0 = 屏幕原始尺寸。用于对齐 D-10 的 1080p 目标档。
@property (nonatomic, assign) int32_t outputWidth;
@property (nonatomic, assign) int32_t outputHeight;
// 0=auto 1=best（默认）2=nominal；排查虚拟屏 High-DPI 采集帧率用。
@property (nonatomic, assign) NSInteger captureResolution;
@end

@interface M1FramePipelineStats : NSObject
@property (nonatomic, readonly) uint64_t framesCaptured;
@property (nonatomic, readonly) uint64_t framesEncoded;
@property (nonatomic, readonly) uint64_t framesSent;
@property (nonatomic, readonly) uint64_t framesDroppedBeforeEncoder;
@property (nonatomic, readonly) uint64_t encodeFailures;
@property (nonatomic, readonly) uint64_t sendFailures;
@property (nonatomic, readonly) uint64_t keyframes;
@property (nonatomic, readonly) uint64_t payloadBytesSent;
@property (nonatomic, readonly) uint64_t fragmentsSent;
@property (nonatomic, readonly) double firstFrameLatencyMs;
// 编码器 VTCompressionSessionCreate+Prepare 的耗时。预热是否生效看这一项。
@property (nonatomic, readonly) double encoderSessionCreateMs;
- (NSString *)summary;
@end

@interface M1FramePipeline : NSObject

- (instancetype)initWithDisplayID:(CGDirectDisplayID)displayID
                           config:(M1FramePipelineConfig *)config
                             sink:(id<M1DatagramSink>)sink
                          onError:(void (^ _Nullable)(NSError *error))onError;

- (BOOL)start:(NSError * _Nullable * _Nullable)error;
- (void)stop;

// 请求下一帧关键帧（接收端丢帧后调用）。
- (void)requestKeyframe;

// 系统音频样本（capturesAudio=YES 时）：在采集串行队列回调，sampleBuffer 仅回调期间有效。
// 必须在 start 之前设置。
@property (nonatomic, copy, nullable) void (^onAudioSample)(CMSampleBufferRef sampleBuffer);

@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) CGDirectDisplayID displayID;   // 采集源屏（帧头里同值）
@property (nonatomic, readonly) int32_t pixelWidth;
@property (nonatomic, readonly) int32_t pixelHeight;
@property (nonatomic, readonly) uint32_t nextFrameSeq;
@property (nonatomic, readonly) M1FramePipelineStats *stats;
// 发送器：跨公网时用于开启分片冗余（见 M1FrameSender.keyframeCopies）。
@property (nonatomic, readonly) M1FrameSender *sender;

@end

NS_ASSUME_NONNULL_END

#endif /* M1FramePipeline_h */
