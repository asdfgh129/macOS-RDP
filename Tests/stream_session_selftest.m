//
//  stream_session_selftest.m
//  VeilRD — 跨模块集成自检（第 4 轮）
//
//  不触碰 WindowServer / TCC：只验证 M1StreamSession 的 QUIC 建链 + 控制会话
//  + 时钟探针（A-02 采集点）在环回下真的可用。产品两端的 --serve/--connect
//  与 stream_probe 共用这份节点实现，所以这里通过等于协议层没有回退。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <math.h>
#import "M1QuicTransport.h"
#import "M1StreamSession.h"
#import "M1AudioChannel.h"
#import "M1ClipboardChannel.h"
#import "ProtocolCodec.h"

// 音频子连接收包探针（C1：Host→Client 'A' datagram）。
@interface AudioProbeDelegate : NSObject <M1QuicTransportDelegate>
@property (nonatomic, strong, nullable) NSData *lastDatagram;
@property (nonatomic, assign) BOOL failed;
@end

@implementation AudioProbeDelegate
- (void)quicTransport:(M1QuicTransport *)transport didReceiveDatagram:(NSData *)datagram {
    self.lastDatagram = datagram;
}
- (void)quicTransport:(M1QuicTransport *)transport didFailWithError:(NSError *)error {
    self.failed = YES;
}
@end

static BOOL WaitForStreaming(M1StreamNode *node, NSTimeInterval budget) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:budget];
    while ([deadline timeIntervalSinceNow] > 0) {
        if (node.streaming && node.error == nil) return YES;
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return NO;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "用法: stream_session_selftest <identity.p12> <pass>\n");
            return 2;
        }
        NSString *identity = [NSString stringWithUTF8String:argv[1]];
        NSString *pass = [NSString stringWithUTF8String:argv[2]];
        NSError *err = nil;
        NSString *fp = M1QuicIdentityFingerprint(identity, pass, &err);
        if (fp.length == 0) {
            fprintf(stderr, "✗ 身份指纹: %s\n", err.localizedDescription.UTF8String ?: "unknown");
            return 3;
        }

        M1StreamNode *host = [M1StreamNode new];
        host.identityPath = identity;
        host.identityPass = pass;
        host.localFingerprint = fp;
        host.features = @[ M1FeatureCursor, M1FeatureClipboard ];
        // M4.2/M4.3：同一端口同时接受 C1 音频 / C2 剪贴板子连接（按 ALPN 归类）。
        host.hostALPNs = @[ @"rdp1", @"rdp1-audio", @"rdp1-clip" ];
        host.displayProvider = ^NSArray<NSDictionary *> *(NSDictionary *message, NSError **perr) {
            (void)message; (void)perr;
            return @[@{@"displayID": @8888, @"w": @1280, @"h": @720, @"synthetic": @YES},
                     @{@"displayID": @8889, @"w": @1280, @"h": @720, @"synthetic": @YES}];
        };
        if (![host startAsHostOnPort:0 error:&err]) {
            fprintf(stderr, "✗ host 监听: %s\n", err.localizedDescription.UTF8String ?: "unknown");
            return 4;
        }
        printf("host 监听端口 %u 指纹 %s\n", host.port, fp.UTF8String);

        M1StreamClientNode *client = [M1StreamClientNode new];
        // NFR-07：两端握手都要报指纹（host 按 expectedPeerFingerprint 钉死），
        // 客户端不能匿名接入。早期夹具只设了 expectedFingerprint，改加固后
        // 这里一直握手超时——是测试夹具漏配，不是产品回归。
        client.identityPath = identity;
        client.identityPass = pass;
        client.expectedFingerprint = fp;
        client.features = @[ M1FeatureCursor, M1FeatureClipboard ];
        if (![client startAsClientTo:@"127.0.0.1" port:host.port timeout:12000 error:&err]) {
            fprintf(stderr, "✗ client 握手: %s\n", err.localizedDescription.UTF8String ?: "unknown");
            [host shutdown];
            return 5;
        }
        if (!WaitForStreaming(host, 10) || ![client waitForStreamingTimeoutMs:10000]) {
            fprintf(stderr, "✗ 未进入 STREAMING: host=%d client=%d err=%s\n",
                    host.streaming, client.streaming,
                    (host.error ?: client.error).localizedDescription.UTF8String ?: "none");
            [host shutdown]; [client shutdown];
            return 6;
        }
        printf("双端 STREAMING：handshake=%.1fms 控制包 host=%llu client=%llu\n",
               client.handshakeMs, host.controlDatagrams, client.controlDatagrams);

        // 多屏：session-ready 里两块屏都要到客户端；keyframe-request 的 displayID 要原样到 Host。
        if (client.session.remoteDisplays.count != 2) {
            fprintf(stderr, "✗ session-ready 屏数=%lu（期望 2）\n",
                    (unsigned long)client.session.remoteDisplays.count);
            [host shutdown]; [client shutdown];
            return 8;
        }
        __block uint32_t kfDisplayID = 0;
        host.onKeyframeRequest = ^(uint32_t displayID) { kfDisplayID = displayID; };
        [client.session requestKeyframeForDisplay:8889 error:NULL];
        NSDate *kfDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while ([kfDeadline timeIntervalSinceNow] > 0 && kfDisplayID == 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if (kfDisplayID != 8889) {
            fprintf(stderr, "✗ keyframe-request displayID=%u（期望 8889）\n", kfDisplayID);
            [host shutdown]; [client shutdown];
            return 9;
        }
        printf("多屏 displayID 回传：keyframe-request → %u OK\n", kfDisplayID);

        // M4.1（FR-10）：光标位置包 'P' 端到端。协商启用 cursor 后，
        // host 按主屏真实 displayID 上报，client 应解码出可见事件且无拒绝包。
        if (![host.session.enabledFeatures containsObject:M1FeatureCursor] ||
            ![client.session.enabledFeatures containsObject:M1FeatureCursor]) {
            fprintf(stderr, "✗ features 协商未启用 cursor\n");
            [host shutdown]; [client shutdown];
            return 10;
        }
        __block NSUInteger cursorEvents = 0;
        __block BOOL cursorVisibleSeen = NO;
        client.onCursorEvent = ^(uint32_t displayID, double x, double y,
                                 BOOL visible, BOOL buttonDown, uint64_t capturedAtUs) {
            (void)displayID; (void)x; (void)y; (void)buttonDown; (void)capturedAtUs;
            cursorEvents += 1;
            if (visible) cursorVisibleSeen = YES;
        };
        CGDirectDisplayID mainID = CGMainDisplayID();
        BOOL haveScreen = mainID != 0 && !CGRectIsEmpty(CGDisplayBounds(mainID));
        if (haveScreen) {
            // 形状回调必须在采样启动前挂好：Host 形状变化才发，首包在启动 tick 即发出。
            __block NSDictionary *shapeSeen = nil;
            client.onCursorShape = ^(NSDictionary *shape) { shapeSeen = shape; };
            if (![host startCursorReportingForDisplayIDs:@[ @(mainID) ]]) {
                fprintf(stderr, "✗ 协商已启用但光标上报启动失败\n");
                [host shutdown]; [client shutdown];
                return 11;
            }
            NSDate *cursorDeadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
            while ([cursorDeadline timeIntervalSinceNow] > 0 && cursorEvents < 2) {
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }
            // M4.1b：cursor-shape（内置表）端到端；Host 采样跑主队列，这里泵运行循环。
            NSDate *shapeDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
            while ([shapeDeadline timeIntervalSinceNow] > 0 && shapeSeen == nil) {
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }
            [host stopCursorReporting];
            if (client.session.cursorShapesRejected != 0 || shapeSeen == nil) {
                fprintf(stderr, "✗ 光标形状未通过：received=%lu rejected=%lu shape=%s\n",
                        (unsigned long)client.session.cursorShapesReceived,
                        (unsigned long)client.session.cursorShapesRejected,
                        shapeSeen ? "有" : "无");
                [host shutdown]; [client shutdown];
                return 13;
            }
            printf("光标形状：shape=%s hotspot=%s,%s received=%lu rejected=%lu\n",
                   [shapeSeen[@"shapeID"] UTF8String],
                   [[shapeSeen[@"hotspotX"] description] UTF8String],
                   [[shapeSeen[@"hotspotY"] description] UTF8String],
                   (unsigned long)client.session.cursorShapesReceived,
                   (unsigned long)client.session.cursorShapesRejected);
            CGEventRef ev = CGEventCreate(NULL);
            CGPoint loc = ev ? CGEventGetLocation(ev) : CGPointZero;
            if (ev) CFRelease(ev);
            BOOL pointerInMain = CGRectContainsPoint(CGDisplayBounds(mainID), loc);
            printf("光标包：sent=%llu received=%llu events=%lu rejected=%llu visible=%d%s\n",
                   host.cursorPacketsSent, client.cursorDatagrams,
                   (unsigned long)cursorEvents, client.cursorRejected, cursorVisibleSeen,
                   pointerInMain ? "（指针在主屏）" : "（指针不在主屏，visible 不作断言）");
            if (cursorEvents == 0 || client.cursorRejected != 0 ||
                (pointerInMain && !cursorVisibleSeen)) {
                fprintf(stderr, "✗ 光标包端到端未通过\n");
                [host shutdown]; [client shutdown];
                return 12;
            }
        } else {
            printf("光标包：无可用主屏，跳过端到端（协商已启用）\n");
        }

        // M4.2：多 ALPN 子连接（A-15/R-2）。client 用同一身份/指纹拨 rdp1-audio，
        // host 按协商 ALPN 归类（不劫持主会话），再下发一条 'A' 音频包验证往返。
        M1QuicTransport *audio = [client makeClientAuxTransportWithALPN:@"rdp1-audio"];
        AudioProbeDelegate *audioProbe = [AudioProbeDelegate new];
        if (!audio) {
            fprintf(stderr, "✗ 无法创建音频子连接（host/port 未记录）\n");
            [host shutdown]; [client shutdown];
            return 14;
        }
        audio.delegate = audioProbe;
        [audio start];
        BOOL audioReady = [audio waitUntilReadyTimeoutMs:8000];
        M1QuicTransport *hostAudio = nil;
        NSDate *auxDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while ([auxDeadline timeIntervalSinceNow] > 0) {
            hostAudio = [host hostConnectionForALPN:@"rdp1-audio"];
            if (hostAudio) break;
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if (!audioReady || audioProbe.failed || hostAudio == nil ||
            ![audio.negotiatedALPN isEqualToString:@"rdp1-audio"] ||
            ![hostAudio.negotiatedALPN isEqualToString:@"rdp1-audio"]) {
            fprintf(stderr, "✗ 音频子连接失败：ready=%d failed=%d hostConn=%s alpn=%s\n",
                    audioReady, audioProbe.failed, hostAudio ? "有" : "无",
                    audio.negotiatedALPN.UTF8String ?: "(none)");
            [audio cancel]; [host shutdown]; [client shutdown];
            return 15;
        }
        P1AudioPacket apkt = { .codec = P1AudioCodecAACELD, .flags = 0, .seq = 7,
                               .tsUs = 1700000000000000ULL };
        uint8_t tone[4] = { 0xDE, 0xAD, 0xBE, 0xEF };
        NSData *audioDatagram = P1PackAudioPacket(apkt,
                                                  [NSData dataWithBytes:tone length:4], NULL);
        [hostAudio sendDatagram:audioDatagram error:NULL];
        NSDate *audioDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while ([audioDeadline timeIntervalSinceNow] > 0 && audioProbe.lastDatagram == nil) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        P1AudioPacket got = {0};
        NSData *gotPayload = nil;
        BOOL gotOK = audioProbe.lastDatagram != nil &&
                     P1UnpackAudioPacket(audioProbe.lastDatagram, &got, &gotPayload, NULL) &&
                     got.seq == 7 && got.tsUs == apkt.tsUs &&
                     [gotPayload isEqualToData:[NSData dataWithBytes:tone length:4]];
        if (!gotOK) {
            fprintf(stderr, "✗ 音频包未按 C1 到达或字段不符\n");
            [audio cancel]; [host shutdown]; [client shutdown];
            return 16;
        }
        printf("音频子连接：alpn=%s seq=%u 往返 OK\n",
               audio.negotiatedALPN.UTF8String, got.seq);
        [audio cancel];

        // M4.2 闭环：Host 编码（合成 440Hz 正弦）→ C1 'A' → Client 抖动缓冲 → 解码。
        // playbackEnabled=NO：测试机不出声，仍走完整收包/缓冲/解码路径。
        __block M1AudioHostChannel *hostAudioCh = nil;
        __block M1ClipboardHostChannel *hostClipCh = nil;
        uint64_t audioBaseUs =
            (uint64_t)llround([[NSDate date] timeIntervalSince1970] * 1e6) + 20000;
        host.onAuxConnection = ^(NSString *alpn, M1QuicTransport *connection) {
            if ([alpn isEqualToString:@"rdp1-clip"]) {
                M1ClipboardHostChannel *ch = [[M1ClipboardHostChannel alloc] initWithTransport:connection];
                NSError *he = nil;
                if (![ch startWithError:&he]) {
                    fprintf(stderr, "  [剪贴板] host 通道启动失败: %s\n",
                            he.localizedDescription.UTF8String ?: "?");
                    return;
                }
                hostClipCh = ch;
                return;
            }
            if (![alpn isEqualToString:@"rdp1-audio"]) return;
            M1AudioHostChannel *ch = [[M1AudioHostChannel alloc] initWithTransport:connection];
            NSError *he = nil;
            if (![ch startWithError:&he]) {
                fprintf(stderr, "  [音频] host 通道启动失败: %s\n",
                        he.localizedDescription.UTF8String ?: "?");
                return;
            }
            hostAudioCh = ch;
            // 10 帧 = 100ms 跨度，低于抖动缓冲 120ms 硬上限；真实采集也是 10ms 一包。
            for (int c = 0; c < 10; c++) {
                NSMutableData *pcm = [NSMutableData dataWithLength:480 * 2 * 4];
                float *d = pcm.mutableBytes;
                for (int i = 0; i < 480; i++) {
                    float s = (float)(0.2 * sin(2.0 * M_PI * 440.0 *
                                                (double)(c * 480 + i) / 48000.0));
                    d[i * 2] = s;
                    d[i * 2 + 1] = s;
                }
                [ch handleInterleavedPCM:pcm frames:480
                               startTsUs:audioBaseUs + (uint64_t)c * 10000ULL];
            }
        };
        M1AudioClientChannel *audioClient = [[M1AudioClientChannel alloc] initWithNode:client];
        audioClient.playbackEnabled = NO;
        if (![audioClient startWithError:&err]) {
            fprintf(stderr, "✗ 音频客户端通道启动失败: %s\n",
                    err.localizedDescription.UTF8String ?: "unknown");
            [host shutdown]; [client shutdown];
            return 17;
        }
        NSDate *audioChDeadline = [NSDate dateWithTimeIntervalSinceNow:6.0];
        while ([audioChDeadline timeIntervalSinceNow] > 0 && audioClient.packetsDecoded < 10) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        printf("音频闭环：host sent=%llu client 收=%llu 解码=%llu 丢=%llu 迟到丢=%llu 缓冲=%.1fms\n",
               hostAudioCh.packetsSent, audioClient.datagramsReceived,
               audioClient.packetsDecoded, audioClient.packetsLost,
               audioClient.lateDrops, audioClient.targetBufferMs);
        [audioClient stop];
        if (!hostAudioCh || hostAudioCh.packetsSent < 8 || audioClient.packetsDecoded < 8 ||
            audioClient.packetsLost != 0) {
            fprintf(stderr, "✗ 音频闭环未通过（host=%llu decoded=%llu）\n",
                    hostAudioCh.packetsSent, audioClient.packetsDecoded);
            [host shutdown]; [client shutdown];
            return 18;
        }

        // M4.3：C2 剪贴板闭环（rdp1-clip datagram + 'K' 分片可靠传输，D-31）。
        // 两端只走通道层，不碰真实剪贴板（监视器由产品端负责，单测已覆盖过滤逻辑）。
        __block NSString *clipHostGot = nil;
        __block NSString *clipClientGot = nil;
        host.onAuxDatagram = ^(NSString *alpn, M1QuicTransport *connection, NSData *datagram) {
            if (![alpn isEqualToString:@"rdp1-clip"]) return;
            M1ClipboardHostChannel *ch = hostClipCh;
            if (ch) [ch handleDatagram:datagram];
        };
        M1ClipboardClientChannel *clipClient = [[M1ClipboardClientChannel alloc] initWithNode:client];
        clipClient.onRemoteText = ^(NSString *text) { clipClientGot = text; };
        if (![clipClient startWithError:&err]) {
            fprintf(stderr, "✗ 剪贴板客户端通道启动失败: %s\n",
                    err.localizedDescription.UTF8String ?: "unknown");
            [host shutdown]; [client shutdown];
            return 19;
        }
        NSDate *clipDeadline = [NSDate dateWithTimeIntervalSinceNow:6.0];
        while ([clipDeadline timeIntervalSinceNow] > 0 &&
               !(hostClipCh.isActive && clipClient.isActive)) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if (!hostClipCh.isActive || !clipClient.isActive) {
            fprintf(stderr, "✗ 剪贴板子连接未就绪（host=%d client=%d）\n",
                    hostClipCh.isActive, clipClient.isActive);
            [clipClient stop]; [host shutdown]; [client shutdown];
            return 20;
        }
        // host → client
        NSString *upText = @"host→client 文本 · C2 剪贴板";
        hostClipCh.onRemoteText = ^(NSString *text) { clipHostGot = text; };
        [hostClipCh sendLocalText:upText];
        NSDate *upDeadline = [NSDate dateWithTimeIntervalSinceNow:6.0];
        while ([upDeadline timeIntervalSinceNow] > 0 &&
               ![clipClientGot isEqualToString:upText]) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        // client → host
        NSString *downText = @"client→host 文本 · C2 剪贴板";
        [clipClient sendLocalText:downText];
        NSDate *downDeadline = [NSDate dateWithTimeIntervalSinceNow:6.0];
        while ([downDeadline timeIntervalSinceNow] > 0 &&
               ![clipHostGot isEqualToString:downText]) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        printf("剪贴板闭环：host→client=%s client→host=%s（host 送达=%llu client 送达=%llu）\n",
               clipClientGot.UTF8String ?: "(nil)", clipHostGot.UTF8String ?: "(nil)",
               hostClipCh.messagesDelivered, clipClient.messagesDelivered);
        BOOL clipOK = [clipClientGot isEqualToString:upText] &&
                      [clipHostGot isEqualToString:downText] &&
                      hostClipCh.textsSent >= 1 && clipClient.textsSent >= 1;
        [clipClient stop];
        if (!clipOK) {
            fprintf(stderr, "✗ 剪贴板闭环未通过\n");
            [host shutdown]; [client shutdown];
            return 21;
        }

        // A-02 时钟同步探针由客户端进入 STREAMING 后投递到主队列，这里让主队列跑起来。
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while ([deadline timeIntervalSinceNow] > 0 && client.session.timeSyncSamples == 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        printf("时钟同步样本=%lu offset=%lldus rtt=%.1fms\n",
               (unsigned long)client.session.timeSyncSamples,
               client.session.clockOffsetUs, client.session.timeSyncRttMs);
        if (client.session.timeSyncSamples == 0) {
            fprintf(stderr, "✗ A-02 时钟探针没有样本\n");
            [host shutdown]; [client shutdown];
            return 7;
        }
        // 常驻服务回归：首个客户端离开后，宿主必须还能接受第二个客户端。
        // 72h soak 曾因钥匙串续解阻塞传输队列，首轮之后再也接不了新连接——
        // 这里把「拆旧客户端 → prepareForNextSession → 新客户端接入」固定成必测项。
        [client shutdown];
        NSDate *hostCloseDeadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
        while ([hostCloseDeadline timeIntervalSinceNow] > 0 && host.streaming) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if (host.streaming) {
            fprintf(stderr, "✗ 首个客户端退出后 host 仍认为会话在线\n");
            [host shutdown];
            return 22;
        }
        // 复现真实长跑场景：空闲 300s/系统睡眠后临时钥匙串自动上锁。
        // 修复前，下一轮 host 用旧身份签名会等授权框（-128/永久阻塞）；修复后
        // refreshListenerForNextSession 会换新库并重装监听，第 2 个客户端照常接入。
        [host.listener simulateKeychainLockForTesting];
        [host prepareForNextSession];
        if (host.listener.state != M1QuicStateReady) {
            fprintf(stderr, "✗ 模拟上锁后监听未重建（state=%d）\n", (int)host.listener.state);
            [host shutdown];
            return 24;
        }
        printf("模拟钥匙串上锁：监听已换新身份重建\n");
        M1StreamClientNode *client2 = [M1StreamClientNode new];
        client2.identityPath = identity;
        client2.identityPass = pass;
        client2.expectedFingerprint = fp;
        client2.features = @[ M1FeatureCursor, M1FeatureClipboard ];
        if (![client2 startAsClientTo:@"127.0.0.1" port:host.port timeout:12000 error:&err] ||
            !WaitForStreaming(host, 10) ||
            ![client2 waitForStreamingTimeoutMs:10000]) {
            fprintf(stderr, "✗ 第二个客户端未接入：%s\n",
                    (err ?: host.error ?: client2.error).localizedDescription.UTF8String ?: "unknown");
            [client2 shutdown]; [host shutdown];
            return 23;
        }
        printf("顺序接入：第 2 个客户端 STREAMING（handshake=%.1fms）\n", client2.handshakeMs);
        [client2 shutdown];

        printf("STREAM SESSION SELFTEST PASS\n");
        [host shutdown];
    }
    return 0;
}
