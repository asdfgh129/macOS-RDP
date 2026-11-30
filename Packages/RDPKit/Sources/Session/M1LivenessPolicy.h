//
//  M1LivenessPolicy.h
//  VeilRD — RDPKit
//
//  控制面静默看门狗的判定纯函数。从 M1StreamSession 定时器里抽出来，
//  供单测覆盖；行为与 11-29 修复后的口径一致（RESULTS §5.50 D）。
//

#import <Foundation/Foundation.h>

// 建屏宽限：显示事务（建虚拟屏 / 守护握手）会独占控制交付队列 8–10s，
// 定时器真正执行时「会话年龄」可能已过固定宽限，但最后一条已交付控制消息
// 仍落在启动后 20s 内，此时不能判静默。
static inline BOOL M1LivenessInStartGrace(double streamStartMs, double lastControlArrivalMs) {
    return streamStartMs > 0 && lastControlArrivalMs - streamStartMs < 20000;
}

// 是否判定控制面静默失效：未进入 STREAMING / 从未收到控制消息 / 仍在建屏宽限 → 不判；
// 否则静默超过阈值即判死。
static inline BOOL M1LivenessShouldAbort(BOOL streaming, double nowMs,
                                         double streamStartMs,
                                         double lastControlArrivalMs,
                                         double thresholdMs) {
    if (!streaming || lastControlArrivalMs <= 0) return NO;
    if (M1LivenessInStartGrace(streamStartMs, lastControlArrivalMs)) return NO;
    return nowMs - lastControlArrivalMs > thresholdMs;
}
