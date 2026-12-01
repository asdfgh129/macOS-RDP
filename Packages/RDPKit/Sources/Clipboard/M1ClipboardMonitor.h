//
//  M1ClipboardMonitor.h
//  VeilRD — RDPKit
//
//  NSPasteboard 文本监视与防回环（M4.3，D-29）：
//    · 200ms 轮询 generalPasteboard.changeCount，只在变化时读取；
//    · 只同步 NSPasteboardTypeString；concealed/transient/auto-generated/1Password
//      标记与文件类型一律跳过（Q-08：只同步 text/plain）；
//    · 最近 8 条内容 SHA-256 去重：远端写板后自身轮询看到同哈希即跳过（防环）。
//
//  线程模型：私有串行队列；onLocalText 在该队列回调，调用方自行切换。
//  macOS 15+ 首次读板可能触发系统「允许访问剪贴板」提示（A-11）：读失败按无变化处理，
//  此时只保留远端→本地单向同步，不视为错误。
//

#ifndef M1ClipboardMonitor_h
#define M1ClipboardMonitor_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface M1ClipboardMonitor : NSObject

- (instancetype)init;

// 本地出现新的、允许同步的文本（在监视队列上回调）。
@property (nonatomic, copy, nullable) void (^onLocalText)(NSString *text);
// 本地文本被跳过（reason: sensitive/oversize）。
@property (nonatomic, copy, nullable) void (^onSkipped)(NSString *reason);

@property (nonatomic, assign) uint32_t pollIntervalMs;   // 默认 200
@property (nonatomic, assign) NSUInteger maxBytes;       // 默认 8 MiB（UTF-8）

- (void)start;   // 记录当前 changeCount 后开始轮询（不回溯同步已有内容）
- (void)stop;

// 收到远端文本：记哈希后写入通用剪贴板；空串/超限忽略并返回 NO。
- (BOOL)applyRemoteText:(NSString *)text;

// 纯逻辑入口（单测用）：给定类型列表是否属于「不同步」的敏感/文件剪贴板。
+ (BOOL)typesExcluded:(NSArray<NSString *> * _Nullable)types;

@property (readonly) uint64_t textsDetected;
@property (readonly) uint64_t textsSkippedSensitive;
@property (readonly) uint64_t textsSkippedOversize;
@property (readonly) uint64_t textsSkippedEmpty;
@property (readonly) uint64_t textsSkippedLoop;
@property (readonly) uint64_t remoteApplies;

@end

NS_ASSUME_NONNULL_END

#endif /* M1ClipboardMonitor_h */
