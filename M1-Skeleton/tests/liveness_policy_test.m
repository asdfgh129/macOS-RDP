//
//  控制面静默判定（M1LivenessPolicy）单测：纯函数，不建链、不改显示配置。
//  覆盖 RESULTS §5.50 D 的两次误杀修复口径。
//

#import <Foundation/Foundation.h>
#import "M1LivenessPolicy.h"

static int gPass = 0, gFail = 0;
static void OK(BOOL cond, const char *name) {
    if (cond) { gPass++; printf("[PASS] %s\n", name); }
    else { gFail++; printf("[FAIL] %s\n", name); }
}

int main(void) {
    const double T = 8000;

    // 未进入 STREAMING / 从未收到控制消息：不判。
    OK(!M1LivenessShouldAbort(NO, 100000, 1000, 99000, T), "idle-not-aborted");
    OK(!M1LivenessShouldAbort(YES, 100000, 1000, 0, T), "no-arrival-not-aborted");

    // 健康态：最后一条消息在启动 60s 后，静默 5s。
    OK(!M1LivenessShouldAbort(YES, 65000, 1000, 60000, T), "healthy-5s-ok");

    // §5.50 D 误杀场景：显示事务独占控制交付队列 10s，定时器晚到（启动后 13s
    // 才执行），最后一条已交付消息在启动后 1s；静默 11s 但仍在建屏宽限内。
    OK(!M1LivenessShouldAbort(YES, 13000, 1000, 2000, T), "start-grace-late-tick-no-kill");

    // 宽限边界：最后一条消息恰在启动后 20s（<20000 才算宽限），静默远超阈值 → 判死。
    OK(M1LivenessShouldAbort(YES, 50000, 1000, 21000, T), "grace-boundary-20s-aborts");

    // 宽限结束后的真静默：启动 25s 收到最后一条，40s 时静默 14s → 判死。
    OK(M1LivenessShouldAbort(YES, 40000, 1000, 26000, T), "real-silence-aborts");

    // 阈值边界：静默恰 8000ms 不判，8001ms 判。
    OK(!M1LivenessShouldAbort(YES, 68000, 1000, 60000, T), "threshold-exact-ok");
    OK(M1LivenessShouldAbort(YES, 68001, 1000, 60000, T), "threshold-plus-1-aborts");

    // 口径固化：宽限只看「最后一条消息相对建屏起点」的时刻。若最后一条消息落在
    // 启动后 10s、之后控制面永久静默，宽限条件始终成立 → 本看门狗不判；真死链
    // 由控制链路重传失败/abortWithReason 路径兜底。此用例是该口径的回归锚点。
    OK(!M1LivenessShouldAbort(YES, 600000, 1000, 11000, T), "grace-pins-last-arrival-semantics");

    printf("liveness_policy_test: %d passed, %d failed\n", gPass, gFail);
    return gFail == 0 ? 0 : 1;
}
