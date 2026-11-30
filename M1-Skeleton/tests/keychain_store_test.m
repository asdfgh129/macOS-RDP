//
//  keychain_store_test.m
//  M1-Skeleton
//
//  B4：M1KeychainPairingStore 的真实钥匙串往返（临时 service，测后清除）。
//  覆盖 保存 → 读回 → 新实例复用 → upsert → 非法值拒绝 → 清除幂等。
//

#import <Foundation/Foundation.h>
#import "M1Pairing.h"
#include <unistd.h>

static int failures = 0;

#define CHECK(cond, what) do { \
    if (!(cond)) { fprintf(stderr, "FAIL %s\n", what); failures++; } \
} while (0)

static NSString *Fingerprint(NSString *pair) {
    return [pair stringByPaddingToLength:64 withString:pair startingAtIndex:0];
}

int main(void) {
    @autoreleasepool {
        NSString *service = [NSString stringWithFormat:@"%@.test.%d",
                             M1PairingKeychainService, (int)getpid()];
        M1KeychainPairingStore *store =
            [[M1KeychainPairingStore alloc] initWithService:service account:@"peer"];

        [store clearFingerprint];
        CHECK([store loadFingerprint] == nil, "清除后应为空");

        NSString *fp1 = Fingerprint(@"ab");
        [store saveFingerprint:fp1];
        CHECK([[store loadFingerprint] isEqualToString:fp1], "保存后应能读回");

        M1KeychainPairingStore *store2 =
            [[M1KeychainPairingStore alloc] initWithService:service account:@"peer"];
        CHECK([[store2 loadFingerprint] isEqualToString:fp1], "新实例应读到同一指纹");

        NSString *fp2 = Fingerprint(@"cd");
        [store2 saveFingerprint:fp2];
        CHECK([[store loadFingerprint] isEqualToString:fp2], "再次保存应覆盖旧值");

        [store saveFingerprint:@"not-a-fingerprint"];
        CHECK([[store loadFingerprint] isEqualToString:fp2], "非法指纹应被拒绝");

        [store clearFingerprint];
        CHECK([store loadFingerprint] == nil, "清除后应回到空");
        [store clearFingerprint];  // 幂等：空删除不应报错/崩溃

        if (failures == 0) {
            printf("keychain_store_test PASS（临时 service=%s 已清理）\n", service.UTF8String);
        }
        return failures == 0 ? 0 : 1;
    }
}
