//
//  main.swift
//  VeilRD client
//
//  产品入口（第 3 轮）：Swift 主 + ObjC 桥，消费 RDPKit / ProtocolCodec 静态库。
//  --selftest 跑纯逻辑自检（配对 / 会话 / 输入 / 解码预热 / 上屏视图构造）；
//  默认输出 D-02 桥接演示。真实窗口与 QUIC 收流仍在 stream_probe，后续并入本入口。
//

import Foundation
import AppKit

// MARK: - Swift 实现的会话驱动（mock，验证 Swift → ObjC protocol 桥接）

@objc final class SwiftMockDriver: NSObject, M1SessionDriver {
    private(set) var calls: [String] = []

    func acquireSleepAssertion(_ error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("sleep+"); return true
    }
    func releaseSleepAssertion() { calls.append("sleep-") }
    func createVirtualDisplays(_ specs: [[AnyHashable: Any]], error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("create"); return true
    }
    func replaceVirtualDisplays(_ specs: [[AnyHashable: Any]], error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("replace"); return true
    }
    func createdDisplayIDs() -> [NSNumber] { return [101, 102] }
    func snapshotAndDisablePhysicalExcept(_ keepIDs: [NSNumber], error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("disable"); return true
    }
    func verifyIsolation(_ error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("isolate"); return true
    }
    func injectUnlockCredential(_ credential: String, error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("inject"); return true
    }
    func restorePhysicalAndDestroyDisplays(_ error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("restore"); return true
    }
    func lockScreen(_ error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        calls.append("lock"); return true
    }
}

// MARK: - 演示

func banner(_ s: String) { print("\n=== \(s) ===") }

func demoPairing() {
    banner("配对 / TOFU（ObjC 纯逻辑，Swift 调用）")
    let state = M1PairingState(store: M1InMemoryPairingStore())
    let now = Date().timeIntervalSince1970
    let code = state.issueCode(atTime: now)
    print("签发配对码: \(code) (6位=\(M1IsValidPairingCode(code)))")
    let fp = String(repeating: "ab", count: 32) // 64 hex
    var bound: String?
    do { bound = try state.confirm(code: code, fingerprint: fp, atTime: now + 1) } catch {}
    print("配对成功: \(bound != nil), isPaired=\(state.isPaired)")
    var okSame = false, okBad = true
    do { try state.verify(fingerprint: fp); okSame = true } catch {}
    let fpBad = String(repeating: "cd", count: 32)
    do { try state.verify(fingerprint: fpBad); okBad = true } catch { okBad = false }
    print("TOFU 一致=\(okSame), 变更拒绝=\(!okBad)")
}

func demoTakeover() {
    banner("现场接管手势（ObjC 纯逻辑，Swift 驱动）")
    let det = M1TakeoverDetector()
    let t = Date().timeIntervalSince1970
    _ = det.handle(signal: .shiftDown, atTime: t)
    _ = det.tick(atTime: t + 3.1)
    print("Shift 按住 3.1s → pendingDisconnect=\(det.pendingDisconnect)")
    let v = det.handle(signal: .hotplug, atTime: t + 3.2)
    print("热插拔 fail-safe → verdict=\(v.rawValue) (4=ForceDisconnect)")
}

func demoSession() {
    banner("会话生命周期（Swift 实现 ObjC protocol → ObjC 协调器）")
    let driver = SwiftMockDriver()
    let coord = M1SessionCoordinator(driver: driver)
    let specs: [[AnyHashable: Any]] = [["width": 1920, "height": 1080]]
    var started = false
    do { try coord.start(specs: specs, needsLogin: false, credential: nil); started = true } catch {}
    print("start=\(started), phase=\(M1HostSessionPhaseName(coord.phase))")
    print("调用序列: \(driver.calls.joined(separator: " → "))")
    _ = try? coord.endSession()
    print("end 后 phase=\(M1HostSessionPhaseName(coord.phase))")
    print("完整序列: \(driver.calls.joined(separator: " → "))")
}

func demoInputAndIsolation() {
    banner("输入计划 / C-09 隔离（ObjC 纯函数，Swift 调用）")
    let rect = CGRect(x: 100, y: 200, width: 1920, height: 1080)
    var planErr: NSError?
    let plan = injectionPlan(event: ["kind": "mouse", "displayID": 101,
                                "x": 0.5, "y": 0.5, "button": "left",
                                "action": "down", "flags": ["shift": 1]] as [AnyHashable: Any],
                               targetRect: rect, &planErr)
    print("鼠标计划: \(plan?.description ?? "nil")")
    let leaked = isolationLeakedDisplays(active: [101, 102, 999], sessionVirtuals: [101, 102])
    print("C-09 泄漏物理屏: \(leaked?.description ?? "none（隔离干净）")")
    let seq = credentialEventSequence("中")
    print("中文凭据事件数=\(seq.count) (含 Return)")
}

func demoRenderPipeline() {
    banner("渲染 / 解码（RDPKit 真实模块）")
    M1FrameReceiver.prewarmDecoder()
    let fitted = aspectFitRect(videoSize: CGSize(width: 1920, height: 1080),
                               bounds: CGRect(x: 0, y: 0, width: 1280, height: 720))
    let view = M1FrameView(frame: CGRect(x: 0, y: 0, width: 1280, height: 720))
    let p = normalizedPoint(fromViewPoint: CGPoint(x: fitted.midX, y: fitted.minY),
                            videoRect: fitted)
    print("解码器预热完成；letterbox=\(fitted)；上屏视图=\(type(of: view))；归一化点=(\(p.x), \(p.y))")
}

func runSelftest() -> Bool {
    let state = M1PairingState(store: M1InMemoryPairingStore())
    let now = Date().timeIntervalSince1970
    let code = state.issueCode(atTime: now)
    guard M1IsValidPairingCode(code) else { return false }

    let driver = SwiftMockDriver()
    let coord = M1SessionCoordinator(driver: driver)
    var started = false
    do { try coord.start(specs: [["width": 1280, "height": 720]], needsLogin: false, credential: nil); started = true } catch {}
    guard started else { return false }
    _ = try? coord.endSession()
    guard M1HostSessionPhaseName(coord.phase).contains("Idle") ||
          M1HostSessionPhaseName(coord.phase).contains("Locked") else { return false }

    let flag = eventFlags(fromDict: ["shift": 1, "cmd": 1])
    let viewRect = aspectFitRect(videoSize: CGSize(width: 1920, height: 1080),
                                 bounds: CGRect(x: 0, y: 0, width: 1280, height: 720))
    guard viewRect.width > 0, flag != 0 else { return false }

    M1FrameReceiver.prewarmDecoder()
    let view = M1FrameView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    guard view.frame.width == 320 else { return false }
    print("VeilRD client selftest PASS")
    return true
}

// MARK: - --connect：真实 QUIC 收流 / 上屏 / 输入回传

func parseSize(_ s: String) -> (Int, Int)? {
    let parts = s.split(separator: "x", omittingEmptySubsequences: false)
    guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { return nil }
    return (w, h)
}

/// A-02（玻璃到玻璃，时钟+截屏替代法）的**本机参考钟**（`--ref-barcode`）。
///
/// 为什么放在客户端进程内：副屏（显示器各自独立 Space）上由**另一个进程**创建的窗口
/// 拿不到合成——实测 orderFrontRegardless / 激活 / screenSaver 层级 / 全局坐标 setFrame
/// 全部无效，副屏始终只有壁纸；而客户端自己的窗口本来就在那块屏上。
/// 参考钟作为本窗口的子视图 ⇒ 与远端画面在**同一帧**合成，截屏时刻不参与计算：
///     延迟 = 参考钟读数 − 流里条码读数
/// 条码格式与 `Scripts/tests/a02/a02_clock.m` 完全一致（48 位 epoch 毫秒 + 8 位校验，
/// 青色外框 = 本机参考，洋红外框 = 被采集的画面）。
final class A02RefBarcodeView: NSView {
    private var lastCommitMs: UInt64 = 0
    override var isFlipped: Bool { true }

    /// 只能由 M1FrameView.onPresentCommit 调用：与视频 layer.contents 在同一次
    /// 主线程事务里改 contents，保证截屏看到的青钟读数就是这一帧提交时的读数。
    /// 用 Timer 重绘会在主线程积压时冻结（实测把 713ms 测成 100ms）。
    func refresh() {
        wantsLayer = true
        let wInt = max(1, Int(bounds.width.rounded(.up)))
        let hInt = max(1, Int(bounds.height.rounded(.up)))
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        lastCommitMs = ms
        guard let ctx = CGContext(data: nil, width: wInt, height: hInt,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: wInt, height: hInt))

        var bytes = [UInt8](repeating: 0, count: 7)
        for i in 0..<6 { bytes[i] = UInt8((ms >> UInt64(8 * (5 - i))) & 0xFF) }
        var xr: UInt8 = 0
        for i in 0..<6 { xr ^= bytes[i] }
        bytes[6] = xr ^ 0xA5

        let w = CGFloat(wInt), h = CGFloat(hInt)
        let stripW = w * 0.92
        let c = stripW / 56
        let x0 = (w - stripW) / 2
        let y0 = (h - 4 * c) / 2
        // 位图上下文原点在左下，翻成 UI 的左上原点（与 a02_clock 一致）。
        ctx.translateBy(x: 0, y: h)
        ctx.scaleBy(x: 1, y: -1)

        ctx.setFillColor(NSColor(calibratedRed: 0, green: 1, blue: 1, alpha: 1).cgColor)
        ctx.fill(CGRect(x: x0 - c / 2, y: y0 - c / 2, width: stripW + c, height: 4 * c))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: x0, y: y0, width: stripW, height: c))
        ctx.fill(CGRect(x: x0, y: y0 + c, width: stripW, height: c))
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: x0, y: y0 + 2 * c, width: stripW, height: c))
        for i in 0..<56 {
            if ((bytes[i / 8] >> UInt8(7 - i % 8)) & 1) == 1 { continue }
            let inset = c * 0.12
            ctx.fill(CGRect(x: x0 + CGFloat(i) * c + inset, y: y0 + c + inset,
                            width: c - 2 * inset, height: c - 2 * inset))
        }
        if let img = ctx.makeImage() { layer?.contents = img }
    }
}

/// 一块远程屏在本地的窗口/视图。
final class DisplaySlot {    let window: NSWindow
    let view: M1FrameView
    var displayID: UInt32 = 0
    var inputSent = 0
    var inputFailed = 0
    var savedFrame: NSRect?

    init(window: NSWindow, view: M1FrameView) {
        self.window = window
        self.view = view
    }
}

/// 帧队列（每屏一条）→ 主线程视图的路由。帧可能在绑定 displayID 之前到达，
/// 单屏时按唯一视图兜底，多屏时丢弃未绑定屏的帧（下一帧即可补上）。
final class DisplayRouter {
    private let lock = NSLock()
    private var views: [UInt32: M1FrameView] = [:]
    // 形状是全局的（不分屏）；窗口晚建/换屏后要补一次，否则新视图停在默认箭头。
    private var lastBuiltinShape: String?
    private var lastPNGShape: (Data, CGPoint)?

    func bind(_ view: M1FrameView, displayID: UInt32) {
        lock.lock()
        views[displayID] = view
        let builtin = lastBuiltinShape
        let png = lastPNGShape
        lock.unlock()
        if let b = builtin {
            view.updateCursorShape(withBuiltin: b)
        } else if let p = png {
            view.updateCursorShape(withPNGData: p.0, hotspot: p.1)
        }
    }

    /// M4.1b：Host 上报的光标形状应用到所有窗口（形状全局，只有位置按屏）。
    func applyCursorShape(_ shape: [AnyHashable: Any]) {
        let hx = CGFloat((shape["hotspotX"] as? NSNumber)?.doubleValue ?? 0)
        let hy = CGFloat((shape["hotspotY"] as? NSNumber)?.doubleValue ?? 0)
        let builtin = shape["builtin"] as? String
        let png = shape["pngData"] as? Data
        guard builtin != nil || png != nil else { return }
        lock.lock()
        if let b = builtin {
            lastBuiltinShape = b
            lastPNGShape = nil
        } else if let p = png {
            lastPNGShape = (p, CGPoint(x: hx, y: hy))
            lastBuiltinShape = nil
        }
        let all = Array(views.values)
        lock.unlock()
        for v in all {
            if let b = builtin {
                v.updateCursorShape(withBuiltin: b)
            } else if let p = png {
                v.updateCursorShape(withPNGData: p, hotspot: CGPoint(x: hx, y: hy))
            }
        }
    }

    func view(for displayID: UInt32) -> M1FrameView? {
        lock.lock()
        defer { lock.unlock() }
        if let v = views[displayID] { return v }
        return views.count == 1 ? views.values.first : nil
    }

    /// 换屏后旧 displayID 的绑定必须清掉，否则旧屏迟到帧会往已关闭的窗口上贴。
    /// 同时收起光标叠加层并恢复本机指针（否则换屏后指针一直不可见）。
    func reset() {
        lock.lock()
        let all = Array(views.values)
        views.removeAll()
        lock.unlock()
        for v in all { v.resetCursorOverlay() }
    }
}

func runConnect() -> Int32 {
    let args = CommandLine.arguments
    func arg(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    func argValues(_ name: String) -> [String] {
        var out: [String] = []
        var i = 0
        while i + 1 < args.count {
            if args[i] == name { out.append(args[i + 1]); i += 2 } else { i += 1 }
        }
        return out
    }
    guard let connectHost = arg("--connect"),
          let portText = arg("--port"), let port = UInt16(portText) else {
        print("✗ --connect 需要 --connect IP --port N [--fingerprint HEX]")
        return 1
    }
    // B4：主机指纹持久化。首次配对给 --fingerprint，STREAMING 后写入钥匙串；
    // 之后可省略，靠已保存的钉死值走 TOFU。
    let pinStore = M1KeychainPairingStore(service: M1PairingKeychainService,
                                          account: M1PairingAccountClientPinsHost)
    let cliFingerprint: String?
    if let raw = arg("--fingerprint") {
        guard let norm = M1NormalizeFingerprint(raw) else {
            print("✗ --fingerprint 不是合法 SHA-256 指纹")
            return 1
        }
        cliFingerprint = norm
    } else {
        cliFingerprint = nil
    }
    guard let fingerprint = cliFingerprint ?? pinStore.loadFingerprint() else {
        print("✗ 没有可用的主机指纹：首次配对请带 --fingerprint HEX（成功后自动保存）")
        return 1
    }
    if cliFingerprint == nil {
        print("复用已保存的主机指纹 \(fingerprint)（--forget-pairing 清除）")
    }
    let durationMs = Int(arg("--duration-ms") ?? "5000") ?? 5000
    let waitMs = UInt32(arg("--wait-ms") ?? "15000") ?? 15000
    let handshakeMs = UInt32(arg("--handshake-ms") ?? "12000") ?? 12000
    // FR-08：--reconnect 开启断线自动重连，窗口从检测到断开起算。
    let reconnectEnabled = CommandLine.arguments.contains("--reconnect")
    let reconnectWindowMs = Int(arg("--reconnect-window-ms") ?? "60000") ?? 60000
    let saveFrames = Int(arg("--save-frames") ?? "5") ?? 5
    let outdir = arg("--outdir") ?? ""
    let outPath = arg("--out")

    // M4.0：请求启用的特性。FR-11/Q-08：剪贴板默认开启，--no-clipboard 关闭；
    // cursor/audio 仍由 --features 显式声明。
    let knownFeatures: Set<String> = [M1FeatureCursor, M1FeatureAudio, M1FeatureClipboard]
    let featureArgs = (arg("--features") ?? "")
        .split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
    var requestedFeatures = featureArgs.filter { knownFeatures.contains($0) }
    let unknownFeatures = featureArgs.filter { !knownFeatures.contains($0) }
    if !unknownFeatures.isEmpty {
        print("⚠ 忽略未知特性：\(unknownFeatures.joined(separator: ", "))")
    }
    let clipboardDisabled = CommandLine.arguments.contains("--no-clipboard")
    requestedFeatures.removeAll { $0 == M1FeatureClipboard }
    if !clipboardDisabled {
        requestedFeatures.append(M1FeatureClipboard)
    }

    // 多屏：--spec 可重复（也接受逗号分隔），每块屏一个窗口。
    let specs: [(Int, Int)] = argValues("--spec")
        .flatMap { $0.split(separator: ",").map(String.init) }
        .compactMap { parseSize($0) }
    let windowSizes: [(Int, Int)] = argValues("--window")
        .flatMap { $0.split(separator: ",").map(String.init) }
        .compactMap { parseSize($0) }
    let displayCount = max(specs.count, 1)
    let defaultWindow = windowSizes.first ?? (1280, 720)
    // A-02 时钟+截屏测量用：把第 i 块屏的沉浸窗口放到「第 i + offset 块 NSScreen」，
    // 这样同机环回时客户端窗口可以避开被采集的那块屏（否则会出现镜中镜）。
    let immersiveScreenOffset = Int(arg("--immersive-screen") ?? "0") ?? 0
    func windowSize(_ index: Int) -> (Int, Int) {
        windowSizes.isEmpty ? defaultWindow : windowSizes[min(index, windowSizes.count - 1)]
    }

    // FR-07：会话中换屏。--update-at 毫秒（可重复/逗号分隔），--update-spec 为新的整套规格。
    let updateAtMs: [Int] = argValues("--update-at")
        .flatMap { $0.split(separator: ",").map(String.init) }
        .compactMap { Int($0) }
    let updateSpecs: [(Int, Int)] = argValues("--update-spec")
        .flatMap { $0.split(separator: ",").map(String.init) }
        .compactMap { parseSize($0) }
    // FR-06 诊断：--send-text 毫秒:文本（可重复），按 IME 提交后的同一事件上行。
    let sendTexts: [(Int, String)] = argValues("--send-text").compactMap { pair in
        guard let i = pair.firstIndex(of: ":"), let ms = Int(pair[..<i]) else { return nil }
        return (ms, String(pair[pair.index(after: i)...]))
    }

    M1FrameReceiver.prewarmDecoder()
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)

    var closedByUser = false
    var stopping = false
    func makeSlot(_ index: Int, _ size: (Int, Int)) -> DisplaySlot {
        let content = NSRect(x: 0, y: 0, width: size.0, height: size.1)
        let window = NSWindow(contentRect: content,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "VeilRD \(index + 1)/\(displayCount) \(size.0)×\(size.1)（Esc 退出）"
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        let view = M1FrameView(frame: content)
        window.contentView = view
        window.center()
        if index > 0 {
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x + CGFloat(index * 40),
                                          y: window.frame.origin.y - CGFloat(index * 40)))
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                               object: window, queue: .main) { _ in
            closedByUser = true
            stopping = true
            NSApp.stop(nil)
        }
        window.makeKeyAndOrderFront(nil)
        return DisplaySlot(window: window, view: view)
    }

    var slots: [DisplaySlot] = (0..<displayCount).map { makeSlot($0, windowSize($0)) }
    // A-02 测量：把本机参考钟画进第 1 块屏的窗口左下角（见 A02RefBarcodeView 注释）。
    if CommandLine.arguments.contains("--ref-barcode") {
        let ref = A02RefBarcodeView(frame: NSRect(x: 16, y: 16, width: 900, height: 110))
        ref.autoresizingMask = [.maxXMargin, .maxYMargin]
        slots.first?.window.contentView?.addSubview(ref)
        // 与视频帧同一事务更新（不是 Timer）：主线程积压时两者一起停住，
        // 双钟差始终等于该帧提交时的 capture→present 延迟。
        slots.first?.view.onPresentCommit = { [weak ref] in ref?.refresh() }
        print("A-02 参考条码已挂到窗口左下角（900×110，青色，随帧提交）")
    }
    let router = DisplayRouter()
    let client = M1StreamClientNode()

    // NFR-07：客户端用持久身份证书接入，主机才能按指纹钉死（--allow-fingerprint）。
    // 缺身份文件时不阻断（P0 联调兼容），但会失去配对认证这一层。
    let identityPath = arg("--identity") ?? ".state/rdp-identity.p12"
    // NFR-07 E2：口令优先取环境变量/钥匙串，不默认写在命令行里。
    var usedDevPass: ObjCBool = false
    let identityPass = M1ResolveIdentityPassphrase(arg("--pass"), &usedDevPass)
    if usedDevPass.boolValue {
        FileHandle.standardError.write(Data(("⚠ 身份口令使用开发默认值 rdpdev（NFR-07 E2）：生产部署请设置 "
            + "VEILRD_IDENTITY_PASS 或写入钥匙串 `veild-identity`\n").utf8))
    }
    if FileManager.default.fileExists(atPath: identityPath) {
        client.identityPath = identityPath
        client.identityPass = identityPass
        if let fp = M1QuicIdentityFingerprint(identityPath, client.identityPass, nil) {
            client.localFingerprint = fp
            print("客户端身份 \(identityPath) 指纹 \(fp)")
        } else {
            print("⚠ 客户端身份读取失败：\(identityPath)（主机无法钉死本端）")
        }
    } else {
        print("⚠ 无客户端身份 \(identityPath)：主机 --allow-fingerprint 将无法生效")
    }

    // FR-06 沉浸模式：窗口铺满各自屏幕、自动隐藏 Dock/菜单栏；Cmd+Opt+F 切换。
    var immersive = false
    func applyImmersive(_ on: Bool) {
        guard on != immersive else { return }
        immersive = on
        NSApp.presentationOptions = on ? [.autoHideDock, .autoHideMenuBar] : []
        let screens = NSScreen.screens
        for (i, slot) in slots.enumerated() {
            if on {
                slot.savedFrame = slot.window.frame
                slot.window.styleMask = [.borderless]
                if !screens.isEmpty {
                    let idx = min(i + immersiveScreenOffset, screens.count - 1)
                    slot.window.setFrame(screens[idx].frame, display: true)
                }
                slot.window.makeKeyAndOrderFront(nil)
                let f = slot.window.frame
                print("沉浸窗口 \(i + 1): \(Int(f.origin.x)),\(Int(f.origin.y)) \(Int(f.width))×\(Int(f.height))")
            } else {
                slot.window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                if let f = slot.savedFrame { slot.window.setFrame(f, display: true) }
            }
        }
        print("沉浸模式 \(on ? "开" : "关")（Cmd+Opt+F 切换）")
    }

    // 把窗口/路由/输入重绑到给定屏表；allowShrink 时关闭多出来的窗口（换屏缩屏用）。
    func bindSlots(_ displays: [[AnyHashable: Any]], allowShrink: Bool) {
        let n = displays.count
        while slots.count < n {
            slots.append(makeSlot(slots.count, windowSize(slots.count)))
        }
        for (i, display) in displays.enumerated() {
            guard i < slots.count, let id = display["displayID"] as? NSNumber else { continue }
            let displayID = id.uint32Value
            slots[i].displayID = displayID
            slots[i].view.displayID = displayID
            router.bind(slots[i].view, displayID: displayID)
            let w = (display["w"] as? NSNumber)?.intValue ?? Int(slots[i].window.frame.width)
            let h = (display["h"] as? NSNumber)?.intValue ?? Int(slots[i].window.frame.height)
            slots[i].window.title = "VeilRD \(i + 1)/\(n) \(w)×\(h)（Esc 退出）"
            print("窗口 \(i + 1) → displayID=\(displayID)（\(w)×\(h)）")
        }
        if allowShrink && slots.count > n {
            for slot in slots[n...] { slot.window.orderOut(nil) }
            slots.removeSubrange(n...)
        }
        for slot in slots { wireSlot(slot) }
    }

    client.expectedFingerprint = fingerprint
    client.outdir = outdir
    client.saveFrames = UInt(saveFrames)
    client.features = requestedFeatures
    if !specs.isEmpty {
        client.requestedSpecs = specs.map {
            ["w": $0.0, "h": $0.1, "hidpi": false, "refresh": 60] as [AnyHashable: Any]
        }
        print("请求 host 规格 \(specs.map { "\($0.0)x\($0.1)" }.joined(separator: ", "))（\(specs.count) 屏）")
    }
    // 解码回调在每屏的帧队列上；present 本身线程安全，这里只做 displayID → 视图查表。
    client.onPixelBuffer = { displayID, pb, _, capturedAtUs in
        router.view(for: displayID)?.present(pb, capturedAtUs: capturedAtUs)
    }
    // FR-10：主机光标位置包（传输收包线程）→ 主线程叠加层。
    client.onCursorEvent = { displayID, x, y, visible, buttonDown, _ in
        DispatchQueue.main.async {
            router.view(for: displayID)?.updateCursor(at: CGPoint(x: x, y: y),
                                                     visible: visible,
                                                     buttonDown: buttonDown)
        }
    }
    // M4.1b：形状走控制消息（控制交付队列），全局应用到所有窗口。
    client.onCursorShape = { shape in
        DispatchQueue.main.async { router.applyCursorShape(shape) }
    }
    func wireSlot(_ slot: DisplaySlot) {
        slot.view.onInputEvent = { event in
            do {
                try client.session?.sendInputEvent(event)
                slot.inputSent += 1
            } catch { slot.inputFailed += 1 }
        }
        slot.view.onCloseRequest = {
            closedByUser = true
            stopping = true
            NSApp.stop(nil)
        }
        slot.view.onToggleImmersive = { applyImmersive(!immersive) }
    }

    print("连接 \(connectHost):\(port)")
    do {
        try client.startAsClient(to: connectHost, port: port, timeout: handshakeMs)
    } catch {
        print("✗ 握手失败: \(error.localizedDescription)")
        return 3
    }
    print("握手完成 \(client.handshakeMs) ms")
    guard client.wait(forStreamingTimeoutMs: waitMs) else {
        print("✗ 未进入 STREAMING: \(client.error?.localizedDescription ?? "unknown")")
        return 4
    }
    print("已 STREAMING，接收 \(durationMs) ms")
    let enabledFeatures = client.session?.enabledFeatures ?? []
    print("特性：\(enabledFeatures.isEmpty ? "未启用" : enabledFeatures.joined(separator: ", "))")
    if let cliFp = cliFingerprint, pinStore.loadFingerprint() != cliFp {
        pinStore.saveFingerprint(cliFp)
        print("已保存主机指纹到钥匙串（下次可省略 --fingerprint）")
    }

    let remote = client.session?.remoteDisplays ?? []
    bindSlots(remote, allowShrink: false)
    if remote.count < slots.count {
        print("⚠ host 只提供 \(remote.count) 块屏，其余 \(slots.count - remote.count) 个窗口不接收画面")
    }

    // M4.2：音频下行。协商启用后拨 C1（rdp1-audio），收 'A' → 抖动缓冲 → AAC-ELD 解码 → 本机播放。
    // --audio-delay-ms 用于 A/V 校准（正数 = 音频更晚，范围 ±200ms）。
    let audioDelayMs = Double(arg("--audio-delay-ms") ?? "0") ?? 0
    var audioChannel: M1AudioClientChannel?
    func startAudioIfEnabled() {
        guard (client.session?.enabledFeatures ?? []).contains(M1FeatureAudio) else {
            print("音频：本会话未协商 audio，跳过")
            return
        }
        audioChannel?.stop()
        let ch = M1AudioClientChannel(node: client)
        ch.audioDelayMs = audioDelayMs
        ch.onStateChange = { state, detail in
            print("音频：\(state)\(detail.map { "（\($0)）" } ?? "")")
        }
        audioChannel = ch
        do {
            try ch.start()
        } catch {
            print("✗ 音频启动失败：\(error.localizedDescription)（视频继续）")
        }
    }
    startAudioIfEnabled()

    // M4.3：文本剪贴板（C2）。协商启用后拨 rdp1-clip，本地文本 ↔ 远端文本双向同步；
    // 200ms 轮询 + 最近 8 条哈希防环；敏感/文件类型不同步，只走 text/plain。
    var clipboardChannel: M1ClipboardClientChannel?
    var clipboardMonitor: M1ClipboardMonitor?
    func startClipboardIfEnabled() {
        guard (client.session?.enabledFeatures ?? []).contains(M1FeatureClipboard) else {
            print("剪贴板：本会话未协商 clipboard，跳过")
            return
        }
        clipboardMonitor?.stop()
        clipboardChannel?.stop()
        let ch = M1ClipboardClientChannel(node: client)
        ch.onStateChange = { state, detail in
            print("剪贴板：\(state)\(detail.map { "（\($0)）" } ?? "")")
        }
        let mon = M1ClipboardMonitor()
        mon.onLocalText = { [weak ch] text in ch?.sendLocalText(text) }
        mon.onSkipped = { reason in print("剪贴板：本地跳过（\(reason)）") }
        ch.onRemoteText = { [weak mon] text in _ = mon?.applyRemoteText(text) }
        do {
            try ch.start()
        } catch {
            print("✗ 剪贴板启动失败：\(error.localizedDescription)（视频继续）")
            return
        }
        clipboardChannel = ch
        clipboardMonitor = mon
        mon.start()
    }
    startClipboardIfEnabled()

    // FR-08：断线自动重连（--reconnect）。检测到会话结束后按 0.5→1→2→4→5s 退避
    // 重连，窗口内恢复就按新屏表重绑窗口继续收流；host 桌面状态保持不变。
    var reconnects = 0
    var reconnectPending = false
    func scheduleReconnect() {
        guard reconnectEnabled, !stopping, !reconnectPending else { return }
        reconnectPending = true
        let deadline = Date().addingTimeInterval(Double(reconnectWindowMs) / 1000.0)
        print("⚠ 会话断开，开始自动重连（窗口 \(reconnectWindowMs) ms）")
        var attempt = 0
        func retry() {
            guard !stopping else { reconnectPending = false; return }
            guard Date() < deadline else {
                print("✗ 重连窗口内未恢复（\(reconnectWindowMs) ms），放弃")
                reconnectPending = false
                return
            }
            attempt += 1
            let delay = min(5.0, 0.5 * pow(2.0, Double(attempt - 1)))
            print("重连第 \(attempt) 次（\(String(format: "%.1f", delay))s 后）")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !stopping else { reconnectPending = false; return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let started = Date()
                    do {
                        _ = try client.reconnect(to: connectHost, port: port,
                                                 timeout: handshakeMs)
                    } catch {
                        print("重连握手失败：\(error.localizedDescription)")
                        DispatchQueue.main.async { retry() }
                        return
                    }
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    print("重连握手完成 \(ms) ms，等 STREAMING")
                    guard client.wait(forStreamingTimeoutMs: 30000) else {
                        let why = client.error?.localizedDescription ?? "未进入 STREAMING"
                        print("重连未进入推流：\(why)")
                        DispatchQueue.main.async { retry() }
                        return
                    }
                    DispatchQueue.main.async {
                        reconnectPending = false
                        reconnects += 1
                        router.reset()
                        bindSlots(client.session?.remoteDisplays ?? [], allowShrink: true)
                        startAudioIfEnabled()
                        startClipboardIfEnabled()
                        print("✓ 重连成功（第 \(reconnects) 次），恢复推流")
                    }
                }
            }
        }
        retry()
    }
    client.onSessionClosed = {
        DispatchQueue.main.async {
            audioChannel?.stop()
            audioChannel = nil
            clipboardChannel?.stop()
            clipboardChannel = nil
            clipboardMonitor?.stop()
            clipboardMonitor = nil
            scheduleReconnect()
        }
    }

    // FR-07：换屏结果回到主线程重绑窗口；失败保持原窗口（Host 会保持旧屏）。
    var updateResults: [[String: Any]] = []
    client.onSessionUpdateResult = { updateID, ok, displays, detail in
        DispatchQueue.main.async {
            if ok {
                router.reset()
                bindSlots(displays, allowShrink: true)
                print("换屏 #\(updateID) 成功：\(displays.count) 屏")
            } else {
                print("⚠ 换屏 #\(updateID) 被拒：\(detail ?? "unknown")（保持原屏）")
            }
            updateResults.append(["updateID": updateID, "ok": ok,
                                  "displays": displays.count, "detail": detail ?? ""])
        }
    }
    for at in updateAtMs {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(at)) {
            guard !updateSpecs.isEmpty else {
                print("⚠ --update-at 未给 --update-spec，跳过")
                return
            }
            let dicts = updateSpecs.map {
                ["w": $0.0, "h": $0.1, "hidpi": false, "refresh": 60] as [AnyHashable: Any]
            }
            var updateErr: NSError?
            let updateID = client.requestSessionUpdate(withSpecs: dicts, error: &updateErr)
            if updateID > 0 {
                print("换屏请求 #\(updateID) → "
                      + updateSpecs.map { "\($0.0)x\($0.1)" }.joined(separator: ", "))
            } else {
                print("✗ 换屏请求失败: \(updateErr?.localizedDescription ?? "unknown")")
            }
        }
    }

    for (at, text) in sendTexts {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(at)) {
            let displayID = slots.first?.displayID ?? 0
            let event: [AnyHashable: Any] = [
                "kind": "text",
                "displayID": displayID,
                "flags": ["cmd": false, "shift": false, "opt": false,
                          "ctrl": false, "caps": false],
                "text": text,
            ]
            do {
                try client.session?.sendInputEvent(event)
                print("文本上行 \(text.count) 字 → displayID=\(displayID)")
            } catch {
                print("✗ 文本上行失败: \(error.localizedDescription)")
            }
        }
    }

    let stopItem = DispatchWorkItem {
        stopping = true
        if !closedByUser { NSApp.stop(nil) }
        if let wake = NSEvent.otherEvent(with: .applicationDefined,
                                         location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil,
                                         subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(wake, atStart: false)
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(durationMs), execute: stopItem)
    // A-02 测量：把标题栏之外的内容矩形（CG 全局坐标，左上原点）报给驱动脚本，
    // 截屏只在这个矩形里判读条码，避免把「屏幕上那份直出条码」当成「流里那份」。
    if CommandLine.arguments.contains("--ref-barcode") {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let win = slots.first?.window, let cv = win.contentView else { return }
            let r = win.convertToScreen(cv.bounds)
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            print("A02_WINDOW_RECT \(Int(r.origin.x)),\(Int(mainH - r.maxY)),"
                  + "\(Int(r.width)),\(Int(r.height))")
            fflush(stdout)
        }
    }
    DispatchQueue.main.async {
        NSApp.activate(ignoringOtherApps: true)
        slots.first?.window.makeKeyAndOrderFront(nil)
        if CommandLine.arguments.contains("--immersive") { applyImmersive(true) }
    }
    app.run()

    stopping = true
    for slot in slots { slot.view.resetCursorOverlay() }
    client.flushFrames()
    client.flushSaves()

    var totalCompleted: UInt64 = 0, totalDecoded: UInt64 = 0, totalDropped: UInt64 = 0
    var totalRendered: UInt = 0, totalRenderDropped: UInt = 0, totalOccluded: UInt = 0
    var maxP50 = 0.0, maxP95 = 0.0
    var perDisplay: [[String: Any]] = []
    for idNum in client.receiverDisplayIDs {
        let displayID = idNum.uint32Value
        guard let rx = client.receiver(forDisplayID: displayID) else { continue }
        let st = rx.stats
        // 窗口绑定的是 host 协商屏表里的 displayID，接收器键的却是实际采集屏 displayID；
        // mirror 场景两者不同（窗口 1000 / 采集 1535231424），按 id 精确查会落空，
        // 使 framesRendered/present 恒为 0（画面其实已上屏，见 RESULTS-BY-OS §5.47）。
        // 与 DisplayRouter.view(for:) 保持同一兜底口径：单屏时按唯一 slot 统计。
        let slot = slots.first { $0.displayID == displayID }
            ?? (slots.count == 1 ? slots.first : nil)
        totalCompleted += st.framesCompleted
        totalDecoded += st.framesDecoded
        totalDropped += st.framesDropped
        let rendered = slot?.view.framesRendered ?? 0
        let renderDropped = slot?.view.framesDropped ?? 0
        let occluded = slot?.view.framesSkippedOccluded ?? 0
        totalRendered += rendered
        totalRenderDropped += renderDropped
        totalOccluded += occluded
        let p50 = slot?.view.presentLatencyP50Ms ?? 0
        let p95 = slot?.view.presentLatencyP95Ms ?? 0
        maxP50 = max(maxP50, p50)
        maxP95 = max(maxP95, p95)
        perDisplay.append([
            "displayID": displayID,
            "windowDisplayID": slot?.displayID ?? 0,
            "width": rx.videoWidth, "height": rx.videoHeight,
            "framesCompleted": st.framesCompleted,
            "framesDecoded": st.framesDecoded,
            "framesDropped": st.framesDropped,
            "framesRendered": rendered,
            "presentP50Ms": p50, "presentP95Ms": p95,
        ])
        print("client[\(displayID)]: 收齐=\(st.framesCompleted) 解码=\(st.framesDecoded) "
              + "丢帧=\(st.framesDropped) 尺寸=\(rx.videoWidth)x\(rx.videoHeight) "
              + "上屏=\(rendered) p95=\(String(format: "%.1f", p95))ms")
    }
    let inputSent = slots.reduce(0) { $0 + $1.inputSent }
    let inputFailed = slots.reduce(0) { $0 + $1.inputFailed }
    let cursorApplied = slots.reduce(0) { $0 + $1.view.cursorEventsApplied }
    let cursorTimeouts = slots.reduce(0) { $0 + $1.view.cursorOverlayTimeouts }
    let cursorShapeApplied = slots.reduce(0) { $0 + $1.view.cursorShapeApps }
    print("client: 光标包=\(client.cursorDatagrams) 应用=\(cursorApplied) "
          + "超时收起=\(cursorTimeouts) 拒绝=\(client.cursorRejected) 乱序丢=\(client.cursorStale) "
          + "形状应用=\(cursorShapeApplied)")
    print("client: 重组完成=\(totalCompleted) 解码=\(totalDecoded) 丢帧=\(totalDropped) "
          + "渲染=\(totalRendered) 渲染丢帧=\(totalRenderDropped)")
    print("client: 上屏 p50=\(maxP50) ms p95=\(maxP95) ms "
          + "时钟 offset=\(client.session?.clockOffsetUs ?? 0) us（样本 \(client.session?.timeSyncSamples ?? 0)）")
    print("client: 输入上行 \(inputSent)/失败 \(inputFailed) | 控制最大间隔=\(client.maxControlGapMs) ms "
          + "PNG=\(client.savedFrames) | 断线重连 \(reconnects) 次")
    let ctl = client.controlDiagnostics()
    let ctlStr = ctl.keys.sorted().map { "\($0)=\(ctl[$0]!)" }.joined(separator: " ")
    print("client: 控制面 \(ctlStr)")
    var audioSummary: [String: Any] = [:]
    if let audio = audioChannel {
        audioSummary = [
            "audioDatagrams": audio.datagramsReceived,
            "audioDecoded": audio.packetsDecoded,
            "audioLost": audio.packetsLost,
            "audioLateDrops": audio.lateDrops,
            "audioUnderruns": audio.underruns,
            "audioPlayoutFrames": audio.playoutFrames,
            "audioTargetMs": audio.targetBufferMs,
            "audioRetries": audio.retryAttempts,
            "audioDelayMs": audio.audioDelayMs,
        ]
        print("client: 音频 收包=\(audio.datagramsReceived) 解码=\(audio.packetsDecoded) "
              + "丢=\(audio.packetsLost) 迟到丢=\(audio.lateDrops) 欠载=\(audio.underruns) "
              + "播放帧=\(audio.playoutFrames) 缓冲=\(String(format: "%.1f", audio.targetBufferMs))ms "
              + "重拨=\(audio.retryAttempts)")
        audio.stop()
        audioChannel = nil
    }
    var clipboardSummary: [String: Any] = [:]
    if let clip = clipboardChannel {
        clipboardSummary = [
            "textsSent": clip.textsSent, "textsReceived": clip.textsReceived,
            "messagesDelivered": clip.messagesDelivered,
            "messagesReceived": clip.messagesReceived,
            "sendFailures": clip.sendFailures, "retries": clip.retryAttempts,
        ]
        print("client: 剪贴板 文本上行=\(clip.textsSent) 下行=\(clip.textsReceived) "
              + "已送达=\(clip.messagesDelivered) 发送失败=\(clip.sendFailures) 重拨=\(clip.retryAttempts)")
        clip.stop()
        clipboardChannel = nil
    }
    if let mon = clipboardMonitor {
        clipboardSummary["textsDetected"] = mon.textsDetected
        clipboardSummary["skippedSensitive"] = mon.textsSkippedSensitive
        clipboardSummary["skippedOversize"] = mon.textsSkippedOversize
        clipboardSummary["skippedLoop"] = mon.textsSkippedLoop
        clipboardSummary["remoteApplies"] = mon.remoteApplies
        print("client: 剪贴板监视 检出=\(mon.textsDetected) 跳敏感=\(mon.textsSkippedSensitive) "
              + "跳超限=\(mon.textsSkippedOversize) 防环跳过=\(mon.textsSkippedLoop) 写入=\(mon.remoteApplies)")
        mon.stop()
        clipboardMonitor = nil
    }
    if !updateResults.isEmpty {
        let okCount = updateResults.filter { ($0["ok"] as? Bool) == true }.count
        print("client: 换屏请求 \(updateResults.count) 次，成功 \(okCount) 次")
    }
    if let outPath = outPath, let data = try? JSONSerialization.data(withJSONObject: [
        "framesCompleted": totalCompleted,
        "framesDecoded": totalDecoded,
        "framesDropped": totalDropped,
        "framesRendered": totalRendered,
        "framesRenderDropped": totalRenderDropped,
        "framesSkippedOccluded": totalOccluded,
        "presentP50Ms": maxP50,
        "presentP95Ms": maxP95,
        "decodedWidth": client.decodedWidth,
        "decodedHeight": client.decodedHeight,
        "clockOffsetUs": client.session?.clockOffsetUs ?? 0,
        "timeSyncSamples": client.session?.timeSyncSamples ?? 0,
        "inputSent": inputSent, "inputFailed": inputFailed,
        "cursorDatagrams": client.cursorDatagrams,
        "cursorApplied": cursorApplied,
        "cursorTimeouts": cursorTimeouts,
        "cursorRejected": client.cursorRejected,
        "cursorStale": client.cursorStale,
        "cursorShapesApplied": cursorShapeApplied,
        "reconnects": reconnects,
        "maxControlGapMs": client.maxControlGapMs,
        "savedPNG": client.savedFrames,
        "sessionUpdates": updateResults,
        "displays": perDisplay,
        "control": client.controlDiagnostics(),
        "audio": audioSummary,
        "clipboard": clipboardSummary,
    ], options: .prettyPrinted) {
        try? data.write(to: URL(fileURLWithPath: outPath))
    }
    client.shutdown()
    return 0
}

if CommandLine.arguments.contains("--forget-pairing") {
    let store = M1KeychainPairingStore(service: M1PairingKeychainService,
                                       account: M1PairingAccountClientPinsHost)
    let had = store.loadFingerprint() != nil
    store.clearFingerprint()
    print(had ? "已清除本机保存的主机指纹" : "本机没有保存的主机指纹")
    exit(0)
}
if CommandLine.arguments.contains("--selftest") {
    exit(runSelftest() ? 0 : 1)
}
if CommandLine.arguments.contains("--connect") {
    exit(runConnect())
}

banner("VeilRD client — Swift 主 + ObjC 桥（D-02）")
demoPairing()
demoTakeover()
demoSession()
demoInputAndIsolation()
demoRenderPipeline()
banner("桥接验证完成：Swift ↔ ObjC 双向可用")
