//
//  M1FrameView.m
//  M1-Skeleton
//

#import "M1FrameView.h"
#import "M1InputLogic.h"
#import "M1WallClock.h"
#import "P1InputCodec.h"
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <stdatomic.h>

// 渲染转换队列允许的峰值深度。1080p 转换 p50 ~4.5ms，12 帧在极端突发下
// 最多引入 ~54ms；实测峰值 8 帧。限制过小（2）会把网络/解码突发误判成
// 「渲染跟不上」而丢弃本可正常转换的帧。
static const uint32_t kM1RenderBacklogLimit = 12;

static double M1ViewNowMs(void) {
    return CFAbsoluteTimeGetCurrent() * 1000.0;
}

// 1ms 直方图，256 桶；只增不减，进程内近似分位数足够定位积压来源。
static const uint32_t kM1RenderHistBuckets = 256;

// capture→render 的原始差值可能为负：帧头时刻是主机时钟，客户端时钟更快时
// raw 会小于 0。直方图从 -512ms 起算，报告端再加回时钟差（host-client）。
static const uint32_t kM1PresentHistBuckets = 2048;
static const int32_t  kM1PresentHistBaseMs = 512;

static void M1AtomicMaxU32(atomic_uint_fast32_t *slot, uint32_t v) {
    uint32_t old = atomic_load(slot);
    while (v > old && !atomic_compare_exchange_weak(slot, &old, v)) {}
}

static void M1AtomicMaxU64(atomic_uint_fast64_t *slot, uint64_t v) {
    uint64_t old = atomic_load(slot);
    while (v > old && !atomic_compare_exchange_weak(slot, &old, v)) {}
}

static double M1HistPercentile(atomic_uint_fast32_t *hist, uint32_t n, double p) {
    uint64_t total = 0;
    for (uint32_t i = 0; i < n; i++) total += atomic_load(&hist[i]);
    if (total == 0) return 0;
    uint64_t target = (uint64_t)(p * (double)total + 0.999); // 向上取整
    uint64_t seen = 0;
    for (uint32_t i = 0; i < n; i++) {
        seen += atomic_load(&hist[i]);
        if (seen >= target) return (double)i + 0.5;
    }
    return (double)n - 0.5;
}

// 色彩空间只建一次：createCGImage:...colorSpace: 不会接管所有权，
// 每帧新建就是每帧泄漏一个 CGColorSpace。
static CGColorSpaceRef M1ViewSRGBColorSpace(void) {
    static CGColorSpaceRef space;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    });
    return space;
}

// 只把可打印字符当 unicode 传：方向键/功能键在 AppKit 里是 0xF700 区私有码，
// 当成文本发过去会在 Host 侧打出乱码，这类键应当只靠 keyCode。
static NSString *M1PrintableCharacters(NSEvent *event) {
    NSString *s = event.characters;
    if (s.length == 0) return nil;
    unichar c = [s characterAtIndex:0];
    if (c < 0x20 || c == 0x7F) return nil;
    if (c >= 0xF700 && c <= 0xF8FF) return nil;
    return s;
}

@interface M1FrameView () {
    atomic_uint_fast64_t _framesRendered;
    atomic_uint_fast64_t _framesDropped;
    atomic_uint_fast64_t _renderDropped;
    atomic_uint_fast64_t _renderFailed;
    atomic_uint_fast64_t _inputEmitted;
    atomic_uint_fast64_t _skippedOccluded;
    atomic_uint_fast32_t _pendingRenders;
    atomic_uint_fast32_t _maxPendingRenders;
    atomic_uint_fast32_t _renderHist[kM1RenderHistBuckets];
    atomic_uint_fast32_t _presentLatHist[kM1PresentHistBuckets];
    atomic_uint_fast64_t _presentLatSamples;
    atomic_uint_fast64_t _maxQueueWaitUs;
    atomic_uint_fast64_t _maxMainWaitUs;
    _Atomic double _lastPresentLatencyMs;
    _Atomic double _maxPresentLatencyMs;
    // 双缓冲 BGRA 输出（IOSurface 承载），只在 renderQueue 上动。
    // 单缓冲时每帧给 layer.contents 赋同一个 IOSurface 指针，CA 按对象身份判定
    // 「没变化」而不再提交，窗口停在首帧；交替两块缓冲即可强制每帧刷新。
    CVPixelBufferRef _outBuffer[2];
    CGSize _outSize;
    NSUInteger _outNext;
}
@property (nonatomic, strong) CIContext *ciContext;
@property (nonatomic, strong) dispatch_queue_t renderQueue;
@property (nonatomic, strong, nullable) NSTrackingArea *trackingArea;
@property (nonatomic, assign, readwrite) CGSize videoSize;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSNumber *> *lastFlags;
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, assign) BOOL rightDragging;
@property (nonatomic, assign) BOOL otherDragging;
// 输入法组合中的文本（marked text）：只在本端显示提示层，合成完成才以 text 事件上行。
@property (nonatomic, copy, nullable) NSAttributedString *markedText;
@property (nonatomic, strong) CATextLayer *markedLayer;
// FR-10：远端光标叠加层（视频 layer 之上），只在主线程读写。
@property (nonatomic, strong, nullable) CALayer *cursorLayer;
@property (nonatomic, strong, nullable) NSTimer *cursorTimer;
@property (nonatomic, assign) CGPoint cursorLastPoint;      // 最近一次收到包的归一化坐标
@property (nonatomic, assign) NSTimeInterval cursorLastPacketAt;
@property (nonatomic, assign) BOOL cursorOverlayVisible;
@property (nonatomic, assign) BOOL cursorButtonDownState;
@property (nonatomic, assign) BOOL systemCursorHidden;
@property (nonatomic, assign) NSUInteger cursorEventsApplied;
@property (nonatomic, assign) NSUInteger cursorOverlayTimeouts;
@property (nonatomic, copy) NSString *cursorShapeName;
@property (nonatomic, assign) CGPoint cursorShapeHotspot;   // 形状内热点（左上原点，pt）
@property (nonatomic, assign) NSUInteger cursorShapeApps;
@property (nonatomic, assign, readwrite) double lastRenderMs;
@property (nonatomic, assign, readwrite) double maxRenderMs;
@property (nonatomic, assign, readwrite) double warmUpMs;
// 同一份 NSEvent 的重复投递判据（见 mouseMoved:）
@property (nonatomic, assign) BOOL hasLastMouseEvent;
@property (nonatomic, assign) NSTimeInterval lastMouseEventTimestamp;
@property (nonatomic, assign) NSPoint lastMouseEventPoint;
@end

@implementation M1FrameView

- (instancetype)initWithFrame:(NSRect)frameRect {
    if ((self = [super initWithFrame:frameRect])) {
        _closesOnEscape = YES;
        _renderQueue = dispatch_queue_create("m1.display.render", DISPATCH_QUEUE_SERIAL);
        _ciContext = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO,
        }];
        atomic_init(&_framesRendered, 0);
        atomic_init(&_framesDropped, 0);
        atomic_init(&_renderDropped, 0);
        atomic_init(&_renderFailed, 0);
        atomic_init(&_inputEmitted, 0);
        atomic_init(&_skippedOccluded, 0);
        atomic_init(&_pendingRenders, 0);
        atomic_init(&_maxPendingRenders, 0);
        atomic_init(&_maxQueueWaitUs, 0);
        atomic_init(&_maxMainWaitUs, 0);
        atomic_init(&_presentLatSamples, 0);
        atomic_store(&_lastPresentLatencyMs, 0.0);
        atomic_store(&_maxPresentLatencyMs, -60000.0);
        for (uint32_t i = 0; i < kM1RenderHistBuckets; i++) atomic_init(&_renderHist[i], 0);
        for (uint32_t i = 0; i < kM1PresentHistBuckets; i++) atomic_init(&_presentLatHist[i], 0);
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor blackColor].CGColor;
        // 与 M1AspectFitRect 的几何一致：等比适配 + 居中，黑边由 layer 自己补。
        self.layer.contentsGravity = kCAGravityResizeAspect;
        self.layer.magnificationFilter = kCAFilterLinear;
        // 输入法组合串提示层：layer.contents 会被每帧覆盖，组合串必须放在子层。
        _markedLayer = [CATextLayer layer];
        _markedLayer.hidden = YES;
        _markedLayer.alignmentMode = kCAAlignmentLeft;
        _markedLayer.wrapped = YES;
        _markedLayer.fontSize = 16;
        _markedLayer.foregroundColor = [NSColor whiteColor].CGColor;
        _markedLayer.backgroundColor = [[NSColor blackColor] colorWithAlphaComponent:0.65].CGColor;
        _markedLayer.cornerRadius = 3;
        _markedLayer.contentsScale = 2.0;
        [self.layer addSublayer:_markedLayer];
        // CIContext 首次转换要编译 GPU 管线，实测 623ms（之后 3.3ms）。和 VT 会话一样，
        // 这是进程内一次性成本，提前到握手期间做掉，否则整段压在首帧上。
        dispatch_async(_renderQueue, ^{ [self warmUpRenderPath]; });
    }
    return self;
}

// 交替复用两块 BGRA + IOSurface 输出缓冲；尺寸变化才重建。
// 必须在 renderQueue 上调用（唯一写入方）。
- (CVPixelBufferRef)nextOutputBufferForSize:(CGSize)size {
    if (!CGSizeEqualToSize(_outSize, size)) {
        for (int i = 0; i < 2; i++) {
            if (_outBuffer[i]) { CVPixelBufferRelease(_outBuffer[i]); _outBuffer[i] = NULL; }
        }
        _outSize = size;
        _outNext = 0;
    }
    NSUInteger idx = _outNext;
    _outNext = (_outNext + 1) % 2;
    if (_outBuffer[idx]) return _outBuffer[idx];
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, (size_t)size.width, (size_t)size.height,
                            kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess) {
        return NULL;
    }
    _outBuffer[idx] = pb;
    return pb;
}

- (CVPixelBufferRef)lastRenderedBuffer {
    // 借出，仅自检用；下一次渲染可能被重用
    return _outBuffer[(_outNext + 1) % 2];
}

// 用 16x16 的数据走完整条「CVPixelBuffer → CIImage → IOSurface」路径，结果直接丢弃。
- (void)warmUpRenderPath {
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess) {
        return;
    }
    double t0 = M1ViewNowMs();
    CIImage *image = [CIImage imageWithCVPixelBuffer:pb];
    CVPixelBufferRef out = image ? [self nextOutputBufferForSize:image.extent.size] : NULL;
    if (image && out) {
        [self.ciContext render:image toCVPixelBuffer:out
                        bounds:image.extent colorSpace:M1ViewSRGBColorSpace()];
    }
    self.warmUpMs = M1ViewNowMs() - t0;
    CVPixelBufferRelease(pb);
}

- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }

#pragma mark - 上屏

- (void)presentPixelBuffer:(CVPixelBufferRef)pb {
    [self presentPixelBuffer:pb capturedAtUs:0];
}

- (void)presentPixelBuffer:(CVPixelBufferRef)pb capturedAtUs:(uint64_t)capturedAtUs {
    if (!pb) return;

    // 积压保护只约束转换队列：主线程贴层慢不应被算成「渲染跟不上解码」。
    if (atomic_load(&_pendingRenders) >= kM1RenderBacklogLimit) {
        atomic_fetch_add(&_framesDropped, 1);
        atomic_fetch_add(&_renderDropped, 1);
        return;
    }
    double tPresent = M1ViewNowMs();
    uint32_t pending = (uint32_t)atomic_fetch_add(&_pendingRenders, 1) + 1;
    M1AtomicMaxU32(&_maxPendingRenders, pending);

    CVPixelBufferRef held = CVPixelBufferRetain(pb);
    CGSize size = CGSizeMake((CGFloat)CVPixelBufferGetWidth(pb),
                             (CGFloat)CVPixelBufferGetHeight(pb));

    dispatch_async(self.renderQueue, ^{
        double t0 = M1ViewNowMs();
        M1AtomicMaxU64(&self->_maxQueueWaitUs, (uint64_t)((t0 - tPresent) * 1000.0));
        CIImage *image = [CIImage imageWithCVPixelBuffer:held];
        CVPixelBufferRef out = image ? [self nextOutputBufferForSize:image.extent.size] : NULL;
        if (image && out) {
            // 渲染到 IOSurface 承载的 BGRA 缓冲：全程 GPU，没有 createCGImage 的
            // GPU→CPU 回读。3440×1440 下每帧 20 MB，回读实测 0.5~0.9 s/帧。
            [self.ciContext render:image
                     toCVPixelBuffer:out
                              bounds:image.extent
                          colorSpace:M1ViewSRGBColorSpace()];
        }
        double costMs = M1ViewNowMs() - t0;
        uint32_t bucket = costMs >= (double)kM1RenderHistBuckets
                        ? kM1RenderHistBuckets - 1 : (uint32_t)costMs;
        atomic_fetch_add(&self->_renderHist[bucket], 1);
        CVPixelBufferRelease(held);

        IOSurfaceRef surface = out ? CVPixelBufferGetIOSurface(out) : NULL;
        if (!surface) {
            atomic_fetch_sub(&self->_pendingRenders, 1);
            atomic_fetch_add(&self->_framesDropped, 1);
            atomic_fetch_add(&self->_renderFailed, 1);
            return;
        }
        // 转换已完成，先释放转换槽位；主线程贴层单独计量等待。
        atomic_fetch_sub(&self->_pendingRenders, 1);
        double tDone = M1ViewNowMs();
        // 主线程赋值期间缓冲可能因尺寸变化被换掉，先把 surface 自己留住。
        CFRetain(surface);
        dispatch_async(dispatch_get_main_queue(), ^{
            M1AtomicMaxU64(&self->_maxMainWaitUs,
                           (uint64_t)((M1ViewNowMs() - tDone) * 1000.0));
            // 窗口不可见时不要贴帧：CALayer 的 contents 赋值会等合成器提交，
            // 窗口被遮住/锁屏时实测阻塞到 0.3~3 s，把整条渲染队列堵死。
            NSWindow *win = self.window;
            if (win && (win.occlusionState & NSWindowOcclusionStateVisible) == 0) {
                CFRelease(surface);
                atomic_fetch_add(&self->_skippedOccluded, 1);
                return;
            }
            if (self.videoSize.width != size.width || self.videoSize.height != size.height) {
                self.videoSize = size;
                [self setNeedsLayout:YES];
            }
            // CALayer 支持直接把 IOSurface 当 contents（零拷贝上屏）。
            self.layer.contents = (__bridge id)surface;
            // A-02：参考钟必须在同一事务里更新，否则主线程积压时它停在旧读数。
            // 回调在 self.layer.contents 之后、blk 返回之前执行，交给 AppKit 一次提交。
            void (^commitHook)(void) = self.onPresentCommit;
            if (commitHook) commitHook();
            CFRelease(surface);
            self.lastRenderMs = costMs;
            if (costMs > self.maxRenderMs) self.maxRenderMs = costMs;
            atomic_fetch_add(&self->_framesRendered, 1);

            // A-02：贴层完成即结算。这里不含显示器扫描，也不含相机，
            // 得到的是 capture→render，而不是严格 glass-to-glass。
            if (capturedAtUs > 0) {
                double rawMs = ((double)M1WallClockUs() - (double)capturedAtUs) / 1000.0;
                double idx = rawMs + (double)kM1PresentHistBaseMs;
                if (idx >= 0 && idx < (double)kM1PresentHistBuckets) {
                    uint32_t bucket = (uint32_t)idx;
                    atomic_fetch_add(&self->_presentLatHist[bucket], 1);
                    atomic_fetch_add(&self->_presentLatSamples, 1);
                    atomic_store(&self->_lastPresentLatencyMs, rawMs);
                    double prevMax = atomic_load(&self->_maxPresentLatencyMs);
                    while (rawMs > prevMax &&
                           !atomic_compare_exchange_weak(&self->_maxPresentLatencyMs,
                                                         &prevMax, rawMs)) {
                        // 重试直到写入更大的值
                    }
                }
            }
        });
    });
}

- (void)dealloc {
    for (int i = 0; i < 2; i++) {
        if (_outBuffer[i]) CVPixelBufferRelease(_outBuffer[i]);
    }
    [_cursorTimer invalidate];
    [self unhideSystemCursorIfNeeded];
}

- (CGRect)videoRect {
    return M1AspectFitRect(self.videoSize, self.bounds);
}

- (NSUInteger)framesRendered { return (NSUInteger)atomic_load(&_framesRendered); }
- (NSUInteger)framesDropped  { return (NSUInteger)atomic_load(&_framesDropped); }
- (NSUInteger)renderDropped  { return (NSUInteger)atomic_load(&_renderDropped); }
- (NSUInteger)renderFailed   { return (NSUInteger)atomic_load(&_renderFailed); }
- (NSUInteger)maxPendingRenders { return (NSUInteger)atomic_load(&_maxPendingRenders); }
- (double)renderP50Ms { return M1HistPercentile(_renderHist, kM1RenderHistBuckets, 0.50); }
- (double)renderP95Ms { return M1HistPercentile(_renderHist, kM1RenderHistBuckets, 0.95); }
- (double)maxQueueWaitMs { return (double)atomic_load(&_maxQueueWaitUs) / 1000.0; }
- (double)maxMainWaitMs  { return (double)atomic_load(&_maxMainWaitUs) / 1000.0; }
- (NSUInteger)presentLatencySamples { return (NSUInteger)atomic_load(&_presentLatSamples); }
- (double)presentLatencyP50Ms {
    return M1HistPercentile(_presentLatHist, kM1PresentHistBuckets, 0.50)
         - (double)kM1PresentHistBaseMs;
}
- (double)presentLatencyP95Ms {
    return M1HistPercentile(_presentLatHist, kM1PresentHistBuckets, 0.95)
         - (double)kM1PresentHistBaseMs;
}
- (double)lastPresentLatencyMs { return atomic_load(&_lastPresentLatencyMs); }
- (double)maxPresentLatencyMs  { return atomic_load(&_maxPresentLatencyMs); }
- (NSUInteger)inputEventsEmitted { return (NSUInteger)atomic_load(&_inputEmitted); }
- (NSUInteger)framesSkippedOccluded { return (NSUInteger)atomic_load(&_skippedOccluded); }

#pragma mark - 输入：坐标与修饰键

- (NSDictionary<NSString *, NSNumber *> *)currentFlagsDict {
    NSEventModifierFlags f = [NSEvent modifierFlags];
    return @{
        @"cmd":   @((f & NSEventModifierFlagCommand) != 0),
        @"shift": @((f & NSEventModifierFlagShift) != 0),
        @"opt":   @((f & NSEventModifierFlagOption) != 0),
        @"ctrl":  @((f & NSEventModifierFlagControl) != 0),
        @"caps":  @((f & NSEventModifierFlagCapsLock) != 0),
    };
}

// 修饰键走「状态同步」而不是逐事件转发（PROTOCOL §3.1）：
// 只在状态变化时发一条全量 flags，省掉每个事件都带 flags 的冗余。
- (NSDictionary<NSString *, NSNumber *> *)syncModifierStateIfNeeded {
    NSDictionary<NSString *, NSNumber *> *now = [self currentFlagsDict];
    if (self.lastFlags && [self.lastFlags isEqualToDictionary:now]) return now;
    self.lastFlags = now;
    [self emitInputEvent:P1MakeFlagsEvent(now)];
    return now;
}

- (void)resetModifierState {
    self.lastFlags = nil;
    [self syncModifierStateIfNeeded];
}

- (void)emitInputEvent:(NSDictionary *)event {
    atomic_fetch_add(&_inputEmitted, 1);
    if (self.onInputEvent) self.onInputEvent(event);
}

// 事件坐标 → 归一化。落在黑边上返回 NO（不产生输入）：
// 黑边不属于目标屏内容，点它映射到边缘会造成「点不到但会点中角落」的错觉。
- (BOOL)normalizedPointForEvent:(NSEvent *)event out:(CGPoint *)out {
    CGRect rect = self.videoRect;
    if (rect.size.width <= 0 || rect.size.height <= 0) return NO;
    CGPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!CGRectContainsPoint(rect, p)) return NO;
    if (out) *out = M1NormalizedPointFromViewPoint(p, rect);
    return YES;
}

- (void)emitMouse:(NSEvent *)event button:(NSString *)button action:(NSString *)action {
    CGPoint p;
    if (![self normalizedPointForEvent:event out:&p]) return;
    NSDictionary *flags = [self syncModifierStateIfNeeded];
    [self emitInputEvent:P1MakeMouseEvent(self.displayID, p.x, p.y, button, action, flags)];
}

#pragma mark - 输入：鼠标

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.trackingArea) [self removeTrackingArea:self.trackingArea];
    // 用 NSTrackingActiveAlways 而不是 ...InKeyWindow：命令行起的 App 常常拿不到
    // key window（实测 inputEmitted 一直是 0），用 key window 限定就一个事件都收不到。
    NSTrackingAreaOptions opts = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                                 NSTrackingActiveAlways | NSTrackingInVisibleRect;
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                     options:opts
                                                       owner:self
                                                    userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

// 调试用：M1_INPUT_DEBUG=1 时把每个到达视图的鼠标事件打出来。
// 「驱动了真光标但主机一条都没收到」时，先看这一层有没有事件，能立刻把
// 「系统没派发」和「派发了但被后半段丢掉」分开。
- (void)mouseEntered:(NSEvent *)event {
    if (getenv("M1_INPUT_DEBUG")) {
        printf("[view] mouseEntered win=(%.0f,%.0f)\n", event.locationInWindow.x, event.locationInWindow.y);
    }
    [self.window makeFirstResponder:self];
    if (self.cursorOverlayVisible) [self hideSystemCursorIfNeeded];
    [self emitMouse:event button:@"left" action:@"move"];
}

- (void)mouseMoved:(NSEvent *)event {
    if (getenv("M1_INPUT_DEBUG")) {
        printf("[view] mouseMoved win=(%.0f,%.0f) ts=%.3f dragging=%d\n",
               event.locationInWindow.x, event.locationInWindow.y,
               event.timestamp, (int)self.dragging);
    }
    if (self.dragging) return;   // 拖动由 mouseDragged 负责，避免重复事件
    // 同一份 NSEvent 会被投两次：一次按 hit-test 命中视图，一次按 tracking area
    // 派给 owner（本视图既是命中视图又是 owner，且开了 NSTrackingMouseMoved）。
    // 实测每次移动都变成 2 条上行事件，白占一倍带宽；物理鼠标同样如此。
    // 同一事件的时间戳与窗口内坐标必然相同，按此去重，不影响真实连续移动。
    if (self.hasLastMouseEvent &&
        event.timestamp == self.lastMouseEventTimestamp &&
        NSEqualPoints(event.locationInWindow, self.lastMouseEventPoint)) {
        return;
    }
    self.hasLastMouseEvent = YES;
    self.lastMouseEventTimestamp = event.timestamp;
    self.lastMouseEventPoint = event.locationInWindow;
    [self emitMouse:event button:@"left" action:@"move"];
}

- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    self.dragging = YES;
    [self emitMouse:event button:@"left" action:@"down"];
}

- (void)mouseDragged:(NSEvent *)event {
    [self emitMouse:event button:@"left" action:@"drag"];
}

- (void)mouseUp:(NSEvent *)event {
    self.dragging = NO;
    [self emitMouse:event button:@"left" action:@"up"];
}

- (void)rightMouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    self.rightDragging = YES;
    [self emitMouse:event button:@"right" action:@"down"];
}

- (void)rightMouseDragged:(NSEvent *)event {
    [self emitMouse:event button:@"right" action:@"drag"];
}

- (void)rightMouseUp:(NSEvent *)event {
    self.rightDragging = NO;
    [self emitMouse:event button:@"right" action:@"up"];
}

- (void)otherMouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    self.otherDragging = YES;
    [self emitMouse:event button:@"other" action:@"down"];
}

- (void)otherMouseDragged:(NSEvent *)event {
    [self emitMouse:event button:@"other" action:@"drag"];
}

- (void)otherMouseUp:(NSEvent *)event {
    self.otherDragging = NO;
    [self emitMouse:event button:@"other" action:@"up"];
}

- (void)scrollWheel:(NSEvent *)event {
    NSDictionary *flags = [self syncModifierStateIfNeeded];
    // 方向与 NSEvent 的 scrollingDelta 同向；Host 侧直接进 CGEventCreateScrollWheelEvent。
    [self emitInputEvent:P1MakeScrollEvent(self.displayID,
                                           event.scrollingDeltaX,
                                           event.scrollingDeltaY,
                                           flags)];
}

#pragma mark - 输入：键盘

- (void)keyDown:(NSEvent *)event {
    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    // 沉浸模式热键先于输入法：Cmd+Opt+F 在中文输入法里也是「切换简繁」，必须先截走。
    if ((mods & (NSEventModifierFlagCommand | NSEventModifierFlagOption)) ==
        (NSEventModifierFlagCommand | NSEventModifierFlagOption) &&
        [[event.charactersIgnoringModifiers lowercaseString] isEqualToString:@"f"] &&
        self.onToggleImmersive) {
        self.onToggleImmersive();
        return;
    }
    if (self.closesOnEscape && event.keyCode == 53) {
        if (self.onCloseRequest) self.onCloseRequest();
        return;
    }
    NSDictionary *flags = [self syncModifierStateIfNeeded];
    // cmd/ctrl/opt 组合按快捷键处理：不发 unicode（否则会把快捷键字符打进远端文本），
    // 也不给输入法（组合阶段没有 IME 语义）。
    if (mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) {
        [self emitInputEvent:P1MakeKeyEvent(self.displayID, event.keyCode, nil, flags)];
        return;
    }
    // 普通键入先交给输入法（拼音/日文/emoji）：组合中的按键不上行，上屏时走 text。
    if ([self.inputContext handleEvent:event]) return;
    [self emitInputEvent:P1MakeKeyEvent(self.displayID, event.keyCode,
                                        M1PrintableCharacters(event), flags)];
}

- (void)keyUp:(NSEvent *)event {
    // 协议里 key 不带 down/up 位（Host 侧成对注入），这里只在 keyDown 发一次，
    // 避免同一按键被注入两遍。重复键（长按）由 keyDown 的 repeat 自然覆盖。
}

- (void)flagsChanged:(NSEvent *)event {
    [self syncModifierStateIfNeeded];
}

#pragma mark - 输入法（NSTextInputClient，FR-06）

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange
       replacementRange:(NSRange)replacementRange {
    if ([string isKindOfClass:[NSAttributedString class]]) {
        self.markedText = string;
    } else if ([string isKindOfClass:[NSString class]] && [(NSString *)string length] > 0) {
        self.markedText = [[NSAttributedString alloc] initWithString:string];
    } else {
        self.markedText = nil;
    }
    [self updateMarkedLayer];
}

- (void)unmarkText {
    self.markedText = nil;
    [self updateMarkedLayer];
}

- (BOOL)hasMarkedText { return self.markedText.length > 0; }

- (NSRange)markedRange {
    return self.markedText.length > 0 ? NSMakeRange(0, self.markedText.length)
                                      : NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange { return NSMakeRange(NSNotFound, 0); }

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range
                                                actualRange:(NSRangePointer)actualRange {
    return nil;
}

// 组合串显示在左下角；给输入法候选窗一个锚点（屏幕坐标）。
- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    NSRect caret = NSMakeRect(NSMinX(self.bounds) + 10, NSMinY(self.bounds) + 10, 1, 22);
    if (self.window) {
        NSRect inWindow = [self convertRect:caret toView:nil];
        return [self.window convertRectToScreen:inWindow];
    }
    return caret;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point { return 0; }

- (void)doCommandBySelector:(SEL)selector {
    const char *name = sel_getName(selector);
    // 组合中 Esc = 取消候选，不能当“退出会话”。
    if (strcmp(name, "cancelOperation:") == 0) {
        [self unmarkText];
        return;
    }
    CGKeyCode code = 0xFFFF;
    if (strcmp(name, "insertNewline:") == 0) code = 36;
    else if (strcmp(name, "insertTab:") == 0) code = 48;
    else if (strcmp(name, "deleteBackward:") == 0) code = 51;
    else if (strcmp(name, "deleteForward:") == 0) code = 117;
    else if (strcmp(name, "moveLeft:") == 0) code = 123;
    else if (strcmp(name, "moveRight:") == 0) code = 124;
    else if (strcmp(name, "moveDown:") == 0) code = 125;
    else if (strcmp(name, "moveUp:") == 0) code = 126;
    if (code == 0xFFFF) return;   // 其余编辑命令没有远端语义，丢弃
    NSDictionary *flags = [self syncModifierStateIfNeeded];
    [self emitInputEvent:P1MakeKeyEvent(self.displayID, code, nil, flags)];
}

// 组合完成：整串文本一次上行，Host 侧用 unicode 直接注入（不经 Host 输入法）。
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    NSString *text = nil;
    if ([string isKindOfClass:[NSAttributedString class]]) {
        text = [(NSAttributedString *)string string];
    } else if ([string isKindOfClass:[NSString class]]) {
        text = string;
    }
    [self unmarkText];
    if (text.length == 0) return;
    NSDictionary *flags = [self syncModifierStateIfNeeded];
    [self emitInputEvent:P1MakeTextEvent(self.displayID, text, flags)];
}

- (void)updateMarkedLayer {
    if (self.markedText.length == 0) {
        self.markedLayer.hidden = YES;
        self.markedLayer.string = nil;
        return;
    }
    self.markedLayer.hidden = NO;
    self.markedLayer.string = self.markedText;
    CGFloat maxW = MAX(120.0, NSWidth(self.bounds) - 20.0);
    CGSize size = [self.markedText size];
    CGFloat w = MIN(maxW, size.width + 16.0);
    CGFloat h = MAX(24.0, size.height + 8.0);
    self.markedLayer.frame = CGRectMake(NSMinX(self.bounds) + 10,
                                        NSMinY(self.bounds) + 10, w, h);
    if (self.window) self.markedLayer.contentsScale = self.window.backingScaleFactor;
}

#pragma mark - FR-10 远端光标叠加层

static const CGFloat kM1CursorArrowW = 18.0;
static const CGFloat kM1CursorArrowH = 24.0;
static const NSTimeInterval kM1CursorStaleAfter = 0.25;   // 秒；主机静止也有 200ms 保活包

static BOOL M1CursorBuiltinKnown(NSString *name) {
    static NSArray<NSString *> *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        known = @[ @"arrow", @"ibeam", @"hand", @"resize-h", @"resize-v" ];
    });
    return [name isKindOfClass:[NSString class]] && [known containsObject:name];
}

// 内置形状几何与热点，必须与 M1StreamSession 的采样表一致（形状全局、热点按形状固定）。
static void M1CursorBuiltinGeometry(NSString *builtin, CGFloat *w, CGFloat *h,
                                    CGFloat *hx, CGFloat *hy) {
    CGFloat gw = kM1CursorArrowW, gh = kM1CursorArrowH, ghx = 1, ghy = 1;
    if ([builtin isEqualToString:@"ibeam"])          { gw = 12; gh = 24; ghx = 6;  ghy = 11; }
    else if ([builtin isEqualToString:@"hand"])      { gw = 20; gh = 20; ghx = 10; ghy = 2; }
    else if ([builtin isEqualToString:@"resize-h"])  { gw = 24; gh = 12; ghx = 12; ghy = 6; }
    else if ([builtin isEqualToString:@"resize-v"])  { gw = 12; gh = 24; ghx = 6;  ghy = 12; }
    if (w) *w = gw;
    if (h) *h = gh;
    if (hx) *hx = ghx;
    if (hy) *hy = ghy;
}

// 2x 内置形状：白填充/白描边打底 + 黑描边，深浅背景都看得清。
static CGImageRef M1CreateCursorShapeImage(NSString *builtin) {
    if (!M1CursorBuiltinKnown(builtin)) builtin = @"arrow";
    CGFloat w = 0, h = 0;
    M1CursorBuiltinGeometry(builtin, &w, &h, NULL, NULL);
    size_t pw = (size_t)(w * 2), ph = (size_t)(h * 2);
    CGContextRef ctx = CGBitmapContextCreate(NULL, pw, ph, 8, 0, M1ViewSRGBColorSpace(),
                                             kCGImageAlphaPremultipliedLast);
    if (!ctx) return NULL;
    // 翻成「y 向下」再画，图层 contents 才会以左上为原点显示。
    CGContextTranslateCTM(ctx, 0, ph);
    CGContextScaleCTM(ctx, 2.0, -2.0);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);

    CGMutablePathRef path = CGPathCreateMutable();
    BOOL fill = YES;
    if ([builtin isEqualToString:@"ibeam"]) {
        CGPathMoveToPoint(path, NULL, 6, 2);
        CGPathAddLineToPoint(path, NULL, 6, 22);
        CGPathMoveToPoint(path, NULL, 3, 2);
        CGPathAddLineToPoint(path, NULL, 9, 2);
        CGPathMoveToPoint(path, NULL, 3, 22);
        CGPathAddLineToPoint(path, NULL, 9, 22);
        fill = NO;
    } else if ([builtin isEqualToString:@"resize-h"]) {
        CGPathMoveToPoint(path, NULL, 2, 6);
        CGPathAddLineToPoint(path, NULL, 22, 6);
        CGPathMoveToPoint(path, NULL, 6, 3);
        CGPathAddLineToPoint(path, NULL, 2, 6);
        CGPathAddLineToPoint(path, NULL, 6, 9);
        CGPathMoveToPoint(path, NULL, 18, 3);
        CGPathAddLineToPoint(path, NULL, 22, 6);
        CGPathAddLineToPoint(path, NULL, 18, 9);
        fill = NO;
    } else if ([builtin isEqualToString:@"resize-v"]) {
        CGPathMoveToPoint(path, NULL, 6, 2);
        CGPathAddLineToPoint(path, NULL, 6, 22);
        CGPathMoveToPoint(path, NULL, 3, 6);
        CGPathAddLineToPoint(path, NULL, 6, 2);
        CGPathAddLineToPoint(path, NULL, 9, 6);
        CGPathMoveToPoint(path, NULL, 3, 18);
        CGPathAddLineToPoint(path, NULL, 6, 22);
        CGPathAddLineToPoint(path, NULL, 9, 18);
        fill = NO;
    } else if ([builtin isEqualToString:@"hand"]) {
        CGPathAddRoundedRect(path, NULL, CGRectMake(8.2, 2.0, 3.6, 12.0), 1.8, 1.8);
        CGPathAddRoundedRect(path, NULL, CGRectMake(4.5, 7.5, 11.5, 10.5), 3.2, 3.2);
        fill = YES;
    } else {
        CGPathMoveToPoint(path, NULL, 1.0, 1.0);
        CGPathAddLineToPoint(path, NULL, 1.0, 18.5);
        CGPathAddLineToPoint(path, NULL, 6.0, 13.5);
        CGPathAddLineToPoint(path, NULL, 9.0, 21.0);
        CGPathAddLineToPoint(path, NULL, 12.0, 19.7);
        CGPathAddLineToPoint(path, NULL, 9.1, 12.3);
        CGPathAddLineToPoint(path, NULL, 15.5, 12.3);
        CGPathCloseSubpath(path);
        fill = YES;
    }

    if (fill) {
        CGContextAddPath(ctx, path);
        CGContextSetFillColorWithColor(ctx, CGColorGetConstantColor(kCGColorWhite));
        CGContextFillPath(ctx);
        CGContextAddPath(ctx, path);
        CGContextSetLineWidth(ctx, 1.4);
        CGContextSetStrokeColorWithColor(ctx, CGColorGetConstantColor(kCGColorBlack));
        CGContextStrokePath(ctx);
    } else {
        CGContextAddPath(ctx, path);
        CGContextSetLineWidth(ctx, 3.6);
        CGContextSetStrokeColorWithColor(ctx, CGColorGetConstantColor(kCGColorWhite));
        CGContextStrokePath(ctx);
        CGContextAddPath(ctx, path);
        CGContextSetLineWidth(ctx, 1.4);
        CGContextSetStrokeColorWithColor(ctx, CGColorGetConstantColor(kCGColorBlack));
        CGContextStrokePath(ctx);
    }
    CGPathRelease(path);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return img;
}

- (CALayer *)ensureCursorLayer {
    if (self.cursorLayer) return self.cursorLayer;
    CGFloat w = 0, h = 0, hx = 0, hy = 0;
    M1CursorBuiltinGeometry(@"arrow", &w, &h, &hx, &hy);
    CALayer *l = [CALayer layer];
    l.bounds = CGRectMake(0, 0, w, h);
    l.anchorPoint = CGPointMake(0, 1);   // 左上角对齐 position（再按热点偏移）
    l.contentsScale = 2.0;
    l.contentsGravity = kCAGravityResize;
    l.hidden = YES;
    l.zPosition = 20;
    [self.layer addSublayer:l];
    self.cursorLayer = l;
    self.cursorShapeName = @"arrow";
    self.cursorShapeHotspot = CGPointMake(hx, hy);
    CGImageRef img = M1CreateCursorShapeImage(@"arrow");
    if (img) {
        l.contents = (__bridge id)img;
        CGImageRelease(img);
    }
    return l;
}

- (void)installBuiltinCursorShape:(NSString *)builtin {
    if (!self.cursorLayer) return;
    NSString *name = M1CursorBuiltinKnown(builtin) ? builtin : @"arrow";
    CGImageRef img = M1CreateCursorShapeImage(name);
    if (!img) return;
    CGFloat w = 0, h = 0, hx = 0, hy = 0;
    M1CursorBuiltinGeometry(name, &w, &h, &hx, &hy);
    self.cursorLayer.bounds = CGRectMake(0, 0, w, h);
    self.cursorLayer.contents = (__bridge id)img;
    CGImageRelease(img);
    self.cursorShapeName = name;
    self.cursorShapeHotspot = CGPointMake(hx, hy);
}

- (void)updateCursorShapeWithBuiltin:(NSString *)builtin {
    if (![NSThread isMainThread]) {
        NSString *name = [builtin copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateCursorShapeWithBuiltin:name];
        });
        return;
    }
    [self ensureCursorLayer];
    [self installBuiltinCursorShape:builtin];
    self.cursorShapeApps += 1;
    [self positionCursorLayer];
}

- (void)updateCursorShapeWithPNGData:(NSData *)pngData hotspot:(CGPoint)hotspot {
    if (![NSThread isMainThread]) {
        NSData *data = [pngData copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateCursorShapeWithPNGData:data hotspot:hotspot];
        });
        return;
    }
    NSImage *image = [[NSImage alloc] initWithData:pngData];
    CGImageRef cg = image ? [image CGImageForProposedRect:NULL context:NULL hints:NULL] : NULL;
    if (!cg) return;
    CGFloat w = image.size.width, h = image.size.height;
    if (w <= 0 || h <= 0 || w > 128 || h > 128) return;
    [self ensureCursorLayer];
    self.cursorLayer.bounds = CGRectMake(0, 0, w, h);
    self.cursorLayer.contents = (__bridge id)cg;
    self.cursorShapeName = @"png";
    self.cursorShapeHotspot = CGPointMake(MIN(MAX(hotspot.x, 0.0), w - 1.0),
                                          MIN(MAX(hotspot.y, 0.0), h - 1.0));
    self.cursorShapeApps += 1;
    [self positionCursorLayer];
}

- (void)positionCursorLayer {
    CGRect rect = self.videoRect;
    if (rect.size.width <= 0 || rect.size.height <= 0) return;
    CGFloat x = rect.origin.x + self.cursorLastPoint.x * rect.size.width;
    // 协议 y 从画面顶部起算；视图坐标从底部起算。
    CGFloat yTop = rect.origin.y + rect.size.height * (1.0 - self.cursorLastPoint.y);
    // 图层锚点 (0,1) 对齐的是左上角；热点在形状内 (hx,hy)，因此左上角 = 光标点 − 热点。
    CGPoint hotspot = self.cursorShapeHotspot;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.cursorLayer.position = CGPointMake(x - hotspot.x, yTop + hotspot.y);
    [CATransaction commit];
}

- (BOOL)pointerInsideView {
    NSWindow *win = self.window;
    if (!win) return NO;
    NSPoint p = [self convertPoint:win.mouseLocationOutsideOfEventStream fromView:nil];
    return NSPointInRect(p, self.bounds);
}

- (void)hideSystemCursorIfNeeded {
    if (self.systemCursorHidden) return;
    [NSCursor hide];
    self.systemCursorHidden = YES;
}

- (void)unhideSystemCursorIfNeeded {
    if (!self.systemCursorHidden) return;
    [NSCursor unhide];
    self.systemCursorHidden = NO;
}

- (void)startCursorStaleTimerIfNeeded {
    if (self.cursorTimer) return;
    NSTimer *t = [NSTimer timerWithTimeInterval:0.1 target:self
                                       selector:@selector(cursorStaleTick)
                                       userInfo:nil repeats:YES];
    // CommonModes：拖动/菜单跟踪期间也要跑，否则拖窗口时叠加层停摆。
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    self.cursorTimer = t;
}

- (void)cursorStaleTick {
    if (CACurrentMediaTime() - self.cursorLastPacketAt <= kM1CursorStaleAfter) return;
    if (self.cursorOverlayVisible) self.cursorOverlayTimeouts += 1;
    self.cursorOverlayVisible = NO;
    self.cursorLayer.hidden = YES;
    [self unhideSystemCursorIfNeeded];
}

- (void)updateCursorAtNormalizedPoint:(CGPoint)point
                              visible:(BOOL)visible
                           buttonDown:(BOOL)buttonDown {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateCursorAtNormalizedPoint:point visible:visible buttonDown:buttonDown];
        });
        return;
    }
    self.cursorEventsApplied += 1;
    self.cursorLastPacketAt = CACurrentMediaTime();
    [self startCursorStaleTimerIfNeeded];
    if (!visible) {
        // 主机指针不在这块屏：叠加层收起，但本机指针的隐藏状态留给
        // 超时/离开视图恢复（远程画面此刻也没有指针，露出本机会误导）。
        self.cursorOverlayVisible = NO;
        self.cursorLayer.hidden = YES;
        return;
    }
    self.cursorLastPoint = CGPointMake(MIN(MAX(point.x, 0.0), 1.0),
                                       MIN(MAX(point.y, 0.0), 1.0));
    self.cursorButtonDownState = buttonDown;
    [self ensureCursorLayer];
    self.cursorLayer.hidden = NO;
    self.cursorOverlayVisible = YES;
    [self positionCursorLayer];
    if ([self pointerInsideView]) [self hideSystemCursorIfNeeded];
}

- (void)resetCursorOverlay {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self resetCursorOverlay]; });
        return;
    }
    [self.cursorTimer invalidate];
    self.cursorTimer = nil;
    self.cursorOverlayVisible = NO;
    self.cursorLayer.hidden = YES;
    [self unhideSystemCursorIfNeeded];
}

- (void)layout {
    [super layout];
    if (self.cursorOverlayVisible) [self positionCursorLayer];
}

- (void)mouseExited:(NSEvent *)event {
    // 指针离开视图（含黑边）后本机指针必须恢复：此时它才代表真实交互位置。
    [self unhideSystemCursorIfNeeded];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (!self.window) [self resetCursorOverlay];
    [self updateMarkedLayer];
}

@end
