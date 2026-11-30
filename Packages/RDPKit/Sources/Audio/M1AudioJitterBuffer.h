//
//  M1AudioJitterBuffer.h
//  VeilRD — RDPKit
//
//  FR-11（M4.2）客户端抖动缓冲（PROTOCOL.md §4.2 / M4-DESIGN §5.4）：
//  C1 上音频包按 10ms 节奏到达，WAN 下会抖动/乱序。缓冲把「到达顺序」还原成
//  「采集时刻顺序」，按 playAt = tsUs - clockOffsetUs + targetMs + audioDelayMs 播放。
//
//  纯内存 + 注入时间（调用方给 now/arrival），无定时器/音频设备依赖，可单测。
//  目标缓冲 20ms 起，按到达抖动 EWMA 自适应到 20–80ms，硬上限 120ms；
//  超上限丢最旧（droppedOverflow），迟到过容差的帧丢弃（lateDrops），
//  丢包不做 FEC，由播放侧用 PLC（重复上一帧衰减/静音）掩盖。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// AAC-ELD 10ms 一帧；抖动缓冲用它换算「缓冲时长」。
extern const double M1AudioFrameDurationMs;

@interface M1AudioJitterBuffer : NSObject

// 默认 20 / 80 / 120ms。targetMs 只在 [min,max] 内自适应。
- (instancetype)initWithMinTargetMs:(double)minMs
                        maxTargetMs:(double)maxMs
                          hardCapMs:(double)capMs NS_DESIGNATED_INITIALIZER;
- (instancetype)init;

@property (nonatomic, readonly) double targetMs;      // 当前目标（自适应）
@property (nonatomic, readonly) double jitterMs;      // 到达抖动 EWMA（相对采集节奏）
@property (nonatomic, readonly) NSUInteger count;     // 队列中待播帧数
@property (nonatomic, readonly) double maxQueueMs;    // 观测到的最大缓冲时长

@property (nonatomic) double lateToleranceMs;         // 默认 50：到点时已超过播放时刻这么多即丢
@property (nonatomic, readonly) uint64_t enqueued;
@property (nonatomic, readonly) uint64_t duplicates;  // 同 seq 或已播过的 seq
@property (nonatomic, readonly) uint64_t droppedOverflow;
@property (nonatomic, readonly) uint64_t lateDrops;
@property (nonatomic, readonly) uint64_t underruns;   // 播放侧要帧时缓冲为空（played>0 后计）
@property (nonatomic, readonly) uint64_t played;

// 入队。arrivalMs 为本地单调毫秒（同一时基），seq 单调递增。
- (void)enqueuePayload:(NSData *)payload
                   seq:(uint32_t)seq
                  tsUs:(uint64_t)tsUs
             arrivalMs:(double)arrivalMs;

// 清空（编码器重建/discontinuity/暂停恢复）。
- (void)flush;

// 取一帧到点可播的数据；没有到点的帧返回 nil。
// playAt = tsUs - clockOffsetUs + targetMs*1000 + delayMs*1000（本地 epoch 微秒）。
- (nullable NSData *)dequeueDueAtLocalUs:(uint64_t)nowLocalUs
                           clockOffsetUs:(int64_t)clockOffsetUs
                                 delayMs:(double)delayMs;

// 下一帧预计播放时刻（本地 epoch 微秒）；空队列返回 0。
- (uint64_t)nextPlayTimeAtLocalUs:(uint64_t)nowLocalUs
                    clockOffsetUs:(int64_t)clockOffsetUs
                          delayMs:(double)delayMs;

@end

NS_ASSUME_NONNULL_END
