import AVFoundation
import GameController
import QuartzCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
#if canImport(GameCenterSaveSupport)
import GameCenterSaveSupport
#endif

// MARK: - Physical-Pixel Synced CAMetalLayer Surface

final class PS3MetalSurfaceView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    var onSurfaceResize: ((CAMetalLayer, UInt32, UInt32, Float) -> Void)?
    var resolutionPercent: Int = 75 {
        didSet {
            if resolutionPercent != oldValue {
                applyDrawableSize()
            }
        }
    }

    private var drawableWidth: UInt32 = 0
    private var drawableHeight: UInt32 = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        isMultipleTouchEnabled = false
        // MoltenVK swapchains require framebufferOnly = false for Vulkan transfer/blit/clear operations.
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = false
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        metalLayer.contentsGravity = .resizeAspect
        metalLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyDrawableSize()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyDrawableSize()
    }

    private var currentScale: CGFloat {
        let nativeScale = max(1.0, window?.screen.nativeScale ?? traitCollection.displayScale)
        guard bounds.width > 1, bounds.height > 1 else { return min(nativeScale, 2.0) }
        // Cap swapchain density to match PS3 720p (<=100% scale) or 1080p (>100% scale) output
        // rather than forcing a 2796x1290 3x Retina Vulkan swapchain every frame.
        let targetShortEdge: CGFloat = resolutionPercent > 100 ? 1080.0 : 720.0
        let shortEdgePoints = max(1.0, min(bounds.width, bounds.height))
        return min(nativeScale, max(1.0, targetShortEdge / shortEdgePoints))
    }

    private var currentRefreshRate: Float {
        let hz = window?.screen.maximumFramesPerSecond ?? 60
        return Float(max(30, hz))
    }

    func applyDrawableSize() {
        let scale = currentScale
        if contentScaleFactor != scale { contentScaleFactor = scale }
        if metalLayer.contentsScale != scale { metalLayer.contentsScale = scale }
        guard bounds.width > 1, bounds.height > 1 else { return }
        let w = UInt32(max(2, Int((bounds.width * scale).rounded()) & ~1))
        let h = UInt32(max(2, Int((bounds.height * scale).rounded()) & ~1))
        if w != drawableWidth || h != drawableHeight {
            drawableWidth = w
            drawableHeight = h
            metalLayer.drawableSize = CGSize(width: CGFloat(w), height: CGFloat(h))
            onSurfaceResize?(metalLayer, w, h, currentRefreshRate)
        }
    }

    func prepareInitialSurface() -> (CAMetalLayer, UInt32, UInt32, Float) {
        applyDrawableSize()
        if drawableWidth > 0 && drawableHeight > 0 {
            return (metalLayer, drawableWidth, drawableHeight, currentRefreshRate)
        }
        let scale = currentScale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        let fallbackW: UInt32 = 1280
        let fallbackH: UInt32 = 720
        drawableWidth = fallbackW
        drawableHeight = fallbackH
        metalLayer.drawableSize = CGSize(width: CGFloat(fallbackW), height: CGFloat(fallbackH))
        return (metalLayer, fallbackW, fallbackH, currentRefreshRate)
    }
}

private struct PS3SurfaceView: UIViewRepresentable {
    let view: PS3MetalSurfaceView
    func makeUIView(context: Context) -> PS3MetalSurfaceView { view }
    func updateUIView(_ uiView: PS3MetalSurfaceView, context: Context) {}
}

private final class PS3DisplayLinkProxy: NSObject {
    weak var target: PS3Session?
    init(target: PS3Session) { self.target = target }
    @objc func tick() {
        MainActor.assumeIsolated {
            target?.pollFrame()
        }
    }
}

// MARK: - PS3 Emulation Session

@MainActor
private final class PS3Session: NSObject, ObservableObject {
    @Published var error: String?
    @Published var missingFirmware = false
    @Published var statusText = "正在初始化 PS3 引擎…"
    @Published var starting = true
    @Published var stopping = false
    @Published var usingJIT = false
    @Published var firmwareVersion = ""
    @Published var pausedFPS = 0
    @Published var activeTitleID: String?

    var onControllerPauseToggle: (() -> Void)?

    let surfaceView = PS3MetalSurfaceView()
    private var core: GCPS3Core?
    private var launched = false
    private var closing = false
    private var userPaused = false
    private var inBackground = false
    private var audioInterrupted = false
    private var audioActive = false
    private var latestFPS = 0
    private var displayLink: CADisplayLink?
    private var metricCounter = 0
    private var metricsPending = false
    private var menuChordHeld = false
    private var menuHoldFrames = 0

    private struct SentPadSnapshot: Equatable {
        var buttons: UInt64
        var lx: Float
        var ly: Float
        var rx: Float
        var ry: Float
        var lt: Float
        var rt: Float
    }
    private var lastSentPad0: SentPadSnapshot?

    private var virtualButtons: UInt64 = 0
    private var virtualLeftStick: (Float, Float) = (0, 0)
    private var virtualRightStick: (Float, Float) = (0, 0)
    private var cachedControllers: [GCController] = []
    private var controllerObservers: [NSObjectProtocol] = []

    override init() {
        super.init()
        cachedControllers = GCController.controllers()
        let nc = NotificationCenter.default
        controllerObservers = [
            nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cachedControllers = GCController.controllers() }
            },
            nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cachedControllers = GCController.controllers() }
            }
        ]
    }

    deinit {
        for observer in controllerObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private nonisolated static let workerQueue = DispatchQueue(label: "GameCenter.PS3.Worker", qos: .userInitiated)
    private nonisolated static let titleMapDefaultsKey = "phone.ps3.romTitleMap.v1"

    private nonisolated static func prepareDirectories(
        library: PhoneLibrary,
        platform: PhoneLibrary.Format.Platform
    ) throws -> (support: URL, cache: URL) {
        let fm = FileManager.default
        let support = library.documents.appendingPathComponent("RPCS3", isDirectory: true)
        let cachesBase = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let cache = cachesBase.appendingPathComponent("GameCenter/RPCS3", isDirectory: true)
        let account = support.appendingPathComponent("dev_hdd0/home/00000001", isDirectory: true)
        let saveRoot = library.root.appendingPathComponent("save", isDirectory: true)
        let canonical = GameSaveLayout.folder(root: library.root, platform: "ps3")

        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createDirectory(at: account, withIntermediateDirectories: true)
        try fm.createDirectory(at: canonical, withIntermediateDirectories: true)

        // Match macOS MacGameSaveStorage: route savedata & trophy into GameLibrary/save/ps3
        // so Mac and iOS share a 1:1 unified save tree for iCloud Save Sync.
        for sub in ["savedata", "trophy"] {
            let legacy = account.appendingPathComponent(sub, isDirectory: true)
            let target = canonical.appendingPathComponent(sub, isDirectory: true)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try GameSaveLayout.migrate(legacy, to: target, saveRoot: saveRoot)
            if (try? fm.destinationOfSymbolicLink(atPath: legacy.path)) == nil {
                try GameSaveLayout.createAlias(at: legacy, to: target)
            }
        }

        library.seedSystemFiles(for: platform)
        let vshModule = support.appendingPathComponent("dev_flash/vsh/module/vsh.self")
        if !fm.fileExists(atPath: vshModule.path) {
            let biosFlash = library.bios.appendingPathComponent("ps3/dev_flash", isDirectory: true)
            let bundledFlash = PhoneLibrary.coreAssets(folder: platform.folder)?.appendingPathComponent("dev_flash", isDirectory: true)
            for candidate in [biosFlash, bundledFlash].compactMap({ $0 }) where fm.fileExists(atPath: candidate.path) {
                let dst = support.appendingPathComponent("dev_flash", isDirectory: true)
                try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
                PhoneLibrary.mergeTree(from: candidate, into: dst)
            }
        }

        return (support, cache)
    }

    private nonisolated static func discoverPUP(library: PhoneLibrary, romURL: URL) -> URL? {
        let fm = FileManager.default
        let searchDirs = [
            library.bios.appendingPathComponent("ps3", isDirectory: true),
            library.bios.appendingPathComponent("PS3", isDirectory: true),
            library.root.appendingPathComponent("ps3", isDirectory: true),
            romURL.deletingLastPathComponent(),
            PhoneLibrary.coreAssets(folder: "ps3")
        ].compactMap { $0 }
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles) else {
                continue
            }
            if let exact = items.first(where: { $0.lastPathComponent.caseInsensitiveCompare("PS3UPDAT.PUP") == .orderedSame }) {
                return exact
            }
            if let anyPUP = items.first(where: { $0.pathExtension.lowercased() == "pup" }) {
                return anyPUP
            }
        }
        return nil
    }

    private nonisolated static func installCompanionRAPs(core: GCPS3Core, library: PhoneLibrary, romURL: URL) {
        let fm = FileManager.default
        let dirs = [
            library.bios.appendingPathComponent("ps3", isDirectory: true),
            library.bios.appendingPathComponent("ps3/exdata", isDirectory: true),
            library.root.appendingPathComponent("ps3", isDirectory: true),
            romURL.deletingLastPathComponent()
        ]
        var seen = Set<String>()
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles) else {
                continue
            }
            for item in items where item.pathExtension.lowercased() == "rap" {
                let path = item.standardizedFileURL.path
                guard seen.insert(path).inserted else { continue }
                try? core.installRAP(atPath: path)
            }
        }
    }

    private nonisolated static func discoverDiscKey(for isoURL: URL) -> URL? {
        let fm = FileManager.default
        let dir = isoURL.deletingLastPathComponent()
        let stem = isoURL.deletingPathExtension().lastPathComponent
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
            return nil
        }
        for item in items {
            let ext = item.pathExtension.lowercased()
            guard ext == "dkey" || ext == "key" else { continue }
            if item.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(stem) == .orderedSame {
                return item
            }
        }
        return nil
    }

    private nonisolated static func romCacheSignature(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        let mtime = Int((values?.contentModificationDate ?? .distantPast).timeIntervalSince1970)
        return "\(url.lastPathComponent)|\(size)|\(mtime)"
    }

    private nonisolated static func resolveOrInstallGame(
        core: GCPS3Core,
        romURL: URL,
        onProgress: @escaping @Sendable (String) -> Void
    ) throws -> String {
        let signature = romCacheSignature(romURL)
        let savedMap = (UserDefaults.standard.dictionary(forKey: titleMapDefaultsKey) as? [String: String]) ?? [:]
        let preInstalled = core.installedGames()
        let preIDs = Set(preInstalled.filter(\.bootable).map(\.titleID))

        let detectedID = MobileLibraryFormat.ps3TitleID(romURL)
        if let cachedID = savedMap[signature], preIDs.contains(cachedID) {
            return cachedID
        }
        if let detectedID, romURL.pathExtension.lowercased() != "pkg", preIDs.contains(detectedID) {
            var updated = savedMap
            updated[signature] = detectedID
            UserDefaults.standard.set(updated, forKey: titleMapDefaultsKey)
            return detectedID
        }

        let isDir = (try? romURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let progressHandler: GCPS3InstallProgressBlock = { completed, total, stage in
            if total > 0 {
                let pct = min(100, Int((Double(completed) * 100.0 / Double(total)).rounded()))
                let label = stage.isEmpty ? "正在安装 PS3 游戏数据" : stage
                onProgress("\(label)（\(pct)%）…")
            } else if !stage.isEmpty {
                onProgress(stage)
            }
        }

        if isDir {
            onProgress("正在导入 PS3 游戏目录…")
            try core.installFolder(atPath: romURL.path, progress: progressHandler)
        } else {
            let ext = romURL.pathExtension.lowercased()
            switch ext {
            case "iso":
                onProgress("正在安装 PS3 光盘镜像（首次运行需导入到模拟器资料库）…")
                let keyPath = discoverDiscKey(for: romURL)?.path
                try core.installISO(atPath: romURL.path, keyPath: keyPath, progress: progressHandler)
            case "pkg":
                onProgress("正在解包安装 PS3 PKG 安装包…")
                try core.installPackage(atPath: romURL.path, expectedTitleID: detectedID, progress: progressHandler)
            case "zip":
                onProgress("正在解压并安装 PS3 游戏归档…")
                try core.installZip(atPath: romURL.path, progress: progressHandler)
            default:
                throw NSError(domain: "com.phoenixicarus.gamecenter.ps3", code: 2001,
                              userInfo: [NSLocalizedDescriptionKey: "不支持的 PS3 游戏文件格式：.\(ext)"])
            }
        }

        let postInstalled = core.installedGames()
        let resolvedID: String? = if let detectedID,
                                     postInstalled.contains(where: { $0.titleID.caseInsensitiveCompare(detectedID) == .orderedSame && $0.bootable }) {
            postInstalled.first(where: { $0.titleID.caseInsensitiveCompare(detectedID) == .orderedSame })?.titleID
        } else if let added = postInstalled.first(where: { $0.bootable && !preIDs.contains($0.titleID) }) {
            added.titleID
        } else {
            postInstalled.first(where: \.bootable)?.titleID
        }

        guard let titleID = resolvedID, !titleID.isEmpty else {
            throw NSError(domain: "com.phoenixicarus.gamecenter.ps3", code: 2002,
                          userInfo: [NSLocalizedDescriptionKey: "已完成数据包导入，但未检测到可启动的 PS3 主程序（若导入的是升级补丁或 DLC，请先导入游戏本体）。"])
        }

        var updated = savedMap
        updated[signature] = titleID
        UserDefaults.standard.set(updated, forKey: titleMapDefaultsKey)
        return titleID
    }

    nonisolated static func applyPreset(
        core: GCPS3Core,
        titleID: String,
        performanceMode: Int,
        resolutionPercent: Int,
        frameSkipEnabled: Bool
    ) {
        let clampedRes = [50, 75, 100, 150].contains(resolutionPercent) ? resolutionPercent : 75
        let shaderMode = performanceMode == 2
            ? "Async Recompiler (multi-threaded)"
            : "Async Recompiler with Shader Interpreter"
        let shaderPrecision = performanceMode == 0 ? "Low" : (performanceMode == 1 ? "High" : "Auto")
        let msaa = performanceMode == 2 ? "Auto" : "Disabled"
        let outputScaling = performanceMode == 0 ? "Nearest" : "Bilinear"
        let zcull = performanceMode == 2 ? "Precise" : (performanceMode == 1 ? "Approximate" : "Relaxed")
        let aniso = performanceMode == 0 ? "0" : (performanceMode == 1 ? "2" : "4")
        let spuXFloat = performanceMode == 2 ? "Accurate" : (performanceMode == 1 ? "Approximate" : "Relaxed")
        let preferredSPUThreads = performanceMode == 0 ? "2" : "0"
        let vsync = performanceMode == 0 ? "Disabled" : "Adaptive"
        // Always write explicit PPU/SPU decoder modes matching current JIT state so a prior
        // JIT-enabled config_<TITLE_ID>.yml never crashes a subsequent JIT-less launch.
        let ppuDecoder = core.usingJIT ? "Recompiler (LLVM)" : "Interpreter (static)"
        let spuDecoder = core.usingJIT ? "Recompiler (LLVM)" : "Interpreter (static)"

        let globalSettings: [(String, String)] = [
            ("emulator.prevent_display_sleep", "true"),
            ("gpu.stretch_to_display", "false"),
            ("cpu.ppu_decoder", ppuDecoder),
            ("cpu.spu_decoder", spuDecoder),
            ("cpu.spu_block_size", "Safe"),
            ("audio.enable_buffering", "true"),
            ("audio.time_stretching", "true"),
            ("audio.convert_to_16_bit", "true"),
            ("advanced.silence_logs", "true"),
            ("advanced.disable_msl_fast_math", "false"),
            ("advanced.sleep_timers", "Usleep Only"),
            ("advanced.fifo_accuracy", "Atomic")
        ]
        for (key, value) in globalSettings {
            core.setGlobalSetting(key, value: value)
        }

        let perGame: [(String, String)] = [
            ("gpu.stretch_to_display", "false"),
            ("gpu.aspect_ratio", "16:9"),
            ("gpu.resolution_scale", "\(clampedRes)"),
            ("gpu.shader_mode", shaderMode),
            ("gpu.shader_precision", shaderPrecision),
            ("gpu.msaa", msaa),
            ("gpu.output_scaling", outputScaling),
            ("gpu.vsync", vsync),
            ("gpu.write_color_buffers", "false"),
            ("gpu.strict_rendering", "false"),
            ("gpu.async_texture_uploads", "true"),
            ("gpu.multithreaded_rsx", "true"),
            ("gpu.anisotropic_filter", aniso),
            ("gpu.frame_skip_enabled", frameSkipEnabled ? "true" : "false"),
            ("gpu.consecutive_frames_to_draw", "2"),
            ("gpu.consecutive_frames_to_skip", "1"),
            ("gpu.zcull_accuracy", zcull),
            ("cpu.ppu_decoder", ppuDecoder),
            ("cpu.spu_decoder", spuDecoder),
            ("cpu.spu_loop_detection", "true"),
            ("cpu.spu_block_size", "Safe"),
            ("cpu.spu_xfloat_accuracy", spuXFloat),
            ("cpu.preferred_spu_threads", preferredSPUThreads),
            ("audio.enable_buffering", "true"),
            ("audio.time_stretching", "true"),
            ("audio.convert_to_16_bit", "true"),
            ("advanced.read_color_buffers", "false"),
            ("advanced.read_depth_buffer", "false"),
            ("advanced.write_depth_buffer", "false"),
            ("advanced.silence_logs", "true"),
            ("advanced.disable_msl_fast_math", "false"),
            ("advanced.sleep_timers", "Usleep Only"),
            ("advanced.fifo_accuracy", "Atomic")
        ]
        for (key, value) in perGame {
            core.setGlobalSetting(key, value: value)
            core.setGameSettingForTitleID(titleID, key: key, value: value)
        }
    }

    func start(
        rom: PhoneLibrary.ROM,
        library: PhoneLibrary,
        performanceMode: Int,
        resolutionPercent: Int,
        frameSkipEnabled: Bool,
        preferJIT: Bool
    ) {
        guard !launched, !closing else { return }
        error = nil
        missingFirmware = false
        starting = true
        userPaused = false
        lastSentPad0 = nil
        statusText = "正在准备 PS3 运行环境…"
        surfaceView.resolutionPercent = resolutionPercent

        // Release S2Arm's 4 GiB reservation if unused so RPCS3's guest VM & JIT arena map cleanly.
        if gc_s2arm_release_va_window() != 0 {
            starting = false
            error = "当前进程已运行过 Switch 游戏并占用虚拟地址空间，请彻底关闭并重新打开 Game Center 后再启动 PS3 游戏。"
            return
        }

        guard GCPS3Core.isFrameworkAvailable() else {
            starting = false
            error = "未检测到内置的 RPCS3Core.framework。请在 Mac 端重新生成并安装最新版 iOS IPA。"
            return
        }

        UIApplication.shared.isIdleTimerDisabled = true
        GCController.startWirelessControllerDiscovery {}

        _ = surfaceView.prepareInitialSurface()
        surfaceView.onSurfaceResize = { [weak self] layer, w, h, hz in
            // Do not call setDisplaySurface concurrently while workerQueue is inside bootGame.
            guard let self, self.launched, !self.closing, let core = self.core else { return }
            try? core.setDisplaySurface(layer: layer, width: w, height: h, refreshRate: hz)
        }

        let romURL = rom.url
        let platform = rom.platform
        let pushStatus: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor in
                self?.statusText = message
            }
        }

        Self.workerQueue.async { [weak self] in
            do {
                let dirs = try Self.prepareDirectories(library: library, platform: platform)
                let loadedCore = try GCPS3Core.sharedCore(
                    withSupportPath: dirs.support.path,
                    cachePath: dirs.cache.path,
                    preferJIT: preferJIT
                )

                var fw = loadedCore.firmwareVersion()
                if fw.isEmpty, let pup = Self.discoverPUP(library: library, romURL: romURL) {
                    pushStatus("正在安装 PS3 系统固件（\(pup.lastPathComponent)）…")
                    var lastPct = -1
                    try loadedCore.installFirmware(atPath: pup.path, progress: { completed, total, stage in
                        let pct = total > 0 ? min(100, Int((Double(completed) * 100.0 / Double(total)).rounded())) : -1
                        if pct >= 0 {
                            if pct != lastPct {
                                lastPct = pct
                                pushStatus("正在安装 PS3 系统固件（\(pct)%）…")
                            }
                        } else if !stage.isEmpty {
                            pushStatus(stage)
                        }
                    })
                    fw = loadedCore.firmwareVersion()
                }

                guard !fw.isEmpty else {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.core = loadedCore
                        self.usingJIT = loadedCore.usingJIT
                        self.firmwareVersion = ""
                        self.starting = false
                        self.missingFirmware = true
                        self.error = "首次运行 PS3 游戏需要安装官方系统固件（PS3UPDAT.PUP）。\n可点击下方「导入固件 (.PUP)」直接选择文件，或将 PS3UPDAT.PUP 放入「文件 → Game Center → BIOS/ps3/」。"
                    }
                    return
                }

                Self.installCompanionRAPs(core: loadedCore, library: library, romURL: romURL)

                let titleID = try Self.resolveOrInstallGame(core: loadedCore, romURL: romURL, onProgress: pushStatus)

                Self.applyPreset(
                    core: loadedCore,
                    titleID: titleID,
                    performanceMode: performanceMode,
                    resolutionPercent: resolutionPercent,
                    frameSkipEnabled: frameSkipEnabled
                )

                var bootW: UInt32 = 0
                var bootH: UInt32 = 0
                try DispatchQueue.main.sync {
                    guard let self, !self.closing else { throw CancellationError() }
                    let (layer, w, h, hz) = self.surfaceView.prepareInitialSurface()
                    bootW = w
                    bootH = h
                    try loadedCore.setDisplaySurface(layer: layer, width: w, height: h, refreshRate: hz)
                    self.core = loadedCore
                    self.usingJIT = loadedCore.usingJIT
                    self.firmwareVersion = fw
                    self.activeTitleID = titleID
                    try self.activateAudioIfNeeded()
                    self.statusText = "正在启动 \(titleID)…"
                }

                try loadedCore.bootGame(withTitleID: titleID)

                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.closing else { return }
                    let (layer, w, h, hz) = self.surfaceView.prepareInitialSurface()
                    if w != bootW || h != bootH {
                        try? loadedCore.setDisplaySurface(layer: layer, width: w, height: h, refreshRate: hz)
                    }
                    self.launched = true
                    if self.inBackground || self.userPaused {
                        Self.workerQueue.async { loadedCore.pauseEmulation() }
                    }
                    self.starting = false
                    self.startDisplayLink()
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, !self.closing else { return }
                    self.deactivateAudio()
                    self.activeTitleID = nil
                    self.starting = false
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func installFirmwareAndResume(
        from sourceURL: URL,
        rom: PhoneLibrary.ROM,
        library: PhoneLibrary,
        performanceMode: Int,
        resolutionPercent: Int,
        frameSkipEnabled: Bool,
        preferJIT: Bool,
        onNotice: @escaping @MainActor (String) -> Void
    ) {
        let wasMissingFirmware = missingFirmware
        let activeCore = core
        let isLaunched = launched
        error = nil
        missingFirmware = false
        starting = true
        statusText = "正在导入并安装 PS3 系统固件…"

        let biosDir = library.bios.appendingPathComponent("ps3", isDirectory: true)
        let stagedPUP = biosDir.appendingPathComponent("PS3UPDAT.PUP")
        let pushFirmwareStatus: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor in
                self?.statusText = message
            }
        }
        let finishFirmware: @Sendable (String?, String) -> Void = { [weak self] newVer, msg in
            Task { @MainActor in
                if let newVer { self?.firmwareVersion = newVer }
                self?.starting = false
                onNotice(msg)
            }
        }

        Self.workerQueue.async { [weak self] in
            let access = sourceURL.startAccessingSecurityScopedResource()
            defer { if access { sourceURL.stopAccessingSecurityScopedResource() } }
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: biosDir, withIntermediateDirectories: true)
                let tempPUP = biosDir.appendingPathComponent(".tmp-\(UUID().uuidString).PUP")
                defer { try? fm.removeItem(at: tempPUP) }
                try fm.copyItem(at: sourceURL, to: tempPUP)
                if fm.fileExists(atPath: stagedPUP.path) {
                    _ = try fm.replaceItemAt(stagedPUP, withItemAt: tempPUP)
                } else {
                    try fm.moveItem(at: tempPUP, to: stagedPUP)
                }
            } catch {
                finishFirmware(nil, "拷贝固件文件失败：" + error.localizedDescription)
                return
            }

            if wasMissingFirmware && !isLaunched {
                Task { @MainActor [weak self] in
                    self?.start(
                        rom: rom,
                        library: library,
                        performanceMode: performanceMode,
                        resolutionPercent: resolutionPercent,
                        frameSkipEnabled: frameSkipEnabled,
                        preferJIT: preferJIT
                    )
                }
                return
            }

            guard let activeCore else {
                Task { @MainActor [weak self] in self?.starting = false }
                return
            }

            do {
                if activeCore.emulationState() != .stopped {
                    finishFirmware(nil, "已保存 PS3UPDAT.PUP 至 BIOS/ps3/，将在下次启动 PS3 游戏时自动应用更新。")
                    return
                }
                var lastPct = -1
                try activeCore.installFirmware(atPath: stagedPUP.path, progress: { completed, total, _ in
                    let pct = total > 0 ? min(100, Int((Double(completed) * 100.0 / Double(total)).rounded())) : 0
                    if pct != lastPct {
                        lastPct = pct
                        pushFirmwareStatus("正在更新 PS3 系统固件（\(pct)%）…")
                    }
                })
                let ver = activeCore.firmwareVersion()
                finishFirmware(ver, "PS3 系统固件 \(ver) 安装完成。")
            } catch {
                finishFirmware(nil, error.localizedDescription)
            }
        }
    }

    func updateLivePreset(performanceMode: Int, resolutionPercent: Int, frameSkipEnabled: Bool) {
        surfaceView.resolutionPercent = resolutionPercent
        guard let core, let titleID = activeTitleID, !titleID.isEmpty else { return }
        Self.workerQueue.async {
            if core.emulationState() == .stopped {
                Self.applyPreset(
                    core: core,
                    titleID: titleID,
                    performanceMode: performanceMode,
                    resolutionPercent: resolutionPercent,
                    frameSkipEnabled: frameSkipEnabled
                )
            }
        }
    }

    func clearShaderCache() -> String {
        guard let core, let titleID = activeTitleID, !titleID.isEmpty else {
            return "当前尚未加载游戏。"
        }
        if core.emulationState() != .stopped {
            let key = "phone.ps3.pendingClearShader." + titleID
            UserDefaults.standard.set(true, forKey: key)
            return "已标记清理着色器缓存，将在退出本局游戏时自动执行。"
        }
        return core.clearShaderCache(forTitleID: titleID)
            ? "已清除当前游戏的着色器缓存。"
            : "清理着色器缓存失败。"
    }

    func setButton(_ mask: GCPS3PadButtons, pressed: Bool) {
        if pressed {
            virtualButtons |= mask.rawValue
        } else {
            virtualButtons &= ~mask.rawValue
        }
        pushInputs()
    }

    func setStick(_ index: Int, x: Float, y: Float) {
        if index == 0 {
            virtualLeftStick = (x, y)
        } else {
            virtualRightStick = (x, y)
        }
        pushInputs()
    }

    // RPCS3 v0.12 registers these observers during core initialization. Its
    // RemoteIO backend waits for DidActivate even when AVAudioSession is active.
    private func activateAudioIfNeeded() throws {
        guard activeTitleID != nil, !closing, !audioActive, !audioInterrupted,
              !inBackground, !userPaused else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, options: [.mixWithOthers])
        try session.setActive(true)
        NotificationCenter.default.post(name: .init("RPCS3AudioSessionDidActivate"), object: nil)
        audioActive = true
    }

    private func deactivateAudio() {
        guard audioActive else { return }
        NotificationCenter.default.post(name: .init("RPCS3AudioSessionWillDeactivate"), object: nil)
        audioActive = false
        // iOS already deactivated the session when it delivered an interruption.
        if !audioInterrupted {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                NSLog("[RPCS3Core] Audio session deactivation failed: %@", error.localizedDescription)
            }
        }
    }

    private func restoreAudio() {
        do {
            try activateAudioIfNeeded()
        } catch {
            NSLog("[RPCS3Core] Audio session activation failed: %@", error.localizedDescription)
        }
    }

    func setAudioInterrupted(_ interrupted: Bool) {
        audioInterrupted = interrupted
        if interrupted {
            deactivateAudio()
        } else {
            restoreAudio()
        }
    }

    func setPaused(_ paused: Bool) {
        userPaused = paused
        if paused {
            pausedFPS = latestFPS
        } else {
            restoreAudio()
        }
        guard let core, launched, !closing, !inBackground else { return }
        if paused {
            virtualButtons = 0
            virtualLeftStick = (0, 0)
            virtualRightStick = (0, 0)
            lastSentPad0 = nil
            core.setPadStateForPlayer(
                0, connected: true, buttons: 0,
                leftStickX: 0, leftStickY: 0, rightStickX: 0, rightStickY: 0,
                leftTrigger: 0, rightTrigger: 0
            )
        }
        Self.workerQueue.async {
            if paused {
                core.pauseEmulation()
            } else {
                core.resumeEmulation()
            }
        }
    }

    func setBackground(_ inBackground: Bool) {
        self.inBackground = inBackground
        if inBackground {
            deactivateAudio()
        } else {
            restoreAudio()
        }
        guard let core, launched, !closing else { return }
        let shouldResume = !inBackground && !userPaused
        Self.workerQueue.async {
            if inBackground {
                core.pauseEmulation()
            } else if shouldResume {
                core.resumeEmulation()
            }
        }
    }

    func close(completion: @escaping () -> Void) {
        if closing {
            completion()
            return
        }
        closing = true
        deactivateAudio()
        stopping = true
        displayLink?.invalidate()
        displayLink = nil
        GCController.stopWirelessControllerDiscovery()
        UIApplication.shared.isIdleTimerDisabled = false

        guard let core else {
            stopping = false
            completion()
            return
        }

        let finishedTitleID = activeTitleID
        for player in UInt32(0)..<7 {
            core.setPadStateForPlayer(
                player, connected: false, buttons: 0,
                leftStickX: 0, leftStickY: 0, rightStickX: 0, rightStickY: 0,
                leftTrigger: 0, rightTrigger: 0
            )
        }

        Self.workerQueue.async { [weak self] in
            if core.emulationState() != .stopped && core.emulationState() != .unknown {
                core.stopEmulation()
                for _ in 0..<80 {
                    if core.emulationState() == .stopped { break }
                    usleep(50 * 1000)
                }
            }
            if let tid = finishedTitleID, !tid.isEmpty {
                let key = "phone.ps3.pendingClearShader." + tid
                if UserDefaults.standard.bool(forKey: key) {
                    UserDefaults.standard.removeObject(forKey: key)
                    _ = core.clearShaderCache(forTitleID: tid)
                }
            }
            _ = try? core.setDisplaySurface(layer: nil, width: 0, height: 0, refreshRate: 60)
            Task { @MainActor [weak self] in
                self?.stopping = false
                self?.launched = false
                completion()
            }
        }
    }

    private func startDisplayLink() {
        displayLink?.invalidate()
        let proxy = PS3DisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(PS3DisplayLinkProxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    fileprivate func pollFrame() {
        guard let core, !closing else { return }
        pushInputs()

        metricCounter &+= 1
        guard metricCounter % 30 == 0, !metricsPending else { return }
        metricsPending = true
        Self.workerQueue.async { [weak self] in
            let state = core.emulationState()
            var percent = -1.0
            let loading = state == .loading || state == .starting || state == .ready
            let stage = loading ? core.bootProgressStage(withPercent: &percent) : ""
            let progress = percent >= 0 && percent <= 100 ? "\(stage)（\(Int(percent.rounded()))%）" : stage
            let fps = state == .running ? Int(exactly: core.currentFPS().rounded()) : nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.metricsPending = false
                guard !self.closing, self.core === core else { return }
                if self.starting && !stage.isEmpty { self.statusText = progress }
                if state == .running {
                    self.starting = false
                    if let fps {
                        self.latestFPS = fps
                        if self.userPaused { self.pausedFPS = fps }
                    }
                }
            }
        }
    }

    private func pushInputs() {
        guard let core, launched, !closing else { return }
        let controllers = cachedControllers

        // Check controller pause shortcut (Menu+Options chord or ~0.6s Menu long-press).
        if let primary = controllers.first?.extendedGamepad {
            let menuDown = primary.buttonMenu.isPressed
            let optionsDown = primary.buttonOptions?.isPressed ?? false
            if menuDown && optionsDown {
                if !menuChordHeld {
                    menuChordHeld = true
                    menuHoldFrames = 0
                    onControllerPauseToggle?()
                }
            } else if menuDown {
                menuHoldFrames += 1
                if menuHoldFrames == 38 && !menuChordHeld {
                    menuChordHeld = true
                    onControllerPauseToggle?()
                }
            } else {
                menuChordHeld = false
                menuHoldFrames = 0
            }
        }

        guard !userPaused else { return }

        var p0Buttons = virtualButtons
        var p0LX = virtualLeftStick.0
        var p0LY = virtualLeftStick.1
        var p0RX = virtualRightStick.0
        var p0RY = virtualRightStick.1
        var p0LT: Float = (virtualButtons & GCPS3PadButtons.buttonL2.rawValue) != 0 ? 1.0 : 0.0
        var p0RT: Float = (virtualButtons & GCPS3PadButtons.buttonR2.rawValue) != 0 ? 1.0 : 0.0

        if let pad = controllers.first?.extendedGamepad {
            let mapped = Self.readGamepad(pad)
            p0Buttons |= mapped.buttons
            if abs(mapped.lx) > abs(p0LX) { p0LX = mapped.lx }
            if abs(mapped.ly) > abs(p0LY) { p0LY = mapped.ly }
            if abs(mapped.rx) > abs(p0RX) { p0RX = mapped.rx }
            if abs(mapped.ry) > abs(p0RY) { p0RY = mapped.ry }
            p0LT = max(p0LT, mapped.lt)
            p0RT = max(p0RT, mapped.rt)
        }

        let nextPad0 = SentPadSnapshot(
            buttons: p0Buttons,
            lx: p0LX, ly: p0LY,
            rx: p0RX, ry: p0RY,
            lt: p0LT, rt: p0RT
        )
        if nextPad0 != lastSentPad0 {
            lastSentPad0 = nextPad0
            core.setPadStateForPlayer(
                0, connected: true, buttons: p0Buttons,
                leftStickX: p0LX, leftStickY: p0LY,
                rightStickX: p0RX, rightStickY: p0RY,
                leftTrigger: p0LT, rightTrigger: p0RT
            )
        }

        let extraCount = min(7, controllers.count)
        if extraCount > 1 {
            for index in 1..<extraCount {
                if let pad = controllers[index].extendedGamepad {
                    let mapped = Self.readGamepad(pad)
                    core.setPadStateForPlayer(
                        UInt32(index), connected: true, buttons: mapped.buttons,
                        leftStickX: mapped.lx, leftStickY: mapped.ly,
                        rightStickX: mapped.rx, rightStickY: mapped.ry,
                        leftTrigger: mapped.lt, rightTrigger: mapped.rt
                    )
                }
            }
        }
    }

    private static func readGamepad(_ pad: GCExtendedGamepad) -> (
        buttons: UInt64, lx: Float, ly: Float, rx: Float, ry: Float, lt: Float, rt: Float
    ) {
        var b: UInt64 = 0
        if pad.dpad.up.isPressed { b |= GCPS3PadButtons.dPadUp.rawValue }
        if pad.dpad.down.isPressed { b |= GCPS3PadButtons.dPadDown.rawValue }
        if pad.dpad.left.isPressed { b |= GCPS3PadButtons.dPadLeft.rawValue }
        if pad.dpad.right.isPressed { b |= GCPS3PadButtons.dPadRight.rawValue }
        if pad.buttonA.isPressed { b |= GCPS3PadButtons.cross.rawValue }
        if pad.buttonB.isPressed { b |= GCPS3PadButtons.circle.rawValue }
        if pad.buttonX.isPressed { b |= GCPS3PadButtons.square.rawValue }
        if pad.buttonY.isPressed { b |= GCPS3PadButtons.triangle.rawValue }
        if pad.leftShoulder.isPressed { b |= GCPS3PadButtons.buttonL1.rawValue }
        if pad.rightShoulder.isPressed { b |= GCPS3PadButtons.buttonR1.rawValue }
        let lt = pad.leftTrigger.value
        let rt = pad.rightTrigger.value
        if pad.leftTrigger.isPressed || lt > 0.15 { b |= GCPS3PadButtons.buttonL2.rawValue }
        if pad.rightTrigger.isPressed || rt > 0.15 { b |= GCPS3PadButtons.buttonR2.rawValue }
        if pad.leftThumbstickButton?.isPressed == true { b |= GCPS3PadButtons.buttonL3.rawValue }
        if pad.rightThumbstickButton?.isPressed == true { b |= GCPS3PadButtons.buttonR3.rawValue }
        if pad.buttonMenu.isPressed && !(pad.buttonOptions?.isPressed ?? false) {
            b |= GCPS3PadButtons.start.rawValue
        }
        if pad.buttonOptions?.isPressed == true && !pad.buttonMenu.isPressed {
            b |= GCPS3PadButtons.select.rawValue
        }
        if pad.buttonHome?.isPressed == true {
            b |= GCPS3PadButtons.PS.rawValue
        }
        return (
            b,
            pad.leftThumbstick.xAxis.value,
            pad.leftThumbstick.yAxis.value,
            pad.rightThumbstick.xAxis.value,
            pad.rightThumbstick.yAxis.value,
            lt,
            rt
        )
    }
}

private extension GCPS3PadButtons {
    static let dPadUp = GCPS3PadButtons(rawValue: 1 << 0)
    static let dPadDown = GCPS3PadButtons(rawValue: 1 << 1)
    static let dPadLeft = GCPS3PadButtons(rawValue: 1 << 2)
    static let dPadRight = GCPS3PadButtons(rawValue: 1 << 3)
    static let cross = GCPS3PadButtons(rawValue: 1 << 4)
    static let circle = GCPS3PadButtons(rawValue: 1 << 5)
    static let square = GCPS3PadButtons(rawValue: 1 << 6)
    static let triangle = GCPS3PadButtons(rawValue: 1 << 7)
    static let buttonL1 = GCPS3PadButtons(rawValue: 1 << 8)
    static let buttonR1 = GCPS3PadButtons(rawValue: 1 << 9)
    static let buttonL2 = GCPS3PadButtons(rawValue: 1 << 10)
    static let buttonR2 = GCPS3PadButtons(rawValue: 1 << 11)
    static let buttonL3 = GCPS3PadButtons(rawValue: 1 << 12)
    static let buttonR3 = GCPS3PadButtons(rawValue: 1 << 13)
    static let start = GCPS3PadButtons(rawValue: 1 << 14)
    static let select = GCPS3PadButtons(rawValue: 1 << 15)
    static let PS = GCPS3PadButtons(rawValue: 1 << 16)
}

// MARK: - SwiftUI PS3 Player View

struct PS3Player: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = PS3Session()
    @State private var showingPauseMenu = false
    @State private var importingFirmware = false
    @State private var noticeText: String?
    @State private var hasController = !GCController.controllers().isEmpty
    @State private var showVirtualPad = GCController.controllers().isEmpty
    @AppStorage("phone.player.padOpacity") private var padOpacity = 0.86
    @AppStorage(TouchPadHaptics.defaultsKey) private var hapticsEnabled = true
    @AppStorage("phone.player.ps3.performanceMode") private var performanceMode = 0
    @AppStorage("phone.player.ps3.resolutionPercent") private var resolutionPercent = 75
    @AppStorage("phone.player.ps3.frameSkip") private var frameSkipEnabled = false
    @AppStorage("phone.player.ps3.preferJIT") private var preferJIT = true

    let rom: PhoneLibrary.ROM
    let library: PhoneLibrary

    private var pauseSubtitle: String {
        let mode = session.usingJIT ? "JIT 加速" : "解释器（无 JIT · 性能严重受限）"
        let fw = session.firmwareVersion.isEmpty ? "" : " · FW \(session.firmwareVersion)"
        let fps = session.pausedFPS > 0 ? " · \(session.pausedFPS) FPS" : ""
        return "PS3 · RPCS3 v0.12 (Vulkan · \(mode)\(fw)\(fps))"
    }

    var body: some View {
        FullScreenReader { fullSize, safeInsets in
            let wide = fullSize.width > fullSize.height
            let padSide: CGFloat = wide ? min(122, fullSize.height * 0.37) : min(126, fullSize.width * 0.34)

            ZStack {
                Color.black

                if let error = session.error {
                    VStack(spacing: 16) {
                        ContentUnavailableView {
                            Label(session.missingFirmware ? "需要安装 PS3 系统固件" : "无法启动 PS3 游戏",
                                  systemImage: session.missingFirmware ? "cpu" : "exclamationmark.circle")
                        } description: {
                            Text(error)
                        } actions: {
                            HStack(spacing: 10) {
                                Button("导入固件 (.PUP)") {
                                    importingFirmware = true
                                }
                                .buttonStyle(.borderedProminent)

                                if !session.missingFirmware {
                                    Button("重试") {
                                        session.start(
                                            rom: rom,
                                            library: library,
                                            performanceMode: performanceMode,
                                            resolutionPercent: resolutionPercent,
                                            frameSkipEnabled: frameSkipEnabled,
                                            preferJIT: preferJIT
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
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
                    VStack(spacing: 0) {
                        if !wide {
                            HStack {
                                Spacer()
                                PlayerFloatingPill(title: rom.title, hasController: hasController) {
                                    openPauseMenu()
                                }
                                Spacer()
                            }
                            .padding(.top, max(safeInsets.top, 8) + 4)
                            .padding(.bottom, 8)
                        }

                        // Keep one stable CAMetalLayer instance across portrait and landscape rotations,
                        // scaling proportionally (16:9 aspect-fit) to fill the screen without stretching.
                        PS3SurfaceView(view: session.surfaceView)
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: wide ? .infinity : nil)
                            .clipShape(RoundedRectangle(cornerRadius: wide ? 0 : 12, style: .continuous))
                            .padding(.horizontal, wide ? 0 : 10)
                            .padding(.bottom, wide ? 0 : 10)

                        if !wide {
                            if showVirtualPad {
                                VStack(spacing: 10) {
                                    HStack(spacing: 6) {
                                        HStack(spacing: 5) {
                                            shoulder("L1", mask: .buttonL1)
                                            shoulder("L2", mask: .buttonL2)
                                            shoulder("L3", mask: .buttonL3, width: 44)
                                        }
                                        Spacer(minLength: 4)
                                        TouchPadButton(title: "PS") { session.setButton(.PS, pressed: $0) }
                                            .frame(width: 44, height: 30)
                                        Spacer(minLength: 4)
                                        HStack(spacing: 5) {
                                            shoulder("R3", mask: .buttonR3, width: 44)
                                            shoulder("R2", mask: .buttonR2)
                                            shoulder("R1", mask: .buttonR1)
                                        }
                                    }

                                    HStack(alignment: .center) {
                                        TouchDPad { state in
                                            session.setButton(.dPadUp, pressed: state.up)
                                            session.setButton(.dPadDown, pressed: state.down)
                                            session.setButton(.dPadLeft, pressed: state.left)
                                            session.setButton(.dPadRight, pressed: state.right)
                                        }
                                        .frame(width: padSide, height: padSide)

                                        Spacer()

                                        TouchDiamondPad(labels: .init(top: "△", left: "□", right: "○", bottom: "×")) { state in
                                            session.setButton(.triangle, pressed: state.top)
                                            session.setButton(.square, pressed: state.left)
                                            session.setButton(.circle, pressed: state.right)
                                            session.setButton(.cross, pressed: state.bottom)
                                        }
                                        .frame(width: padSide, height: padSide)
                                    }

                                    HStack {
                                        TouchAnalogStick(invertY: true) { x, y in
                                            session.setStick(0, x: x, y: y)
                                        }
                                        .frame(width: 76, height: 76)

                                        Spacer()

                                        HStack(spacing: 10) {
                                            TouchPadButton(title: "SELECT") { session.setButton(.select, pressed: $0) }
                                                .frame(width: 68, height: 32)
                                            TouchPadButton(title: "START") { session.setButton(.start, pressed: $0) }
                                                .frame(width: 68, height: 32)
                                        }

                                        Spacer()

                                        TouchAnalogStick(invertY: true) { x, y in
                                            session.setStick(1, x: x, y: y)
                                        }
                                        .frame(width: 76, height: 76)
                                    }
                                }
                                .padding(.horizontal, max(max(safeInsets.leading, safeInsets.trailing), 14))
                                .padding(.top, 12)
                                .padding(.bottom, max(safeInsets.bottom, 14) + 4)
                                .background(Color.white.opacity(0.035))
                                .overlay(alignment: .top) {
                                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.75)
                                }
                                .opacity(padOpacity)
                                .transition(.opacity)
                            } else {
                                VStack(spacing: 6) {
                                    Image(systemName: "gamecontroller.fill")
                                        .font(.system(size: 18))
                                        .foregroundStyle(.white.opacity(0.45))
                                    Text(hasController ? "已连接实体手柄 · 虚拟按键已自动隐藏" : "虚拟按键已隐藏")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.6))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 24)
                                .padding(.bottom, max(safeInsets.bottom, 24) + 6)
                            }
                        }
                    }
                    .overlay {
                        if wide && showVirtualPad {
                            HStack {
                                VStack(spacing: 8) {
                                    HStack(spacing: 5) {
                                        shoulder("L1", mask: .buttonL1)
                                        shoulder("L2", mask: .buttonL2)
                                        shoulder("L3", mask: .buttonL3, width: 42)
                                    }
                                    Spacer(minLength: 0)
                                    TouchDPad { state in
                                        session.setButton(.dPadUp, pressed: state.up)
                                        session.setButton(.dPadDown, pressed: state.down)
                                        session.setButton(.dPadLeft, pressed: state.left)
                                        session.setButton(.dPadRight, pressed: state.right)
                                    }
                                    .frame(width: min(padSide, 112), height: min(padSide, 112))
                                    TouchAnalogStick(invertY: true) { x, y in
                                        session.setStick(0, x: x, y: y)
                                    }
                                    .frame(width: 70, height: 70)
                                    Spacer(minLength: 0)
                                    HStack(spacing: 6) {
                                        TouchPadButton(title: "Select") { session.setButton(.select, pressed: $0) }
                                            .frame(width: 66, height: 30)
                                        TouchPadButton(title: "PS") { session.setButton(.PS, pressed: $0) }
                                            .frame(width: 42, height: 30)
                                    }
                                }
                                Spacer()
                                VStack(spacing: 8) {
                                    HStack(spacing: 5) {
                                        shoulder("R3", mask: .buttonR3, width: 42)
                                        shoulder("R2", mask: .buttonR2)
                                        shoulder("R1", mask: .buttonR1)
                                    }
                                    Spacer(minLength: 0)
                                    TouchDiamondPad(labels: .init(top: "△", left: "□", right: "○", bottom: "×")) { state in
                                        session.setButton(.triangle, pressed: state.top)
                                        session.setButton(.square, pressed: state.left)
                                        session.setButton(.circle, pressed: state.right)
                                        session.setButton(.cross, pressed: state.bottom)
                                    }
                                    .frame(width: min(padSide, 112), height: min(padSide, 112))
                                    TouchAnalogStick(invertY: true) { x, y in
                                        session.setStick(1, x: x, y: y)
                                    }
                                    .frame(width: 70, height: 70)
                                    Spacer(minLength: 0)
                                    TouchPadButton(title: "Start") { session.setButton(.start, pressed: $0) }
                                        .frame(width: 72, height: 30)
                                }
                            }
                            .padding(.leading, max(safeInsets.leading, 14))
                            .padding(.trailing, max(safeInsets.trailing, 14))
                            .padding(.top, max(safeInsets.top, 10))
                            .padding(.bottom, max(safeInsets.bottom, 10))
                            .opacity(padOpacity)
                            .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .top) {
                        if wide {
                            PlayerFloatingPill(title: rom.title, hasController: hasController) {
                                openPauseMenu()
                            }
                            .padding(.top, max(safeInsets.top, 10))
                        }
                    }
                }

                if (session.starting || session.stopping) && session.error == nil {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.large).tint(.white)
                        Text(session.stopping ? "正在退出…" : session.statusText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .multilineTextAlignment(.center)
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

                        Toggle("连接调试器时自动启用 JIT 加速（重启应用生效）", isOn: $preferJIT)
                            .font(.system(size: 13, weight: .medium))
                            .tint(.white)

                        Toggle("启用跳帧（仅在重度掉帧时开启，下次启动生效）", isOn: $frameSkipEnabled)
                            .font(.system(size: 13, weight: .medium))
                            .tint(.white)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("性能预设（下次启动游戏生效）")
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
                            Text("渲染分辨率缩放（下次启动游戏生效）")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.68))
                            Picker("分辨率", selection: $resolutionPercent) {
                                Text("50%").tag(50)
                                Text("75%").tag(75)
                                Text("100% 原生").tag(100)
                                Text("150% 高清").tag(150)
                            }
                            .pickerStyle(.segmented)
                        }

                        HStack(spacing: 10) {
                            Button {
                                importingFirmware = true
                            } label: {
                                Label(session.firmwareVersion.isEmpty ? "导入固件 (.PUP)" : "更新固件 (.PUP)", systemImage: "cpu")
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(PhoneTactileButtonStyle())

                            Button {
                                noticeText = session.clearShaderCache()
                            } label: {
                                Label("清理着色器", systemImage: "trash")
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(PhoneTactileButtonStyle())
                        }
                        .foregroundStyle(.white.opacity(0.90))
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
        .interactiveDismissDisabled()
        .task {
            syncControllerState()
            session.onControllerPauseToggle = {
                if showingPauseMenu {
                    closePauseMenu()
                } else if !session.starting && session.error == nil {
                    openPauseMenu()
                }
            }
            session.start(
                rom: rom,
                library: library,
                performanceMode: performanceMode,
                resolutionPercent: resolutionPercent,
                frameSkipEnabled: frameSkipEnabled,
                preferJIT: preferJIT
            )
        }
        .onChange(of: performanceMode) { _, mode in
            session.updateLivePreset(performanceMode: mode, resolutionPercent: resolutionPercent, frameSkipEnabled: frameSkipEnabled)
        }
        .onChange(of: resolutionPercent) { _, res in
            session.updateLivePreset(performanceMode: performanceMode, resolutionPercent: res, frameSkipEnabled: frameSkipEnabled)
        }
        .onChange(of: frameSkipEnabled) { _, skip in
            session.updateLivePreset(performanceMode: performanceMode, resolutionPercent: resolutionPercent, frameSkipEnabled: skip)
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in syncControllerState() }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in syncControllerState() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            session.setBackground(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            session.setBackground(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)) { notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                session.setAudioInterrupted(true)
            case .ended:
                let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if session.activeTitleID != nil && !AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    openPauseMenu()
                }
                session.setAudioInterrupted(false)
            @unknown default:
                break
            }
        }
        .onDisappear { session.close {} }
        .fileImporter(isPresented: $importingFirmware, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                session.installFirmwareAndResume(
                    from: url,
                    rom: rom,
                    library: library,
                    performanceMode: performanceMode,
                    resolutionPercent: resolutionPercent,
                    frameSkipEnabled: frameSkipEnabled,
                    preferJIT: preferJIT
                ) { message in
                    noticeText = message
                }
            } catch {
                noticeText = error.localizedDescription
            }
        }
        .alert("PlayStation 3", isPresented: Binding(get: { noticeText != nil }, set: { if !$0 { noticeText = nil } })) {
            Button("好") { noticeText = nil }
        } message: {
            Text(noticeText ?? "")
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

    private func shoulder(_ title: String, mask: GCPS3PadButtons, width: CGFloat = 48) -> some View {
        TouchPadButton(title: title) { session.setButton(mask, pressed: $0) }
            .frame(width: width, height: 30)
    }
}
