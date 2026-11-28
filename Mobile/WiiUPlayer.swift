import AVFoundation
import Darwin
import GameController
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import QuartzCore

final class NativeMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var resized: (() -> Void)?
    private var lastSize: CGSize = .zero
    private var lastScale: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        isMultipleTouchEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.isOpaque = true
            metalLayer.presentsWithTransaction = false
            metalLayer.backgroundColor = UIColor.black.cgColor
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil else { return }
        let scale = window?.screen.nativeScale ?? traitCollection.displayScale
        if contentScaleFactor != scale {
            contentScaleFactor = scale
        }
        if bounds.width > 1 && bounds.height > 1 && (bounds.size != lastSize || scale != lastScale) {
            lastSize = bounds.size
            lastScale = scale
            resized?()
        }
    }
}

/// Cemu's device framework exports a C ABI independently of the desktop app.
/// Pure thread-safe C-ABI loader (never constructs UIKit views off the main thread).
private final class WiiUCore: @unchecked Sendable {
    typealias Initialize = @convention(c) (UnsafePointer<CChar>) -> Void
    typealias Boot = @convention(c) (UnsafePointer<CChar>) -> Int32
    typealias Surface = @convention(c) (UnsafeMutableRawPointer, Int32, Int32, Double) -> Void
    typealias Resize = @convention(c) (Int32, Int32, Double, Bool) -> Void
    typealias Action = @convention(c) () -> Void
    typealias Button = @convention(c) (Int32, Bool) -> Void
    typealias Stick = @convention(c) (Int32, Float, Float) -> Void
    typealias Touch = @convention(c) (Double, Double, Bool) -> Void
    typealias Route = @convention(c) (Bool, Bool) -> Void
    typealias Available = @convention(c) () -> Bool
    typealias SetInt = @convention(c) (Int32) -> Void
    typealias SetFloat = @convention(c) (Float) -> Void
    typealias SetBool = @convention(c) (Bool) -> Void
    typealias SetBoolInt = @convention(c) (Bool, Int32) -> Void
    typealias SetBoolBool = @convention(c) (Bool, Bool) -> Void
    typealias CountKeys = @convention(c) () -> Int32
    typealias GetInt = @convention(c) () -> Int32
    typealias GetDouble = @convention(c) () -> Double
    typealias StatusText = @convention(c) () -> UnsafePointer<CChar>?

    private static var instance: WiiUCore?
    let initialize: Initialize
    let boot: Boot
    let surface: Surface
    let registerPadSurface: Surface?
    let releasePadSurface: Action?
    let hasPadSurface: Available?
    let ensurePadLayer: Action?
    let resize: Resize
    let stop: Action
    let pause: Action
    let resume: Action
    let releaseButtons: Action
    let button: Button
    let stick: Stick
    let touch: Touch
    let route: Route
    let prepareKeys: Initialize?
    let reloadKeys: CountKeys?
    let setGraphicsAPI: SetInt?
    let setRecompiler: SetBool?
    let setFavourPerformance: SetBool?
    let setFavourAccuracy: SetBool?
    let setFullSpeedRenders: SetBoolInt?
    let setAsyncShaderCompile: SetBool?
    let setFramebufferFetch: SetBool?
    let setCpuCoreMode: SetInt?
    let setUpscaleFilter: SetInt?
    let setDownscaleFilter: SetInt?
    let setStretchToFill: SetBool?
    let setDisplayGamma: SetFloat?
    let setSkipHiddenScreen: SetBoolBool?
    let setVisibleOutputs: SetBoolBool?
    let setTimebaseAutoEnabled: SetBool?
    let setVSyncEnabled: SetBool?
    let setLowPowerMode: SetBool?
    let cpuMode: GetInt?
    let getFPS: GetDouble?
    let refreshInputDevices: Action?
    let statusText: StatusText?
    let queue = DispatchQueue(label: "GameCenter.WiiU", qos: .userInitiated)
    private var root: URL?

    static func shared() throws -> WiiUCore {
        if let instance { return instance }
        let loaded = try WiiUCore()
        instance = loaded
        return loaded
    }

    private init() throws {
        // Preload MoltenVK if bundled so Vulkan fallback works cleanly alongside native Metal.
        let mvkPath = Bundle.main.bundleURL.appendingPathComponent("Frameworks/MoltenVK.framework/MoltenVK").path
        if FileManager.default.fileExists(atPath: mvkPath) {
            setenv("MUFFIN_MOLTENVK_PATH", mvkPath, 0)
        }
        let path = Bundle.main.bundleURL.appendingPathComponent("Frameworks/Cemu.framework/Cemu").path
        guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let reason = dlerror().map { String(cString: $0) } ?? ""
            throw Failure("无法加载 Wii U 引擎，请重新生成并安装包含 Cemu 核心的 iOS 应用。" + (reason.isEmpty ? "" : "\n" + reason))
        }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else { throw Failure("Wii U 核心接口不完整：" + name) }
            return unsafeBitCast(address, to: type)
        }
        func optionalSymbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let address = dlsym(library, name) else { return nil }
            return unsafeBitCast(address, to: type)
        }
        do {
            let available = try symbol("cemu_bridge_core_available", as: Available.self)
            guard available() else { throw Failure("Wii U 核心未包含模拟器运行代码。") }
            initialize = try symbol("cemu_bridge_initialize", as: Initialize.self)
            boot = try symbol("cemu_bridge_boot_title", as: Boot.self)
            surface = try symbol("cemu_bridge_register_render_surface", as: Surface.self)
            registerPadSurface = optionalSymbol("cemu_bridge_register_pad_render_surface", as: Surface.self)
            releasePadSurface = optionalSymbol("cemu_bridge_release_pad_render_surface", as: Action.self)
            hasPadSurface = optionalSymbol("cemu_bridge_has_pad_render_surface", as: Available.self)
            ensurePadLayer = optionalSymbol("cemu_bridge_ensure_pad_layer", as: Action.self)
            resize = try symbol("cemu_bridge_resize_render_surface", as: Resize.self)
            stop = try symbol("cemu_bridge_shutdown_title", as: Action.self)
            pause = try symbol("cemu_bridge_pause", as: Action.self)
            resume = try symbol("cemu_bridge_resume", as: Action.self)
            releaseButtons = try symbol("cemu_bridge_release_all_buttons", as: Action.self)
            button = try symbol("cemu_bridge_set_button_state", as: Button.self)
            stick = try symbol("cemu_bridge_set_stick_axis", as: Stick.self)
            route = try symbol("cemu_bridge_set_output_sources", as: Route.self)
            touch = try symbol("cemu_bridge_set_pad_touch", as: Touch.self)
            prepareKeys = optionalSymbol("cemu_bridge_prepare_keys_before_init", as: Initialize.self)
            reloadKeys = optionalSymbol("cemu_bridge_reload_and_count_keys", as: CountKeys.self)
            setGraphicsAPI = optionalSymbol("cemu_bridge_set_graphics_api", as: SetInt.self)
            setRecompiler = optionalSymbol("cemu_bridge_set_recompiler_enabled", as: SetBool.self)
            setFavourPerformance = optionalSymbol("cemu_bridge_set_favour_performance", as: SetBool.self)
            setFavourAccuracy = optionalSymbol("cemu_bridge_set_favour_accuracy", as: SetBool.self)
            setFullSpeedRenders = optionalSymbol("cemu_bridge_set_full_speed_renders", as: SetBoolInt.self)
            setAsyncShaderCompile = optionalSymbol("cemu_bridge_set_async_shader_compile", as: SetBool.self)
            setFramebufferFetch = optionalSymbol("cemu_bridge_set_framebuffer_fetch", as: SetBool.self)
            setCpuCoreMode = optionalSymbol("cemu_bridge_set_cpu_core_mode", as: SetInt.self)
            setUpscaleFilter = optionalSymbol("cemu_bridge_set_upscale_filter", as: SetInt.self)
            setDownscaleFilter = optionalSymbol("cemu_bridge_set_downscale_filter", as: SetInt.self)
            setStretchToFill = optionalSymbol("cemu_bridge_set_stretch_to_fill", as: SetBool.self)
            setDisplayGamma = optionalSymbol("cemu_bridge_set_display_gamma", as: SetFloat.self)
            setSkipHiddenScreen = optionalSymbol("cemu_bridge_set_skip_hidden_screen", as: SetBoolBool.self)
            setVisibleOutputs = optionalSymbol("cemu_bridge_set_visible_outputs", as: SetBoolBool.self)
            setTimebaseAutoEnabled = optionalSymbol("cemu_bridge_set_timebase_auto_enabled", as: SetBool.self)
            setVSyncEnabled = optionalSymbol("cemu_bridge_set_vsync_enabled", as: SetBool.self)
            setLowPowerMode = optionalSymbol("cemu_bridge_set_low_power_mode", as: SetBool.self)
            cpuMode = optionalSymbol("cemu_bridge_cpu_mode", as: GetInt.self)
            getFPS = optionalSymbol("cemu_bridge_get_fps", as: GetDouble.self)
            refreshInputDevices = optionalSymbol("cemu_bridge_refresh_input_devices", as: Action.self)
            statusText = optionalSymbol("cemu_bridge_status_text", as: StatusText.self)
        } catch {
            dlclose(library)
            throw error
        }
    }

    func prepare(root: URL) throws {
        if let current = self.root {
            if current.standardizedFileURL != root.standardizedFileURL {
                throw Failure("Wii U 核心已使用另一个存档目录，请退出并重新打开 Game Center。")
            }
            return
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.root = root
        root.path.withCString { cPath in
            prepareKeys?(cPath)
            initialize(cPath)
        }
        _ = reloadKeys?()
    }

    @MainActor
    func registerSurface(_ view: NativeMetalView, width: Int32, height: Int32, scale: Double) {
        // Deliberately passRetained (matching MuffinEMU GameManager.registerRenderSurface):
        // MetalLayerHandle holds a bare CA::MetalLayer* that must outlive title teardown.
        let pointer = Unmanaged.passRetained(view).toOpaque()
        surface(pointer, width, height, scale)
    }

    @MainActor
    func registerPad(_ view: NativeMetalView, width: Int32, height: Int32, scale: Double) {
        let pointer = Unmanaged.passRetained(view).toOpaque()
        registerPadSurface?(pointer, width, height, scale)
    }

    func latestStatus() -> String? {
        guard let raw = statusText?() else { return nil }
        let text = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

private final class WiiUDisplayLinkProxy: NSObject {
    weak var target: WiiUSession?
    init(target: WiiUSession) { self.target = target }
    @objc func tick() {
        MainActor.assumeIsolated {
            target?.pollGamepad()
        }
    }
}

@MainActor
private final class WiiUSession: NSObject, ObservableObject {
    @Published var error: String?
    @Published var starting = true
    @Published var stopping = false
    /// 0 = TV 主屏, 1 = GamePad 副屏, 2 = 双屏同显 (TV + GamePad)
    @Published var screenMode = 0
    @Published var jitActive = gc_ios_jit_available()
    @Published var currentFPS = 0
    @Published fileprivate var core: WiiUCore?
    // Always created on @MainActor, fresh per title launch (matching MuffinEMU DisplayRouter).
    let tvView = NativeMetalView()
    let padView = NativeMetalView()
    private var padSurfaceRegistered = false
    private var closing = false
    private var launched = false
    private var bootSucceeded = false
    private var displayLink: CADisplayLink?
    private var fpsTimer: Timer?
    private var connectObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?
    private var touchButtonsMask: UInt32 = 0
    private var touchSticks: [(Float, Float)] = [(0, 0), (0, 0)]
    private var lastSentButtonsMask: UInt32 = 0
    private var lastSentSticks: [(Float, Float)] = [(0, 0), (0, 0)]

    var gamePad: Bool { screenMode == 1 }

    func setTouchButton(_ id: Int32, pressed: Bool) {
        guard id >= 1 && id <= 31 else { return }
        let bit: UInt32 = 1 << UInt32(id)
        if pressed { touchButtonsMask |= bit } else { touchButtonsMask &= ~bit }
        pollGamepad()
    }

    func setTouchStick(_ index: Int, x: Float, y: Float) {
        guard index == 0 || index == 1 else { return }
        touchSticks[index] = (x, y)
        pollGamepad()
    }

    private func startGamepadPolling() {
        guard connectObserver == nil else { return }
        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        connectObserver = NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.core?.refreshInputDevices?()
                self?.updateGamepadDisplayLink()
            }
        }
        disconnectObserver = NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.core?.refreshInputDevices?()
                self?.updateGamepadDisplayLink()
            }
        }
        updateGamepadDisplayLink()
    }

    private func updateGamepadDisplayLink() {
        let hasController = !GCController.controllers().isEmpty
        if hasController && !closing && bootSucceeded {
            if displayLink == nil {
                let proxy = WiiUDisplayLinkProxy(target: self)
                let link = CADisplayLink(target: proxy, selector: #selector(WiiUDisplayLinkProxy.tick))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    private func stopGamepadPolling() {
        displayLink?.invalidate()
        displayLink = nil
        GCController.stopWirelessControllerDiscovery()
        if let connectObserver { NotificationCenter.default.removeObserver(connectObserver); self.connectObserver = nil }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver); self.disconnectObserver = nil }
        touchButtonsMask = 0
        touchSticks = [(0, 0), (0, 0)]
        lastSentButtonsMask = 0
        lastSentSticks = [(0, 0), (0, 0)]
    }

    func pollGamepad() {
        guard let core, bootSucceeded, !closing else { return }
        var buttons = touchButtonsMask
        var leftStick = touchSticks[0]
        var rightStick = touchSticks[1]

        if let pad = (GCController.current ?? GCController.controllers().first)?.extendedGamepad {
            // Nintendo layout: East(B) -> A(1), South(A) -> B(2), North(Y) -> X(3), West(X) -> Y(4)
            if pad.buttonB.isPressed { buttons |= (1 << 1) }
            if pad.buttonA.isPressed { buttons |= (1 << 2) }
            if pad.buttonY.isPressed { buttons |= (1 << 3) }
            if pad.buttonX.isPressed { buttons |= (1 << 4) }
            if pad.leftShoulder.isPressed { buttons |= (1 << 5) }
            if pad.rightShoulder.isPressed { buttons |= (1 << 6) }
            if pad.leftTrigger.value > 0.25 { buttons |= (1 << 7) }
            if pad.rightTrigger.value > 0.25 { buttons |= (1 << 8) }
            if pad.buttonMenu.isPressed { buttons |= (1 << 9) }
            if pad.buttonOptions?.isPressed == true { buttons |= (1 << 10) }
            if pad.dpad.up.isPressed { buttons |= (1 << 11) }
            if pad.dpad.down.isPressed { buttons |= (1 << 12) }
            if pad.dpad.left.isPressed { buttons |= (1 << 13) }
            if pad.dpad.right.isPressed { buttons |= (1 << 14) }
            if pad.leftThumbstickButton?.isPressed == true { buttons |= (1 << 15) }
            if pad.rightThumbstickButton?.isPressed == true { buttons |= (1 << 16) }

            let lx = pad.leftThumbstick.xAxis.value
            let ly = pad.leftThumbstick.yAxis.value
            if abs(lx) > 0.05 || abs(ly) > 0.05 { leftStick = (lx, ly) }
            let rx = pad.rightThumbstick.xAxis.value
            let ry = pad.rightThumbstick.yAxis.value
            if abs(rx) > 0.05 || abs(ry) > 0.05 { rightStick = (rx, ry) }
        } else if let micro = (GCController.current ?? GCController.controllers().first)?.microGamepad {
            if micro.buttonX.isPressed { buttons |= (1 << 1) }
            if micro.buttonA.isPressed { buttons |= (1 << 2) }
            if micro.buttonMenu.isPressed { buttons |= (1 << 9) }
            if micro.dpad.up.isPressed { buttons |= (1 << 11) }
            if micro.dpad.down.isPressed { buttons |= (1 << 12) }
            if micro.dpad.left.isPressed { buttons |= (1 << 13) }
            if micro.dpad.right.isPressed { buttons |= (1 << 14) }
        }

        let changed = buttons ^ lastSentButtonsMask
        if changed != 0 {
            var remaining = changed
            while remaining != 0 {
                let bitIndex = remaining.trailingZeroBitCount
                remaining &= remaining - 1
                core.button(Int32(bitIndex), (buttons & (1 << UInt32(bitIndex))) != 0)
            }
            lastSentButtonsMask = buttons
        }

        if leftStick != lastSentSticks[0] {
            core.stick(0, leftStick.0, leftStick.1)
            lastSentSticks[0] = leftStick
        }
        if rightStick != lastSentSticks[1] {
            core.stick(1, rightStick.0, rightStick.1)
            lastSentSticks[1] = rightStick
        }
    }

    nonisolated private static func applyPerformanceTuning(
        core: WiiUCore,
        performanceMode: Int,
        graphicsAPI: Int,
        screenMode: Int,
        padSurfaceActive: Bool
    ) {
        // Match MuffinEMU defaults: recompiler ON (bridge auto-falls back to interpreter without JIT),
        // Auto CPU core mode (never forces 3 threads on 2-P-core iPhones), Metal default backend.
        core.setGraphicsAPI?(Int32(graphicsAPI))
        core.setRecompiler?(true)
        core.setCpuCoreMode?(0) // Auto
        core.setFramebufferFetch?(true)
        core.setLowPowerMode?(false)
        core.setDisplayGamma?(0.0) // sRGB
        core.setStretchToFill?(false)
        core.setVSyncEnabled?(true)
        // Never skip hidden screen outputs: GamePad-primary games (e.g. Tipping Stars / Splatoon)
        // and TV/GamePad toggles need both scanbuffers rendered cleanly.
        core.setSkipHiddenScreen?(false, false)
        // Bit 0 (tv) controls the main tvView surface; MUST remain true!
        // outputSources bit 0 switches whether tvView displays TV (false) or GamePad (true).
        core.route(screenMode == 1, false)
        core.setVisibleOutputs?(true, padSurfaceActive)

        switch performanceMode {
        case 0: // 极致流畅 (MuffinEMU smooth preset)
            core.setFavourAccuracy?(false)
            core.setFavourPerformance?(true)
            core.setAsyncShaderCompile?(true)
            core.setFullSpeedRenders?(true, 1) // skip shader-compile hitches
            core.setUpscaleFilter?(0)
            core.setDownscaleFilter?(0)
            core.setTimebaseAutoEnabled?(true)
        case 1: // 均衡
            core.setFavourAccuracy?(false)
            core.setFavourPerformance?(true)
            core.setAsyncShaderCompile?(true)
            core.setFullSpeedRenders?(true, 0)
            core.setUpscaleFilter?(0)
            core.setDownscaleFilter?(0)
            core.setTimebaseAutoEnabled?(true)
        default: // 2: 高画质
            core.setFavourPerformance?(false)
            core.setFavourAccuracy?(true)
            core.setAsyncShaderCompile?(false)
            core.setFullSpeedRenders?(false, 0)
            core.setUpscaleFilter?(1)
            core.setDownscaleFilter?(0)
            core.setTimebaseAutoEnabled?(false)
        }
    }

    func updatePerformanceTuning(performanceMode: Int, graphicsAPI: Int) {
        guard let core, !closing else { return }
        let mode = screenMode
        let padActive = padSurfaceRegistered
        core.queue.async {
            Self.applyPerformanceTuning(
                core: core,
                performanceMode: performanceMode,
                graphicsAPI: graphicsAPI,
                screenMode: mode,
                padSurfaceActive: padActive
            )
        }
    }

    func start(rom: PhoneLibrary.ROM, library: PhoneLibrary, performanceMode: Int, graphicsAPI: Int, initialScreenMode: Int) {
        guard !launched, !closing else { return }
        error = nil
        starting = true
        screenMode = initialScreenMode
        jitActive = gc_ios_jit_available()
        // Release S2Arm's unused 60+ GiB constructor VA window before Cemu's MMU
        // reserves 4 GiB via vm_allocate (otherwise Cemu MMU.cpp exits immediately).
        if gc_s2arm_release_va_window() != 0 {
            self.error = "当前进程已运行过 Switch 游戏并占用虚拟地址空间，请彻底关闭并重新打开 Game Center 后再启动 Wii U 游戏。"
            starting = false
            return
        }
        let existingCore = self.core
        Task { [weak self] in
            do {
                let setup: (WiiUCore, URL, String) = try await Task.detached(priority: .userInitiated) {
                    let core = try existingCore ?? WiiUCore.shared()
                    library.seedSystemFiles(for: rom.platform)
                    let root = library.root.appendingPathComponent("save/wiiu/mlc", isDirectory: true)
                    let biosCandidates = [
                        library.bios.appendingPathComponent("\(rom.platform.folder)/keys.txt"),
                        library.bios.appendingPathComponent("WiiU/keys.txt")
                    ]
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    if let bios = biosCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                        let data = try Data(contentsOf: bios)
                        try data.write(to: root.appendingPathComponent("keys.txt"), options: .atomic)
                        let keysDir = library.documents.appendingPathComponent("keys", isDirectory: true)
                        try FileManager.default.createDirectory(at: keysDir, withIntermediateDirectories: true)
                        try data.write(to: keysDir.appendingPathComponent("keys.txt"), options: .atomic)
                    }
                    let bootPath = Self.resolveBootPath(for: rom.url)
                    return (core, root, bootPath)
                }.value

                guard let self, !self.closing else { return }
                let (core, root, bootPath) = setup
                self.core = core
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)

                let tvSurface = self.tvView
                let padSurface = self.padView

                padSurface.resized = { [weak self] in
                    guard let self, !self.closing, let core = self.core else { return }
                    guard self.screenMode == 2, padSurface.window != nil else { return }
                    let scale = max(1.0, Double(padSurface.contentScaleFactor))
                    let w = Int32(max(1, padSurface.bounds.width))
                    let h = Int32(max(1, padSurface.bounds.height))
                    guard w > 1, h > 1 else { return }
                    if self.padSurfaceRegistered {
                        core.resize(w, h, scale, false)
                    } else if self.launched {
                        self.registerPadSurfaceIfNeeded()
                    }
                }

                let handleSurfaceLayout: () -> Void = { [weak self] in
                    guard let self, !self.closing else { return }
                    guard tvSurface.window != nil else { return }
                    let scale = max(1.0, Double(tvSurface.contentScaleFactor))
                    let width = Int32(max(1, tvSurface.bounds.width))
                    let height = Int32(max(1, tvSurface.bounds.height))
                    guard width > 1, height > 1 else { return }

                    if self.launched {
                        core.resize(width, height, scale, true)
                        return
                    }
                    self.launched = true
                    core.registerSurface(tvSurface, width: width, height: height, scale: scale)
                    if self.screenMode == 2 {
                        self.registerPadSurfaceIfNeeded()
                    }
                    let mode = self.screenMode
                    let padActive = self.padSurfaceRegistered
                    core.queue.async { [weak self] in
                        var failure: String?
                        var detectedJIT = gc_ios_jit_available()
                        do {
                            try core.prepare(root: root)
                            Self.applyPerformanceTuning(
                                core: core,
                                performanceMode: performanceMode,
                                graphicsAPI: graphicsAPI,
                                screenMode: mode,
                                padSurfaceActive: padActive
                            )
                            let status = bootPath.withCString(core.boot)
                            if let cpu = core.cpuMode?(), cpu == 2 {
                                detectedJIT = true
                            }
                            if status != 0 {
                                let detail = core.latestStatus().map { "\n" + $0 } ?? ""
                                switch status {
                                case 3, 4, 9:
                                    failure = "缺少此加密 Wii U 游戏的密钥。请点击右上角「导入 keys.txt」或将 keys.txt 放入 BIOS/wiiu 后重试。"
                                case 6:
                                    failure = "选中的是更新或 DLC，请先导入并启动基础游戏。"
                                default:
                                    failure = "Wii U 核心无法载入此游戏，错误码 " + String(status) + detail
                                }
                            }
                        } catch {
                            failure = error.localizedDescription
                        }
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.starting = false
                            self.error = failure
                            self.jitActive = detectedJIT
                            if failure == nil {
                                self.bootSucceeded = true
                                // Sync live drawable geometry & output routing immediately after CemuRun creates the renderer.
                                let w = Int32(max(1, self.tvView.bounds.width))
                                let h = Int32(max(1, self.tvView.bounds.height))
                                let s = max(1.0, Double(self.tvView.contentScaleFactor))
                                if w > 1 && h > 1 {
                                    core.resize(w, h, s, true)
                                }
                                self.applyScreenMode(self.screenMode)
                                self.startGamepadPolling()
                                self.startFPSPolling()
                            } else {
                                self.launched = false
                            }
                        }
                    }
                }

                tvSurface.resized = handleSurfaceLayout
                if tvSurface.window != nil && tvSurface.bounds.width > 1 && tvSurface.bounds.height > 1 {
                    handleSurfaceLayout()
                } else {
                    tvSurface.setNeedsLayout()
                }
            } catch {
                self?.error = error.localizedDescription
                self?.starting = false
            }
        }
    }

    private func startFPSPolling() {
        fpsTimer?.invalidate()
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let core = self.core, self.bootSucceeded, !self.closing else { return }
                if let fps = core.getFPS?(), fps.isFinite, fps >= 0 {
                    self.currentFPS = Int(fps.rounded())
                }
            }
        }
    }

    nonisolated private static func resolveBootPath(for url: URL) -> String {
        let fm = FileManager.default
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return url.path
        }
        let metadata = url.appendingPathComponent("title.tmd")
        if fm.fileExists(atPath: metadata.path) { return metadata.path }
        let code = url.appendingPathComponent("code", isDirectory: true)
        if let rpx = ((try? fm.contentsOfDirectory(at: code, includingPropertiesForKeys: nil)) ?? [])
            .sorted(by: { $0.path < $1.path })
            .first(where: { $0.pathExtension.lowercased() == "rpx" }) {
            return rpx.path
        }
        return url.path
    }

    func setPaused(_ paused: Bool) {
        guard let core, bootSucceeded, !closing else { return }
        core.releaseButtons()
        core.queue.async { paused ? core.pause() : core.resume() }
    }

    func close(completion: @escaping () -> Void) {
        guard !closing else { return }
        closing = true
        stopping = true
        fpsTimer?.invalidate()
        fpsTimer = nil
        stopGamepadPolling()
        tvView.resized = nil
        padView.resized = nil
        guard let core else { completion(); return }
        core.releaseButtons()
        if padSurfaceRegistered || core.hasPadSurface?() == true {
            core.releasePadSurface?()
            padSurfaceRegistered = false
        }
        core.route(false, false)
        let shouldStop = bootSucceeded || launched
        core.queue.async {
            if shouldStop { core.stop() }
            DispatchQueue.main.async {
                self.stopping = false
                completion()
            }
        }
    }

    private func registerPadSurfaceIfNeeded() {
        guard let core, !padSurfaceRegistered, !closing else { return }
        guard padView.window != nil, padView.bounds.width > 1, padView.bounds.height > 1 else {
            padView.setNeedsLayout()
            return
        }
        let scale = max(1.0, Double(padView.contentScaleFactor))
        let w = Int32(max(1, padView.bounds.width))
        let h = Int32(max(1, padView.bounds.height))
        core.registerPad(padView, width: w, height: h, scale: scale)
        padSurfaceRegistered = true
        core.ensurePadLayer?()
    }

    func applyScreenMode(_ mode: Int) {
        screenMode = mode
        guard let core, !closing else { return }
        core.setSkipHiddenScreen?(false, false)
        switch mode {
        case 1: // Single screen: GamePad on main tvView
            core.route(true, false)
            core.setVisibleOutputs?(true, false)
        case 2: // Dual screen: TV on tvView + GamePad on padView
            core.route(false, false)
            registerPadSurfaceIfNeeded()
            let hasPad = padSurfaceRegistered || core.hasPadSurface?() == true
            core.setVisibleOutputs?(true, hasPad)
            if hasPad { core.ensurePadLayer?() }
        default: // 0: Single screen: TV on main tvView
            core.route(false, false)
            core.setVisibleOutputs?(true, false)
        }
    }

    func cycleScreenMode() {
        applyScreenMode((screenMode + 1) % 3)
    }

    var screenModeLabel: String {
        switch screenMode {
        case 1: return "副屏"
        case 2: return "双屏"
        default: return "TV"
        }
    }
}

private struct WiiUSurface: UIViewRepresentable {
    let view: NativeMetalView
    func makeUIView(context: Context) -> NativeMetalView { view }
    func updateUIView(_ uiView: NativeMetalView, context: Context) {}
}

struct WiiUPlayer: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = WiiUSession()
    @State private var importingKeys = false
    @State private var keysNotice: String?
    @State private var showingPauseMenu = false
    @State private var hasController = !GCController.controllers().isEmpty
    @State private var showVirtualPad = GCController.controllers().isEmpty
    @AppStorage("phone.player.padOpacity") private var padOpacity = 0.86
    @AppStorage(TouchPadHaptics.defaultsKey) private var hapticsEnabled = true
    @AppStorage("phone.player.wiiu.performanceMode") private var performanceMode = 0
    @AppStorage("phone.player.wiiu.graphicsAPI") private var graphicsAPI = 2
    @AppStorage("phone.player.wiiu.screenMode") private var savedScreenMode = 0
    let rom: PhoneLibrary.ROM
    let library: PhoneLibrary

    private var pauseSubtitle: String {
        let renderer = graphicsAPI == 2 ? "Metal" : "Vulkan"
        let cpu = session.jitActive ? "JIT 重编译" : "无 JIT 优化"
        let fps = session.currentFPS > 0 ? " · \(session.currentFPS) FPS" : ""
        return "Wii U · Cemu (\(renderer) · \(cpu)\(fps))"
    }

    var body: some View {
        FullScreenReader { fullSize, safeInsets in
            let wide = fullSize.width > fullSize.height
            ZStack {
                Color.black

                if let error = session.error {
                    VStack(spacing: 16) {
                        ContentUnavailableView {
                            Label("无法启动", systemImage: "exclamationmark.circle")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("导入 keys.txt") { importingKeys = true }
                                .buttonStyle(.bordered)
                        }
                        .foregroundStyle(.white)
                        Button("返回游戏库") { session.close { dismiss() } }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(white: 0.06))
                            .padding(.horizontal, 22)
                            .frame(height: 42)
                            .background(Color(white: 0.94), in: Capsule())
                            .buttonStyle(PhoneTactileButtonStyle())
                    }
                    .padding(24)
                } else {
                    // Keep WiiUSurface at one stable SwiftUI identity across portrait/landscape
                    // rotations so UIKit never detaches the CAMetalLayer while Cemu renders.
                    VStack(spacing: 0) {
                        if !wide {
                            HStack(spacing: 8) {
                                Spacer()
                                PlayerFloatingPill(title: rom.title, hasController: hasController) {
                                    openPauseMenu()
                                }
                                screenToggleButton
                                Spacer()
                            }
                            .padding(.top, max(safeInsets.top, 8) + 4)
                            .padding(.bottom, 8)
                        }

                        wiiUSurfaceView(wide: wide, rounded: !wide)
                            .frame(maxWidth: .infinity, maxHeight: wide ? .infinity : nil)
                            .padding(.horizontal, wide ? 0 : 10)
                            .padding(.bottom, wide ? 0 : 10)

                        if !wide {
                            if showVirtualPad {
                                VStack(spacing: 12) {
                                    HStack {
                                        HStack(spacing: 6) { padButton("L", 5); padButton("ZL", 7) }
                                        Spacer()
                                        HStack(spacing: 6) { padButton("ZR", 8); padButton("R", 6) }
                                    }
                                    HStack {
                                        TouchDPad { state in
                                            session.setTouchButton(11, pressed: state.up)
                                            session.setTouchButton(12, pressed: state.down)
                                            session.setTouchButton(13, pressed: state.left)
                                            session.setTouchButton(14, pressed: state.right)
                                        }
                                        .frame(width: 124, height: 124)
                                        Spacer()
                                        TouchDiamondPad(labels: .init(top: "X", left: "Y", right: "A", bottom: "B")) { state in
                                            session.setTouchButton(3, pressed: state.top)
                                            session.setTouchButton(4, pressed: state.left)
                                            session.setTouchButton(1, pressed: state.right)
                                            session.setTouchButton(2, pressed: state.bottom)
                                        }
                                        .frame(width: 124, height: 124)
                                    }
                                    HStack {
                                        TouchAnalogStick(invertY: true) { x, y in
                                            session.setTouchStick(0, x: x, y: y)
                                        }
                                        .frame(width: 74, height: 74)
                                        Spacer()
                                        HStack(spacing: 12) { padButton("−", 10); padButton("+", 9) }
                                        Spacer()
                                        TouchAnalogStick(invertY: true) { x, y in
                                            session.setTouchStick(1, x: x, y: y)
                                        }
                                        .frame(width: 74, height: 74)
                                    }
                                }
                                .padding(.horizontal, max(max(safeInsets.leading, safeInsets.trailing), 18))
                                .padding(.top, 14)
                                .padding(.bottom, max(safeInsets.bottom, 16) + 4)
                                .background(Color.white.opacity(0.035))
                                .overlay(alignment: .top) {
                                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.75)
                                }
                                .opacity(padOpacity)
                                .transition(.opacity)
                            } else {
                                VStack(spacing: 6) {
                                    Image(systemName: "gamecontroller.fill")
                                        .font(.system(size: 20))
                                        .foregroundStyle(.white.opacity(0.45))
                                    Text(hasController ? "已连接实体手柄 · 虚拟按键已自动隐藏" : "虚拟按键已隐藏")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.6))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 28)
                                .padding(.bottom, max(safeInsets.bottom, 28) + 8)
                            }
                        }
                    }
                    .overlay {
                        if wide && showVirtualPad {
                            HStack {
                                leftWiiUControls
                                Spacer()
                                rightWiiUControls
                            }
                            .padding(.leading, max(safeInsets.leading, 14))
                            .padding(.trailing, max(safeInsets.trailing, 14))
                            .padding(.top, max(safeInsets.top, 12))
                            .padding(.bottom, max(safeInsets.bottom, 12))
                            .opacity(padOpacity)
                            .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .top) {
                        if wide {
                            HStack(spacing: 8) {
                                PlayerFloatingPill(title: rom.title, hasController: hasController) {
                                    openPauseMenu()
                                }
                                screenToggleButton
                            }
                            .padding(.top, max(safeInsets.top, 10))
                        }
                    }
                }

                if session.starting || session.stopping {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.large).tint(.white)
                        Text(session.stopping ? "正在保存并退出…" : "正在载入 Wii U 游戏…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(22)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))
                }

                if showingPauseMenu && !session.starting {
                    PlayerPauseOverlay(
                        title: rom.title,
                        subtitle: pauseSubtitle,
                        hasController: hasController,
                        showVirtualPad: $showVirtualPad,
                        padOpacity: $padOpacity,
                        hapticsEnabled: $hapticsEnabled,
                        isExiting: session.stopping,
                        onResume: { closePauseMenu() },
                        onExit: {
                            showingPauseMenu = false
                            session.close { dismiss() }
                        }
                    ) {
                        Divider().overlay(Color.white.opacity(0.08))
                        VStack(alignment: .leading, spacing: 6) {
                            Text("屏幕显示（TV / GamePad 副屏 / 双屏同显）")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.68))
                            Picker("屏幕显示", selection: Binding(
                                get: { session.screenMode },
                                set: { mode in
                                    savedScreenMode = mode
                                    session.applyScreenMode(mode)
                                }
                            )) {
                                Text("TV 主屏").tag(0)
                                Text("GamePad 副屏").tag(1)
                                Text("双屏同显").tag(2)
                            }
                            .pickerStyle(.segmented)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("性能模式（推荐极致流畅）")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.68))
                            Picker("性能模式", selection: $performanceMode) {
                                Text("极致流畅").tag(0)
                                Text("均衡").tag(1)
                                Text("高画质").tag(2)
                            }
                            .pickerStyle(.segmented)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("图形后端（下次启动生效）")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.68))
                            Picker("图形后端", selection: $graphicsAPI) {
                                Text("Metal 原生").tag(2)
                                Text("Vulkan (MoltenVK)").tag(1)
                            }
                            .pickerStyle(.segmented)
                        }
                        Button {
                            importingKeys = true
                        } label: {
                            HStack {
                                Label("导入 Wii U keys.txt…", systemImage: "key")
                                    .font(.system(size: 12, weight: .medium))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(PhoneTactileButtonStyle())
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: showVirtualPad)
            .animation(.easeOut(duration: 0.16), value: showingPauseMenu)
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .task {
            syncControllerState()
            session.start(
                rom: rom,
                library: library,
                performanceMode: performanceMode,
                graphicsAPI: graphicsAPI,
                initialScreenMode: savedScreenMode
            )
        }
        .onChange(of: performanceMode) { _, mode in
            session.updatePerformanceTuning(performanceMode: mode, graphicsAPI: graphicsAPI)
        }
        .onChange(of: graphicsAPI) { _, api in
            session.updatePerformanceTuning(performanceMode: performanceMode, graphicsAPI: api)
        }
        .interactiveDismissDisabled()
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
            syncControllerState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
            syncControllerState()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in session.setPaused(true) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if !showingPauseMenu { session.setPaused(false) }
        }
        .onDisappear { session.close {} }
        .fileImporter(isPresented: $importingKeys, allowedContentTypes: [.plainText, .data]) { result in
            do {
                let source = try result.get()
                let access = source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                let folder = library.bios.appendingPathComponent(rom.platform.folder, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let data = try Data(contentsOf: source)
                try data.write(to: folder.appendingPathComponent("keys.txt"), options: .atomic)
                keysNotice = "已导入 keys.txt，重新打开 Game Center 后将自动生效。"
            } catch {
                keysNotice = error.localizedDescription
            }
        }
        .alert("Wii U 密钥", isPresented: Binding(get: { keysNotice != nil }, set: { if !$0 { keysNotice = nil } })) {
            Button("好") { keysNotice = nil }
        } message: {
            Text(keysNotice ?? "")
        }
    }

    private var screenToggleButton: some View {
        Button {
            session.cycleScreenMode()
            savedScreenMode = session.screenMode
        } label: {
            Label(session.screenModeLabel, systemImage: session.screenMode == 2 ? "rectangle.split.2x1" : (session.screenMode == 1 ? "ipad.landscape" : "tv"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.75))
        }
        .buttonStyle(PhoneTactileButtonStyle())
    }

    @ViewBuilder
    private func wiiUSurfaceView(wide: Bool, rounded: Bool) -> some View {
        let tvSurface = WiiUSurface(view: session.tvView)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: rounded ? 12 : 0, style: .continuous))
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard session.screenMode == 1, let core = session.core else { return }
                let size = session.tvView.bounds.size
                guard size.width > 0, size.height > 0 else { return }
                let scale = max(1.0, Double(session.tvView.contentScaleFactor))
                let x = min(size.width, max(0, value.location.x)) * scale
                let y = min(size.height, max(0, value.location.y)) * scale
                core.touch(x, y, true)
            }.onEnded { _ in
                if session.screenMode == 1 { session.core?.touch(0, 0, false) }
            })

        let padSurface = WiiUSurface(view: session.padView)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 0.75))
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard let core = session.core else { return }
                let size = session.padView.bounds.size
                guard size.width > 0, size.height > 0 else { return }
                let scale = max(1.0, Double(session.padView.contentScaleFactor))
                let x = min(size.width, max(0, value.location.x)) * scale
                let y = min(size.height, max(0, value.location.y)) * scale
                core.touch(x, y, true)
            }.onEnded { _ in
                session.core?.touch(0, 0, false)
            })

        if session.screenMode == 2 {
            if wide {
                HStack(spacing: 6) {
                    tvSurface
                    padSurface
                }
            } else {
                VStack(spacing: 6) {
                    tvSurface
                    padSurface
                }
            }
        } else {
            tvSurface
        }
    }

    private var leftWiiUControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                padButton("L", 5)
                padButton("ZL", 7)
            }
            Spacer(minLength: 0)
            TouchDPad { state in
                session.setTouchButton(11, pressed: state.up)
                session.setTouchButton(12, pressed: state.down)
                session.setTouchButton(13, pressed: state.left)
                session.setTouchButton(14, pressed: state.right)
            }
            .frame(width: 118, height: 118)
            TouchAnalogStick(invertY: true) { x, y in
                session.setTouchStick(0, x: x, y: y)
            }
            .frame(width: 72, height: 72)
            Spacer(minLength: 0)
            padButton("−", 10)
        }
    }

    private var rightWiiUControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                padButton("ZR", 8)
                padButton("R", 6)
            }
            Spacer(minLength: 0)
            TouchDiamondPad(labels: .init(top: "X", left: "Y", right: "A", bottom: "B")) { state in
                session.setTouchButton(3, pressed: state.top)
                session.setTouchButton(4, pressed: state.left)
                session.setTouchButton(1, pressed: state.right)
                session.setTouchButton(2, pressed: state.bottom)
            }
            .frame(width: 118, height: 118)
            TouchAnalogStick(invertY: true) { x, y in
                session.setTouchStick(1, x: x, y: y)
            }
            .frame(width: 72, height: 72)
            Spacer(minLength: 0)
            padButton("+", 9)
        }
    }

    private func openPauseMenu() {
        session.setPaused(true)
        showingPauseMenu = true
    }

    private func closePauseMenu() {
        showingPauseMenu = false
        session.setPaused(false)
    }

    private func syncControllerState() {
        let connected = !GCController.controllers().isEmpty
        if connected != hasController {
            hasController = connected
            showVirtualPad = !connected
        }
    }

    private func padButton(_ title: String, _ id: Int32) -> some View {
        TouchPadButton(title: title) { pressed in
            session.setTouchButton(id, pressed: pressed)
        }
        .frame(width: 56, height: 34)
    }
}
