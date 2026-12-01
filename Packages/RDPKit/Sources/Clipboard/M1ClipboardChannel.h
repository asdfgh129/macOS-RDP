//
//  M1ClipboardChannel.h
//  VeilRD — RDPKit
//
//  FR-11（M4.3）文本剪贴板双向同步：
//    · M1ClipboardHostChannel：接 host 侧入站 `rdp1-clip` 子连接，本地文本 → CB 帧 →
//      'K' 分片（M1ClipTransfer）下行；对端文本上来后经 onRemoteText 交回 agent 写板。
//    · M1ClipboardClientChannel：拨 `rdp1-clip` 子连接，逻辑对称；子连接失败按
//      1s/2s/4s 退避重拨，只降级不掀会话（D-26）。
//
//  可靠传输不依赖 QUIC 流：共享 listener 无法按 ALPN 切流模式（D-31），
//  分片/确认由 M1ClipTransfer 在 datagram 上自建；CB 帧与 'K' 包由 ProtocolCodec 负责。
//

#ifndef M1ClipboardChannel_h
#define M1ClipboardChannel_h

#import <Foundation/Foundation.h>
#import "M1QuicTransport.h"

NS_ASSUME_NONNULL_BEGIN

@class M1StreamNode;

#pragma mark - Host

@interface M1ClipboardHostChannel : NSObject

- (instancetype)initWithTransport:(M1QuicTransport *)transport;
- (instancetype)init NS_UNAVAILABLE;

// state ∈ opening/active/failed；agent 接到 M1ControlSession 上（失败只降级）。
@property (nonatomic, copy, nullable) void (^onFeatureStatus)(NSString *state, NSString * _Nullable detail);
// 对端完整文本（UTF-8 校验通过）；在通道串行队列上回调，调用方自行切队列写板。
@property (nonatomic, copy, nullable) void (^onRemoteText)(NSString *text);

- (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;
// 本地文本入队（空串/超 8 MiB 忽略并计数）；只应在 active 后调用。
- (void)sendLocalText:(NSString *)text;
// 入站子连接 datagram（M1StreamSession.onAuxDatagram 转发）。
- (void)handleDatagram:(NSData *)datagram;
- (void)stop;

@property (nonatomic, readonly, getter=isActive) BOOL active;
@property (readonly) uint64_t textsSent;        // 入队条数
@property (readonly) uint64_t textsReceived;
@property (readonly) uint64_t messagesDelivered;
@property (readonly) uint64_t messagesReceived;
@property (readonly) uint64_t sendFailures;
@property (readonly) uint64_t textsRejected;    // 空/超限/非法 UTF-8

@end

#pragma mark - Client

@interface M1ClipboardClientChannel : NSObject <M1QuicTransportDelegate>

// node 必须是已 STREAMING 的 M1StreamNode。
- (instancetype)initWithNode:(M1StreamNode *)node;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, copy, nullable) void (^onStateChange)(NSString *state, NSString * _Nullable detail);
@property (nonatomic, copy, nullable) void (^onRemoteText)(NSString *text);

- (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;
- (void)sendLocalText:(NSString *)text;
- (void)stop;

@property (nonatomic, readonly, getter=isActive) BOOL active;
@property (nonatomic, readonly) uint64_t retryAttempts;
@property (readonly) uint64_t textsSent;
@property (readonly) uint64_t textsReceived;
@property (readonly) uint64_t messagesDelivered;
@property (readonly) uint64_t messagesReceived;
@property (readonly) uint64_t sendFailures;
@property (readonly) uint64_t textsRejected;

@end

NS_ASSUME_NONNULL_END

#endif /* M1ClipboardChannel_h */
