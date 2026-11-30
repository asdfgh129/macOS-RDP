//
//  M1AudioChannel.h
//  VeilRD — RDPKit
//
//  FR-11（M4.2）音频下行通道编排：
//    · M1AudioHostChannel：SCK 音频 sample buffer → AAC-ELD 编码 → 'A' datagram（C1），
//      并按 PROTOCOL §3.3 上报 feature-status{opening/active/failed}（失败只降级）。
//    · M1AudioClientChannel：拨 rdp1-audio 子连接 → 收 'A' → 抖动缓冲 → 解码 → 播放；
//      子连接失败按 1s/2s/4s 退避重拨，不掀会话（D-26）。
//
//  'A' 包头与载荷由 ProtocolCodec P1PackAudioPacket/P1UnpackAudioPacket 负责；
//  本层只做通道生命周期、时间戳与播放调度（playAt = tsUs − clockOffset + target + delay）。
//

#ifndef M1AudioChannel_h
#define M1AudioChannel_h

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import "M1QuicTransport.h"
#import "ProtocolCodec.h"

NS_ASSUME_NONNULL_BEGIN

@class M1StreamNode;

#pragma mark - Host

@interface M1AudioHostChannel : NSObject

- (instancetype)initWithTransport:(M1QuicTransport *)transport;

// state ∈ opening/active/failed（PROTOCOL §3.3 子集）；agent 接到 M1ControlSession 上。
@property (nonatomic, copy, nullable) void (^onFeatureStatus)(NSString *state, NSString * _Nullable detail);

// 准备编码器；失败返回 NO 并已上报 failed（调用方可保留连接等下次重试）。
- (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;

// 采集串行队列上调用；sampleBuffer 仅回调期间有效。
- (void)handleAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer;
// 诊断/自检入口：直接喂交错 float32 PCM（绕过 SCK），生成 'A' 包走同一发送路径。
- (void)handleInterleavedPCM:(NSData *)pcm frames:(uint32_t)frames startTsUs:(uint64_t)tsUs;
- (void)stop;

@property (nonatomic, readonly, getter=isActive) BOOL active;
@property (nonatomic, readonly) P1AudioCodec codec;
@property (nonatomic, readonly) uint32_t framesPerPacket;
@property (nonatomic, readonly) uint64_t packetsSent;
@property (nonatomic, readonly) uint64_t sendFailures;
@property (nonatomic, readonly) uint64_t encodedBytes;
@property (nonatomic, readonly) uint64_t encodedPackets;

@end

#pragma mark - Client

@interface M1AudioClientChannel : NSObject <M1QuicTransportDelegate>

// node 必须是已 STREAMING 的 M1StreamNode（取 host/port/身份/钉死指纹拨 C1；
// clockOffsetUs 从 node.session 读取，未同步时按 0 处理——同机环回仍可播）。
- (instancetype)initWithNode:(M1StreamNode *)node;

// 额外播放延迟（A/V 校准，±200ms 截断；正数 = 更晚播放）。
@property (nonatomic, assign) double audioDelayMs;

// 自检可关本机播放（仍解码、计数），避免测试机突然出声。默认 YES。
@property (nonatomic, assign) BOOL playbackEnabled;

// 本地诊断：opening（开拨）/ active（子连接 ready）/ failed（重拨耗尽）。
@property (nonatomic, copy, nullable) void (^onStateChange)(NSString *state, NSString * _Nullable detail);

- (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;
- (void)stop;

@property (nonatomic, readonly, getter=isActive) BOOL active;
@property (nonatomic, readonly) BOOL playing;              // 播放器已启动
@property (nonatomic, readonly) double targetBufferMs;     // 抖动缓冲当前目标
@property (nonatomic, readonly) uint64_t retryAttempts;
@property (nonatomic, readonly) uint64_t datagramsReceived;
@property (nonatomic, readonly) uint64_t packetsRejected;  // 畸形/非白名单 codec
@property (nonatomic, readonly) uint64_t packetsLost;      // 按 seq 缺口估计
@property (nonatomic, readonly) uint64_t packetsDecoded;
@property (nonatomic, readonly) uint64_t lateDrops;
@property (nonatomic, readonly) uint64_t underruns;
@property (nonatomic, readonly) uint64_t playoutFrames;
@property (nonatomic, readonly) uint64_t duplicatePackets;

@end

NS_ASSUME_NONNULL_END

#endif /* M1AudioChannel_h */
