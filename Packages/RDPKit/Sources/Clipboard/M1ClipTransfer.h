//
//  M1ClipTransfer.h
//  VeilRD — RDPKit
//
//  C2 剪贴板的可靠传输层（D-31）：C2 是专用 `rdp1-clip` datagram 连接，
//  Network.framework 的共享 listener 无法按 ALPN 单独切成流模式，故在应用层
//  用 'K' 分片 + 64-bit SACK 确认做「整条 CB 消息」的可靠投递：
//    · 发送端：单条在飞（新消息顶掉旧消息，最新值即真值），窗口 128 片，
//      超时重传（RTO 200ms 起、翻倍至 1.6s），令牌桶限速 ≤4 msg/s、≤8 MiB/s；
//    · 接收端：按 transferID 归并，乱序到达先缓存，收齐后拼 CB 帧交付；
//      每收一批分片回一次 ACK（≥5ms 间隔），末片到达立刻回全量 ACK。
//
//  线程模型：外部方法可从任意线程调用，内部全部转到私有串行队列。
//

#ifndef M1ClipTransfer_h
#define M1ClipTransfer_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 发送回调：在传输队列上调用；返回 NO 视为本片发送失败（计入 sendFailures，稍后重传）。
typedef BOOL (^M1ClipSendBlock)(NSData *datagram);

@interface M1ClipTransfer : NSObject

- (instancetype)initWithSendBlock:(M1ClipSendBlock)sendBlock;
- (instancetype)init NS_UNAVAILABLE;

// 收到完整一条 CB 消息（已通过 P1UnpackClipMessage 校验之外的整帧，含 8B 头）。
@property (nonatomic, copy, nullable) void (^onMessageReceived)(NSData *message);
// 本端消息被对端确认收齐（全部 SACK 置位）。
@property (nonatomic, copy, nullable) void (^onMessageDelivered)(NSUInteger bytes);

// message 必须是 P1PackClipMessage 产出的整帧；超过 8 MiB / 空消息返回 NO。
// 已有在飞消息时直接顶掉（latest-wins），并计入 messagesSuperseded。
- (BOOL)enqueueMessage:(NSData *)message error:(NSError * _Nullable * _Nullable)error;

// 收到一条 'K' datagram（channel 负责从 transport 转发进来）。
- (void)handleDatagram:(NSData *)datagram;

// 停掉定时器并清空状态（子连接断开/会话结束时调用）。
- (void)stop;

@property (readonly) uint64_t messagesEnqueued;
@property (readonly) uint64_t messagesSuperseded;   // 被更新消息顶掉的条数
@property (readonly) uint64_t messagesDelivered;
@property (readonly) uint64_t messagesReceived;
@property (readonly) uint64_t fragmentsSent;
@property (readonly) uint64_t fragmentsRetransmitted;
@property (readonly) uint64_t sendFailures;
@property (readonly) uint64_t datagramsRejected;    // 畸形/未知 transferID
@property (readonly) uint64_t acksSent;
@property (readonly) NSUInteger inFlightFragments;  // 当前在飞未确认片数

@end

NS_ASSUME_NONNULL_END

#endif /* M1ClipTransfer_h */
