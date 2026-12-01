//
//  M1ClipboardChannel.m
//  VeilRD — RDPKit
//

#import "M1ClipboardChannel.h"
#import "M1StreamSession.h"
#import "M1ClipTransfer.h"
#import "ProtocolCodec.h"
#import <math.h>

static const NSUInteger M1ClipMaxTextBytes = 8 * 1024 * 1024;

static NSString * _Nullable M1ClipDecode(NSData *frame) {
    NSData *payload = nil;
    if (!P1UnpackClipMessage(frame, &payload, NULL) || payload.length == 0) return nil;
    return [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
}

#pragma mark - Host

@interface M1ClipboardHostChannel ()
@property (nonatomic, strong) M1QuicTransport *transport;
@property (nonatomic, strong) M1ClipTransfer *transfer;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL stopping;
@property (nonatomic, readwrite, getter=isActive) BOOL active;
@property (nonatomic, assign) BOOL reportedActive;
@property (nonatomic, readwrite) uint64_t textsSent;
@property (nonatomic, readwrite) uint64_t textsReceived;
@property (nonatomic, readwrite) uint64_t messagesDelivered;
@property (nonatomic, readwrite) uint64_t messagesReceived;
@property (nonatomic, readwrite) uint64_t sendFailures;
@property (nonatomic, readwrite) uint64_t textsRejected;
@end

@implementation M1ClipboardHostChannel

- (instancetype)initWithTransport:(M1QuicTransport *)transport {
    if ((self = [super init])) {
        _transport = transport;
        _queue = dispatch_queue_create("m1.clip.host", DISPATCH_QUEUE_SERIAL);
        __weak typeof(self) weakSelf = self;
        _transfer = [[M1ClipTransfer alloc] initWithSendBlock:^BOOL(NSData *datagram) {
            M1ClipboardHostChannel *strong = weakSelf;
            if (!strong) return NO;
            return [strong.transport sendDatagram:datagram error:NULL];
        }];
        _transfer.onMessageReceived = ^(NSData *message) {
            [weakSelf handleIncomingFrame:message];
        };
        _transfer.onMessageDelivered = ^(NSUInteger bytes) {
            M1ClipboardHostChannel *strong = weakSelf;
            if (!strong) return;
            strong.messagesDelivered += 1;
            [strong reportActiveIfNeeded];
        };
    }
    return self;
}

- (BOOL)startWithError:(NSError **)error {
    (void)error;
    self.active = YES;
    if (self.onFeatureStatus) self.onFeatureStatus(@"opening", nil);
    return YES;
}

- (void)sendLocalText:(NSString *)text {
    if (!self.active || self.stopping) return;
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length == 0 || utf8.length > M1ClipMaxTextBytes) {
        self.textsRejected += 1;
        return;
    }
    NSData *frame = P1PackClipMessage(utf8, NULL);
    if (!frame) { self.textsRejected += 1; return; }
    if (![self.transfer enqueueMessage:frame error:NULL]) {
        self.sendFailures += 1;
        return;
    }
    self.textsSent += 1;
}

- (void)handleDatagram:(NSData *)datagram {
    if (!self.active || self.stopping) return;
    [self.transfer handleDatagram:datagram];
}

- (void)handleIncomingFrame:(NSData *)frame {
    NSString *text = M1ClipDecode(frame);
    if (text.length == 0) { self.textsRejected += 1; return; }
    self.textsReceived += 1;
    [self reportActiveIfNeeded];
    if (self.onRemoteText) self.onRemoteText(text);
}

- (void)reportActiveIfNeeded {
    if (self.reportedActive || !self.onFeatureStatus) return;
    self.reportedActive = YES;
    self.onFeatureStatus(@"active", nil);
}

- (void)stop {
    self.stopping = YES;
    self.active = NO;
    [self.transfer stop];
}

@end

#pragma mark - Client

@interface M1ClipboardClientChannel ()
@property (nonatomic, strong) M1StreamNode *node;
@property (nonatomic, strong, nullable) M1QuicTransport *transport;
@property (nonatomic, strong) M1ClipTransfer *transfer;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL stopping;
@property (nonatomic, readwrite, getter=isActive) BOOL active;
@property (nonatomic, readwrite) uint64_t retryAttempts;
@property (nonatomic, readwrite) uint64_t textsSent;
@property (nonatomic, readwrite) uint64_t textsReceived;
@property (nonatomic, readwrite) uint64_t messagesDelivered;
@property (nonatomic, readwrite) uint64_t messagesReceived;
@property (nonatomic, readwrite) uint64_t sendFailures;
@property (nonatomic, readwrite) uint64_t textsRejected;
@end

@implementation M1ClipboardClientChannel

- (instancetype)initWithNode:(M1StreamNode *)node {
    if ((self = [super init])) {
        _node = node;
        _queue = dispatch_queue_create("m1.clip.client", DISPATCH_QUEUE_SERIAL);
        __weak typeof(self) weakSelf = self;
        _transfer = [[M1ClipTransfer alloc] initWithSendBlock:^BOOL(NSData *datagram) {
            M1ClipboardClientChannel *strong = weakSelf;
            if (!strong || !strong.transport) return NO;
            return [strong.transport sendDatagram:datagram error:NULL];
        }];
        _transfer.onMessageReceived = ^(NSData *message) {
            [weakSelf handleIncomingFrame:message];
        };
        _transfer.onMessageDelivered = ^(NSUInteger bytes) {
            M1ClipboardClientChannel *strong = weakSelf;
            if (strong) strong.messagesDelivered += 1;
        };
    }
    return self;
}

- (BOOL)startWithError:(NSError **)error {
    M1QuicTransport *t = [self.node makeClientAuxTransportWithALPN:@"rdp1-clip"];
    if (!t) {
        if (error) {
            *error = [NSError errorWithDomain:M1QuicErrorDomain code:M1QuicErrorConnectionFailed
                                    userInfo:@{NSLocalizedDescriptionKey:
                @"无法创建剪贴板子连接（会话未记录 host/port）"}];
        }
        return NO;
    }
    t.delegate = self;
    t.connectTimeoutMs = 3000;
    self.transport = t;
    [t start];
    self.active = NO;
    if (self.onStateChange) self.onStateChange(@"opening", nil);
    return YES;
}

- (void)sendLocalText:(NSString *)text {
    if (!self.active || self.stopping) return;
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length == 0 || utf8.length > M1ClipMaxTextBytes) {
        self.textsRejected += 1;
        return;
    }
    NSData *frame = P1PackClipMessage(utf8, NULL);
    if (!frame) { self.textsRejected += 1; return; }
    if (![self.transfer enqueueMessage:frame error:NULL]) {
        self.sendFailures += 1;
        return;
    }
    self.textsSent += 1;
}

- (void)handleIncomingFrame:(NSData *)frame {
    NSString *text = M1ClipDecode(frame);
    if (text.length == 0) { self.textsRejected += 1; return; }
    self.textsReceived += 1;
    if (self.onRemoteText) self.onRemoteText(text);
}

#pragma mark 子连接生命周期（回调切到串行 queue）

- (void)quicTransportDidBecomeReady:(M1QuicTransport *)transport {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong.stopping || transport != strong.transport) return;
        strong.active = YES;
        if (strong.onStateChange) strong.onStateChange(@"active", transport.peerDescription);
    });
}

- (void)quicTransport:(M1QuicTransport *)transport didFailWithError:(NSError *)error {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong.stopping || transport != strong.transport) return;
        [strong handleTransportFailure:error];
    });
}

- (void)handleTransportFailure:(NSError *)error {
    self.active = NO;
    [self.transfer stop];
    uint64_t attempt = self.retryAttempts + 1;
    if (attempt > 3) {
        if (self.onStateChange) {
            self.onStateChange(@"failed", error.localizedDescription ?: @"剪贴板子连接重拨耗尽");
        }
        return;
    }
    self.retryAttempts = attempt;
    double delay = pow(2.0, (double)(attempt - 1));   // 1s / 2s / 4s
    if (self.onStateChange) {
        self.onStateChange(@"opening", [NSString stringWithFormat:@"重拨 %.0fs（%lu/3）: %@",
                                       delay, (unsigned long)attempt,
                                       error.localizedDescription ?: @"unknown"]);
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   self.queue, ^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong.stopping) return;
        M1QuicTransport *t = [strong.node makeClientAuxTransportWithALPN:@"rdp1-clip"];
        if (!t) return;
        t.delegate = strong;
        t.connectTimeoutMs = 3000;
        strong.transport = t;
        [t start];
    });
}

- (void)quicTransport:(M1QuicTransport *)transport didReceiveDatagram:(NSData *)datagram {
    if (transport != self.transport) return;
    [self.transfer handleDatagram:datagram];
}

- (void)stop {
    self.stopping = YES;
    self.active = NO;
    [self.transfer stop];
    [self.transport cancel];
    self.transport = nil;
}

@end
