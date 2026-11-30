//
//  音频抖动缓冲（M1AudioJitterBuffer）单测：纯内存 + 注入时间，不建链、不开音频设备。
//  覆盖 PROTOCOL §4.2 / M4-DESIGN §5.4 的排期口径：20–80ms 自适应、120ms 硬上限、
//  playAt = tsUs − clockOffsetUs + target + audioDelayMs、迟到/重复/欠载计数。
//

#import <Foundation/Foundation.h>
#import "M1AudioJitterBuffer.h"

static int gPass = 0, gFail = 0;
static void OK(BOOL cond, const char *name) {
    if (cond) { gPass++; printf("[PASS] %s\n", name); }
    else { gFail++; printf("[FAIL] %s\n", name); }
}

// 本地 epoch 基准（µs）。offset=0 时 tsUs 与本地时基可直接对齐。
static const uint64_t BASE_US = 1700000000000000ULL;

static NSData *Frame(uint8_t tag) {
    return [NSData dataWithBytes:&tag length:1];
}

int main(void) {
    // 1. 零抖动稳态：目标保持 20ms，按 ts 顺序在各帧采集后 20ms 播出。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        OK(jb.targetMs == 20.0, "init-target-20");
        for (uint32_t i = 0; i < 5; i++) {
            [jb enqueuePayload:Frame((uint8_t)i) seq:i + 1
                          tsUs:BASE_US + (uint64_t)i * 10000ULL
                     arrivalMs:(double)(i * 10)];
        }
        OK(jb.count == 5 && jb.enqueued == 5, "steady-enqueued");
        OK([jb dequeueDueAtLocalUs:BASE_US + 19999ULL clockOffsetUs:0 delayMs:0] == nil,
           "steady-not-due-before-target");
        NSData *f0 = [jb dequeueDueAtLocalUs:BASE_US + 20000ULL clockOffsetUs:0 delayMs:0];
        OK(f0.length == 1 && ((const uint8_t *)f0.bytes)[0] == 0, "steady-first-in-order");
        NSData *f1 = [jb dequeueDueAtLocalUs:BASE_US + 30000ULL clockOffsetUs:0 delayMs:0];
        OK(f1.length == 1 && ((const uint8_t *)f1.bytes)[0] == 1, "steady-second-in-order");
        OK(jb.played == 2 && jb.underruns == 0 && jb.duplicates == 0 && jb.lateDrops == 0,
           "steady-counters");
        OK(jb.targetMs == 20.0 && jb.jitterMs < 0.001, "steady-target-stable");
    }

    // 2. 抖动自适应：到达时刻在 ±30ms 摆动，目标升到 20–80 之间且不越界。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        double arrival = 0;
        for (uint32_t i = 0; i < 40; i++) {
            arrival = (double)(i * 10) + ((i % 2) ? 30.0 : 0.0);
            [jb enqueuePayload:Frame(1) seq:i + 1
                          tsUs:BASE_US + (uint64_t)i * 10000ULL
                     arrivalMs:arrival];
        }
        OK(jb.targetMs > 20.0 && jb.targetMs <= 80.0, "jitter-target-adapts");
        OK(jb.jitterMs > 0.0, "jitter-ewma-positive");
    }

    // 3. 硬上限：不消费时缓冲按采集跨度收敛到 ≤120ms，最旧的被丢。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        for (uint32_t i = 0; i < 30; i++) {
            [jb enqueuePayload:Frame((uint8_t)i) seq:i + 1
                          tsUs:BASE_US + (uint64_t)i * 10000ULL
                     arrivalMs:(double)(i * 10)];
        }
        OK(jb.droppedOverflow > 0 && jb.count < 30, "cap-drops-oldest");
        OK(jb.count == 12 && jb.maxQueueMs <= 120.0, "cap-span-120");
    }

    // 4. 重复/过期 seq：已播过的 seq 再入队被计为 duplicates。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        for (uint32_t i = 0; i < 3; i++) {
            [jb enqueuePayload:Frame((uint8_t)i) seq:i + 1
                          tsUs:BASE_US + (uint64_t)i * 10000ULL
                     arrivalMs:(double)(i * 10)];
        }
        (void)[jb dequeueDueAtLocalUs:BASE_US + 20000ULL clockOffsetUs:0 delayMs:0];
        [jb enqueuePayload:Frame(9) seq:1 tsUs:BASE_US + 50000ULL arrivalMs:50];
        OK(jb.duplicates == 1, "duplicate-old-seq");
    }

    // 5. 乱序到达：按 ts 插入，播放顺序仍是采集顺序。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        [jb enqueuePayload:Frame(2) seq:2 tsUs:BASE_US + 20000ULL arrivalMs:30];
        [jb enqueuePayload:Frame(1) seq:1 tsUs:BASE_US + 10000ULL arrivalMs:40];
        NSData *f = [jb dequeueDueAtLocalUs:BASE_US + 45000ULL clockOffsetUs:0 delayMs:0];
        OK(f.length == 1 && ((const uint8_t *)f.bytes)[0] == 1, "reorder-ts-order");
    }

    // 6. audioDelayMs：播放时刻整体后移。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        [jb enqueuePayload:Frame(7) seq:1 tsUs:BASE_US arrivalMs:0];
        OK([jb dequeueDueAtLocalUs:BASE_US + 20000ULL clockOffsetUs:0 delayMs:10] == nil,
           "delay-not-due");
        NSData *f = [jb dequeueDueAtLocalUs:BASE_US + 30000ULL clockOffsetUs:0 delayMs:10];
        OK(f.length == 1, "delay-due-at-target-plus-10");
    }

    // 7. clockOffsetUs：主机钟比本机快 500ms（offset=+500ms）时，播放时刻相应提前。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        [jb enqueuePayload:Frame(8) seq:1 tsUs:BASE_US + 500000ULL arrivalMs:0];
        OK([jb dequeueDueAtLocalUs:BASE_US + 19999ULL clockOffsetUs:500000 delayMs:0] == nil,
           "offset-not-due");
        NSData *f = [jb dequeueDueAtLocalUs:BASE_US + 20000ULL clockOffsetUs:500000 delayMs:0];
        OK(f.length == 1, "offset-due");
    }

    // 8. 迟到丢帧：超过容差（50ms）的帧丢弃并计数。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        [jb enqueuePayload:Frame(5) seq:1 tsUs:BASE_US arrivalMs:0];
        OK([jb dequeueDueAtLocalUs:BASE_US + 200000ULL clockOffsetUs:0 delayMs:0] == nil,
           "late-returns-nil");
        OK(jb.lateDrops == 1 && jb.played == 0, "late-dropped");
    }

    // 9. 欠载：播过之后缓冲为空再取 → underruns。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        [jb enqueuePayload:Frame(1) seq:1 tsUs:BASE_US arrivalMs:0];
        (void)[jb dequeueDueAtLocalUs:BASE_US + 20000ULL clockOffsetUs:0 delayMs:0];
        (void)[jb dequeueDueAtLocalUs:BASE_US + 30000ULL clockOffsetUs:0 delayMs:0];
        OK(jb.underruns == 1, "underrun-after-played");
    }

    // 10. flush（discontinuity）：清空队列并复位节奏样本，目标回到下限。
    {
        M1AudioJitterBuffer *jb = [M1AudioJitterBuffer new];
        for (uint32_t i = 0; i < 20; i++) {
            [jb enqueuePayload:Frame(1) seq:i + 1
                          tsUs:BASE_US + (uint64_t)i * 10000ULL
                     arrivalMs:(double)(i * 10) + ((i % 2) ? 25.0 : 0.0)];
        }
        [jb flush];
        OK(jb.count == 0, "flush-empty");
        [jb enqueuePayload:Frame(1) seq:99 tsUs:BASE_US + 900000ULL arrivalMs:900];
        OK(jb.targetMs == 20.0, "flush-resets-target");
        OK([jb nextPlayTimeAtLocalUs:BASE_US clockOffsetUs:0 delayMs:0] ==
           BASE_US + 900000ULL + 20000ULL, "next-play-time");
    }

    printf("\n=== audio jitter: %d PASS / %d FAIL ===\n", gPass, gFail);
    return gFail == 0 ? 0 : 1;
}
