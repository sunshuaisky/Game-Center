import Metal
import QuartzCore
import SwiftUI
import UIKit
import os.lock

// MARK: - Edge-to-Edge Fullscreen Geometry Reader

private struct SafeAreaInsetsPreferenceKey: PreferenceKey {
    static var defaultValue = EdgeInsets()
    static func reduce(value: inout EdgeInsets, nextValue: () -> EdgeInsets) {
        let next = nextValue()
        if next != EdgeInsets() || value == EdgeInsets() {
            value = next
        }
    }
}

/// Provides the true physical edge-to-edge screen size alongside the real device safe area insets.
/// Prevents black safe-area letterboxing in landscape (Dynamic Island / rounded edges)
/// and portrait (status bar / home indicator) while keeping interactive controls safely inset.
struct FullScreenReader<Content: View>: View {
    @ViewBuilder let content: (_ fullSize: CGSize, _ safeInsets: EdgeInsets) -> Content
    @State private var safeInsets = EdgeInsets()

    var body: some View {
        ZStack {
            GeometryReader { safeProxy in
                Color.clear
                    .preference(key: SafeAreaInsetsPreferenceKey.self, value: safeProxy.safeAreaInsets)
            }
            .ignoresSafeArea(.keyboard)
            .allowsHitTesting(false)

            GeometryReader { fullProxy in
                content(fullProxy.size, safeInsets)
                    .frame(width: fullProxy.size.width, height: fullProxy.size.height)
            }
            .ignoresSafeArea()
        }
        .onPreferenceChange(SafeAreaInsetsPreferenceKey.self) { next in
            if next != safeInsets {
                safeInsets = next
            }
        }
    }
}

/// Crisp tactile press feedback for iOS controls (respects Reduce Motion).
struct PhoneTactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96
    var pressedOpacity: Double = 0.86
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

// MARK: - Dual-Screen Landscape Layout Engine (NDS & 3DS)

enum DualScreenSource: Equatable {
    case none
    case nds
    case threeDS

    var topAspect: CGFloat {
        switch self {
        case .threeDS: 400.0 / 240.0
        default: 256.0 / 192.0
        }
    }

    var bottomAspect: CGFloat {
        switch self {
        case .threeDS: 320.0 / 240.0
        default: 256.0 / 192.0
        }
    }

    func uvRects(for frameSize: CGSize) -> (top: CGRect, bottom: CGRect) {
        switch self {
        case .nds:
            if frameSize.height >= frameSize.width {
                return (
                    top: CGRect(x: 0, y: 0, width: 1, height: 0.5),
                    bottom: CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
                )
            } else {
                return (
                    top: CGRect(x: 0, y: 0, width: 0.5, height: 1),
                    bottom: CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
                )
            }
        case .threeDS:
            if frameSize.width > frameSize.height {
                return (
                    top: CGRect(x: 0, y: 0, width: 400.0 / 720.0, height: 1),
                    bottom: CGRect(x: 400.0 / 720.0, y: 0, width: 320.0 / 720.0, height: 1)
                )
            } else {
                return (
                    top: CGRect(x: 0, y: 0, width: 1, height: 0.5),
                    bottom: CGRect(x: 40.0 / 400.0, y: 0.5, width: 320.0 / 400.0, height: 0.5)
                )
            }
        case .none:
            let full = CGRect(x: 0, y: 0, width: 1, height: 1)
            return (full, full)
        }
    }
}

enum DualScreenLandscapeLayout: String, CaseIterable, Identifiable {
    case centerMain = "center_main"
    case largeMain = "large_main"
    case pip = "pip"
    case sideBySide = "side_by_side"
    case singleScreen = "single_screen"

    static let defaultsKey = "phone.player.dualScreen.landscapeLayout"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .centerMain: "主屏居中"
        case .largeMain: "主大副小"
        case .pip: "画中画"
        case .sideBySide: "左右并排"
        case .singleScreen: "仅主屏"
        }
    }

    var subtitle: String {
        switch self {
        case .centerMain: "主屏居中显示，副屏缩小置于右侧"
        case .largeMain: "主屏靠左满高，副屏紧贴右侧，利用率最高"
        case .pip: "主屏满高居中，副屏悬浮在右下角"
        case .sideBySide: "双屏保持原生比例等高并排"
        case .singleScreen: "主屏满高居中，隐藏副屏（可随时交换）"
        }
    }

    var icon: String {
        switch self {
        case .centerMain: "rectangle.center.inset.filled"
        case .largeMain: "sidebar.right"
        case .pip: "pip.bottomright"
        case .sideBySide: "rectangle.split.2x1"
        case .singleScreen: "rectangle.inset.filled"
        }
    }
}

struct DualScreenQuad {
    let dstRect: CGRect
    let uvRect: CGRect
    let isTouchScreen: Bool
}

enum DualScreenLayoutEngine {
    static func computeRects(
        layout: DualScreenLandscapeLayout,
        primaryAspect: CGFloat,
        secondaryAspect: CGFloat,
        in destination: CGSize
    ) -> (primary: CGRect, secondary: CGRect?) {
        let w = destination.width
        let h = destination.height
        guard w > 1, h > 1, primaryAspect > 0, secondaryAspect > 0 else {
            return (.zero, nil)
        }
        let gap = max(4, min(w, h) * 0.015)
        let edge = max(4, min(w, h) * 0.015)

        switch layout {
        case .centerMain:
            // Optically center the main screen while reserving a generous right-hand column
            // (~31% width) so the secondary screen reaches ~50% height on iPhone landscape
            // without overlapping the main screen or left virtual controls.
            let tightGap = max(4, min(w, h) * 0.010)
            let tightEdge = max(4, min(w, h) * 0.010)
            let leftMargin = w * 0.165
            let rightBudget = w * 0.31
            let maxMainW = max(1, w - leftMargin - rightBudget - tightGap)
            let mainH = min(h, maxMainW / primaryAspect)
            let mainW = mainH * primaryAspect
            let mainX = leftMargin + (maxMainW - mainW) * 0.5
            let mainY = (h - mainH) * 0.5
            let primary = CGRect(x: mainX, y: mainY, width: mainW, height: mainH)

            let availW = max(1, (w - primary.maxX) - tightGap - tightEdge)
            let maxSubH = min(h, mainH * 0.80)
            let subH = min(maxSubH, availW / secondaryAspect)
            let subW = subH * secondaryAspect
            let subX = primary.maxX + tightGap + (availW - subW) * 0.5
            let subY = (h - subH) * 0.5
            let secondary = CGRect(x: subX, y: subY, width: subW, height: subH)
            return (primary, secondary)

        case .largeMain:
            let fullPrimaryW = h * primaryAspect
            let remW = w - fullPrimaryW - gap - edge * 2
            let primary: CGRect
            let secondary: CGRect
            if remW >= w * 0.18 {
                let pH = h
                let pW = fullPrimaryW
                let sH = min(h * 0.72, remW / secondaryAspect)
                let sW = sH * secondaryAspect
                let totalW = pW + gap + sW
                let startX = (w - totalW) * 0.5
                primary = CGRect(x: startX, y: 0, width: pW, height: pH)
                secondary = CGRect(x: startX + pW + gap, y: (h - sH) * 0.5, width: sW, height: sH)
            } else {
                let subRatio: CGFloat = 0.55
                let pH = min(h, (w - gap - edge * 2) / (primaryAspect + subRatio * secondaryAspect))
                let pW = pH * primaryAspect
                let sH = pH * subRatio
                let sW = sH * secondaryAspect
                let totalW = pW + gap + sW
                let startX = (w - totalW) * 0.5
                primary = CGRect(x: startX, y: (h - pH) * 0.5, width: pW, height: pH)
                secondary = CGRect(x: startX + pW + gap, y: (h - sH) * 0.5, width: sW, height: sH)
            }
            return (primary, secondary)

        case .pip:
            let pH = min(h, w / primaryAspect)
            let pW = pH * primaryAspect
            let primary = CGRect(x: (w - pW) * 0.5, y: (h - pH) * 0.5, width: pW, height: pH)

            let targetH = h * 0.36
            let maxSubW = w * 0.30
            let sH = min(targetH, maxSubW / secondaryAspect)
            let sW = sH * secondaryAspect
            let secondary = CGRect(x: w - sW - edge, y: h - sH - edge, width: sW, height: sH)
            return (primary, secondary)

        case .sideBySide:
            let usableW = max(1, w - gap)
            let sharedH = min(h, usableW / (primaryAspect + secondaryAspect))
            let pW = sharedH * primaryAspect
            let sW = sharedH * secondaryAspect
            let totalW = pW + gap + sW
            let startX = (w - totalW) * 0.5
            let startY = (h - sharedH) * 0.5
            let primary = CGRect(x: startX, y: startY, width: pW, height: sharedH)
            let secondary = CGRect(x: startX + pW + gap, y: startY, width: sW, height: sharedH)
            return (primary, secondary)

        case .singleScreen:
            let pH = min(h, w / primaryAspect)
            let pW = pH * primaryAspect
            let primary = CGRect(x: (w - pW) * 0.5, y: (h - pH) * 0.5, width: pW, height: pH)
            return (primary, nil)
        }
    }

    static func computeQuads(
        source: DualScreenSource,
        layout: DualScreenLandscapeLayout,
        swapScreens: Bool,
        frameSize: CGSize,
        in destination: CGSize
    ) -> [DualScreenQuad] {
        let uvs = source.uvRects(for: frameSize)
        let primaryAspect = swapScreens ? source.bottomAspect : source.topAspect
        let secondaryAspect = swapScreens ? source.topAspect : source.bottomAspect
        let primaryUV = swapScreens ? uvs.bottom : uvs.top
        let secondaryUV = swapScreens ? uvs.top : uvs.bottom

        let rects = computeRects(
            layout: layout,
            primaryAspect: primaryAspect,
            secondaryAspect: secondaryAspect,
            in: destination
        )
        var quads: [DualScreenQuad] = [
            DualScreenQuad(dstRect: rects.primary, uvRect: primaryUV, isTouchScreen: swapScreens)
        ]
        if let secondary = rects.secondary {
            quads.append(DualScreenQuad(dstRect: secondary, uvRect: secondaryUV, isTouchScreen: !swapScreens))
        }
        return quads
    }
}

struct DualScreenLandscapeLayoutPicker: View {
    @Binding var layoutRawValue: String
    @Binding var swapScreens: Bool

    private var currentLayout: DualScreenLandscapeLayout {
        DualScreenLandscapeLayout(rawValue: layoutRawValue) ?? .centerMain
    }

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("横屏双屏布局")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.74))
                Spacer()
                Text(currentLayout.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(DualScreenLandscapeLayout.allCases) { option in
                    let selected = option == currentLayout
                    Button {
                        layoutRawValue = option.rawValue
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: option.icon)
                                .font(.system(size: 12, weight: .semibold))
                            Text(option.title)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(selected ? Color(white: 0.06) : .white.opacity(0.86))
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(
                            selected ? Color(white: 0.94) : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(selected ? Color.clear : Color.white.opacity(0.12), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(PhoneTactileButtonStyle(pressedScale: 0.96))
                }
            }

            Text(currentLayout.subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.48))

            Toggle("交换主副屏（下屏为主）", isOn: $swapScreens)
                .font(.system(size: 13, weight: .medium))
                .tint(.white)
                .padding(.top, 2)
        }
    }
}

/// Zero-allocation Metal (`CAMetalLayer` + persistent `MTLTexture`) frame host for Libretro cores.
/// Uploads frames directly from the core worker queue onto the GPU without allocating `Data` or
/// `CGImage` per frame and without blocking the main thread / touch controls.
/// Falls back to a `CALayer` presenter if Metal is unavailable.
final class RetroScreenUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var onPointer: ((CGFloat, CGFloat, Bool) -> Void)?
    private var activeTouch: UITouch?

    private struct QuadUniforms {
        var dstRect: SIMD4<Float>
        var uvRect: SIMD4<Float>
    }

    private var lock = os_unfair_lock()
    private var frameSize: CGSize = .zero
    private var displayAspectRatio: CGFloat = 0
    private var fillDrawable = false
    private var dualScreenSource: DualScreenSource = .none
    private var dualScreenLayout: DualScreenLandscapeLayout = .centerMain
    private var swapDualScreens = false
    private var drawableBounds: CGSize = .zero
    private var lastSmooth = false

    // Metal pipeline state (zero-allocation direct GPU presentation)
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let nearestSampler: MTLSamplerState?
    private let linearSampler: MTLSamplerState?
    private var metalLayer: CAMetalLayer?
    private var textures: [MTLTexture] = []
    private var textureRingIndex = 0
    private var texture: MTLTexture?

    // CALayer fallback when Metal is unavailable
    private let fallbackLayer = CALayer()
    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
    )

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct QuadUniforms {
        float4 dstRect; // left, top, right, bottom in [0, 1] screen space
        float4 uvRect;  // left, top, right, bottom in [0, 1] texture space
    };
    struct VertexOut {
        float4 pos [[position]];
        float2 uv;
    };
    vertex VertexOut gc_retro_vs(uint vid [[vertex_id]], constant QuadUniforms &u [[buffer(0)]]) {
        constexpr float2 corner[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        float2 c = corner[vid];
        float nx = mix(u.dstRect.x, u.dstRect.z, c.x) * 2.0 - 1.0;
        float ny = 1.0 - mix(u.dstRect.y, u.dstRect.w, c.y) * 2.0;
        VertexOut out;
        out.pos = float4(nx, ny, 0.0, 1.0);
        out.uv = float2(mix(u.uvRect.x, u.uvRect.z, c.x), mix(u.uvRect.y, u.uvRect.w, c.y));
        return out;
    }
    fragment float4 gc_retro_fs(VertexOut in [[stage_in]],
                                texture2d<float> tex [[texture(0)]],
                                sampler samp [[sampler(0)]]) {
        return float4(tex.sample(samp, in.uv).rgb, 1.0);
    }
    """

    override init(frame: CGRect) {
        let mtlDevice = MTLCreateSystemDefaultDevice()
        let queue = mtlDevice?.makeCommandQueue()
        var pipeline: MTLRenderPipelineState?
        var nearest: MTLSamplerState?
        var linear: MTLSamplerState?
        if let mtlDevice,
           let library = try? mtlDevice.makeLibrary(source: Self.shaderSource, options: nil),
           let vs = library.makeFunction(name: "gc_retro_vs"),
           let fs = library.makeFunction(name: "gc_retro_fs") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vs
            desc.fragmentFunction = fs
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? mtlDevice.makeRenderPipelineState(descriptor: desc)

            let nDesc = MTLSamplerDescriptor()
            nDesc.minFilter = .linear
            nDesc.magFilter = .nearest
            nDesc.sAddressMode = .clampToEdge
            nDesc.tAddressMode = .clampToEdge
            nearest = mtlDevice.makeSamplerState(descriptor: nDesc)

            let lDesc = MTLSamplerDescriptor()
            lDesc.minFilter = .linear
            lDesc.magFilter = .linear
            lDesc.sAddressMode = .clampToEdge
            lDesc.tAddressMode = .clampToEdge
            linear = mtlDevice.makeSamplerState(descriptor: lDesc)
        }

        self.device = mtlDevice
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.nearestSampler = nearest
        self.linearSampler = linear

        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = false

        if let mtlDevice, pipeline != nil, queue != nil {
            let mLayer = layer as! CAMetalLayer
            mLayer.device = mtlDevice
            mLayer.pixelFormat = .bgra8Unorm
            mLayer.framebufferOnly = true
            mLayer.maximumDrawableCount = 3
            mLayer.presentsWithTransaction = false
            mLayer.isOpaque = true
            mLayer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
            self.metalLayer = mLayer
        } else {
            fallbackLayer.contentsGravity = .resizeAspect
            fallbackLayer.magnificationFilter = .nearest
            fallbackLayer.minificationFilter = .linear
            fallbackLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
            layer.addSublayer(fallbackLayer)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    // The video region itself can be wide even when the player is in portrait.
    func setFillsPlayer(_ fill: Bool) {
        os_unfair_lock_lock(&lock)
        let changed = fillDrawable != fill
        fillDrawable = fill
        let hasTexture = (texture != nil)
        let smooth = lastSmooth
        os_unfair_lock_unlock(&lock)
        if changed {
            fallbackLayer.contentsGravity = fill ? .resize : .resizeAspect
            if hasTexture { presentCurrentTexture(smooth: smooth) }
        }
    }

    func setDualScreenConfig(source: DualScreenSource, layout: DualScreenLandscapeLayout, swap: Bool) {
        os_unfair_lock_lock(&lock)
        let changed = dualScreenSource != source || dualScreenLayout != layout || swapDualScreens != swap
        dualScreenSource = source
        dualScreenLayout = layout
        swapDualScreens = swap
        let hasTexture = (texture != nil)
        let smooth = lastSmooth
        os_unfair_lock_unlock(&lock)
        if changed && hasTexture {
            presentCurrentTexture(smooth: smooth)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Cap Libretro presenter drawable scale at 2x (still ~1700x780 on iPhone landscape)
        // to cut 3x Retina compositor memory bandwidth by ~55% when blitting sub-720p frames.
        let rawScale = window?.screen.scale ?? traitCollection.displayScale
        let scale = min(max(1.0, rawScale), 2.0)
        if let mLayer = metalLayer {
            let w = max(1, (bounds.width * scale).rounded())
            let h = max(1, (bounds.height * scale).rounded())
            let sizeChanged = mLayer.drawableSize.width != w || mLayer.drawableSize.height != h
            mLayer.contentsScale = scale
            if sizeChanged { mLayer.drawableSize = CGSize(width: w, height: h) }
            os_unfair_lock_lock(&lock)
            drawableBounds = CGSize(width: w, height: h)
            let hasTexture = (texture != nil)
            let smooth = lastSmooth
            os_unfair_lock_unlock(&lock)
            if sizeChanged && hasTexture {
                presentCurrentTexture(smooth: smooth)
            }
        } else {
            fallbackLayer.frame = bounds
        }
    }

    /// Thread-safe zero-allocation GPU upload and present from the core worker queue.
    func update(pixels: UnsafeRawPointer, width: Int, height: Int, aspectRatio: CGFloat = 0, smooth: Bool) {
        guard width > 0, height > 0 else { return }
        if let device, metalLayer != nil, pipelineState != nil, commandQueue != nil {
            os_unfair_lock_lock(&lock)
            if textures.count != 3 || textures.first?.width != width || textures.first?.height != height {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: width,
                    height: height,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                textures = (0..<3).compactMap { _ in device.makeTexture(descriptor: desc) }
                textureRingIndex = 0
            }
            if !textures.isEmpty {
                let target = textures[textureRingIndex]
                textureRingIndex = (textureRingIndex + 1) % textures.count
                target.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: pixels,
                    bytesPerRow: width * 4
                )
                texture = target
            }
            frameSize = CGSize(width: width, height: height)
            displayAspectRatio = aspectRatio
            lastSmooth = smooth
            os_unfair_lock_unlock(&lock)
            presentCurrentTexture(smooth: smooth)
            return
        }

        // Fallback CALayer path (only when Metal is unavailable).
        let data = Data(bytes: pixels, count: width * height * 4)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: width * 4, space: Self.rgbColorSpace, bitmapInfo: Self.bitmapInfo,
                  provider: provider, decode: nil, shouldInterpolate: smooth, intent: .defaultIntent
              ) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.update(image: cgImage)
        }
    }

    private func presentCurrentTexture(smooth: Bool) {
        guard let mLayer = metalLayer,
              let queue = commandQueue,
              let pipeline = pipelineState,
              let sampler = smooth ? linearSampler : nearestSampler else { return }

        os_unfair_lock_lock(&lock)
        let tex = texture
        let srcSize = frameSize
        let aspect = displayAspectRatio
        let fill = fillDrawable
        let dualSource = dualScreenSource
        let dualLayout = dualScreenLayout
        let dualSwap = swapDualScreens
        let dstSize = drawableBounds
        os_unfair_lock_unlock(&lock)

        guard let tex, srcSize.width > 0, srcSize.height > 0,
              dstSize.width > 1, dstSize.height > 1 else { return }

        autoreleasepool {
            guard let drawable = mLayer.nextDrawable(),
                  let cmd = queue.makeCommandBuffer() else { return }

            let destination = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            let quads: [DualScreenQuad]
            if dualSource != .none && destination.width > destination.height {
                quads = DualScreenLayoutEngine.computeQuads(
                    source: dualSource,
                    layout: dualLayout,
                    swapScreens: dualSwap,
                    frameSize: srcSize,
                    in: destination
                )
            } else {
                let targetAspect = dualSource == .none ? aspect : 0
                let rect = Self.videoRect(source: srcSize, destination: destination, fill: fill, aspectRatio: targetAspect)
                quads = [DualScreenQuad(dstRect: rect, uvRect: CGRect(x: 0, y: 0, width: 1, height: 1), isTouchScreen: true)]
            }

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            pass.colorAttachments[0].storeAction = .store

            guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            let invW = Float(1.0 / destination.width)
            let invH = Float(1.0 / destination.height)
            for quad in quads where quad.dstRect.width > 0.5 && quad.dstRect.height > 0.5 {
                var uniforms = QuadUniforms(
                    dstRect: SIMD4<Float>(
                        Float(quad.dstRect.minX) * invW,
                        Float(quad.dstRect.minY) * invH,
                        Float(quad.dstRect.maxX) * invW,
                        Float(quad.dstRect.maxY) * invH
                    ),
                    uvRect: SIMD4<Float>(
                        Float(quad.uvRect.minX),
                        Float(quad.uvRect.minY),
                        Float(quad.uvRect.maxX),
                        Float(quad.uvRect.maxY)
                    )
                )
                enc.setVertexBytes(&uniforms, length: MemoryLayout<QuadUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }

    func update(image: CGImage) {
        os_unfair_lock_lock(&lock)
        frameSize = CGSize(width: image.width, height: image.height)
        os_unfair_lock_unlock(&lock)
        fallbackLayer.contents = image
    }

    private static func videoRect(source: CGSize, destination: CGSize, fill: Bool, aspectRatio: CGFloat = 0) -> CGRect {
        if fill { return CGRect(origin: .zero, size: destination) }
        let aspect = (aspectRatio > 0.1 && aspectRatio < 10.0) ? aspectRatio : (source.width / source.height)
        let width: CGFloat
        let height: CGFloat
        if destination.width / destination.height > aspect {
            height = destination.height
            width = height * aspect
        } else {
            width = destination.width
            height = width / aspect
        }
        return CGRect(x: (destination.width - width) / 2, y: (destination.height - height) / 2,
                      width: width, height: height)
    }

    private func report(_ touch: UITouch, pressed: Bool) {
        os_unfair_lock_lock(&lock)
        let size = frameSize
        let aspect = displayAspectRatio
        let fill = fillDrawable
        let dualSource = dualScreenSource
        let dualLayout = dualScreenLayout
        let dualSwap = swapDualScreens
        os_unfair_lock_unlock(&lock)
        guard pressed, size.width > 0, size.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            onPointer?(0, 0, false)
            return
        }
        let point = touch.location(in: self)
        if dualSource != .none && bounds.width > bounds.height {
            let quads = DualScreenLayoutEngine.computeQuads(
                source: dualSource,
                layout: dualLayout,
                swapScreens: dualSwap,
                frameSize: size,
                in: bounds.size
            )
            // Check in reverse draw order so overlapping PiP wins hit-testing.
            for quad in quads.reversed() where quad.isTouchScreen {
                if quad.dstRect.contains(point), quad.dstRect.width > 0, quad.dstRect.height > 0 {
                    let lx = (point.x - quad.dstRect.minX) / quad.dstRect.width
                    let ly = (point.y - quad.dstRect.minY) / quad.dstRect.height
                    let fx = quad.uvRect.minX + lx * quad.uvRect.width
                    let fy = quad.uvRect.minY + ly * quad.uvRect.height
                    onPointer?(fx, fy, true)
                    return
                }
            }
            onPointer?(0, 0, false)
            return
        }
        let targetAspect = dualSource == .none ? aspect : 0
        let rect = Self.videoRect(source: size, destination: bounds.size, fill: fill, aspectRatio: targetAspect)
        let x = (point.x - rect.minX) / rect.width
        let y = (point.y - rect.minY) / rect.height
        onPointer?(x, y, (0...1).contains(x) && (0...1).contains(y))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let touch = touches.first else { return }
        activeTouch = touch
        report(touch, pressed: true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        report(activeTouch, pressed: true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        report(activeTouch, pressed: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        report(activeTouch, pressed: false)
    }
}

struct RetroScreenView: UIViewRepresentable {
    let view: RetroScreenUIView
    let fillsPlayer: Bool
    var dualScreenSource: DualScreenSource = .none
    var dualScreenLayout: DualScreenLandscapeLayout = .centerMain
    var swapDualScreens: Bool = false

    func makeUIView(context: Context) -> RetroScreenUIView { view }
    func updateUIView(_ uiView: RetroScreenUIView, context: Context) {
        uiView.setFillsPlayer(fillsPlayer)
        uiView.setDualScreenConfig(source: dualScreenSource, layout: dualScreenLayout, swap: swapDualScreens)
    }
}

// MARK: - Single Multi-Touch Virtual Button

final class PadButtonUIView: UIView {
    private let label = UILabel()
    private var activeTouches = Set<UITouch>()
    private var isPressedState = false
    var onChange: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = UIColor(white: 0.09, alpha: 0.42)
        layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor
        layer.borderWidth = 1
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)
        label.textColor = UIColor.white.withAlphaComponent(0.95)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.7
        label.isUserInteractionEnabled = false
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        guard label.text != title else { return }
        label.text = title
        accessibilityLabel = title
        accessibilityTraits = .button
        isAccessibilityElement = true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 4, dy: 2)
        layer.cornerRadius = min(16, bounds.height / 2)
    }

    private func setPressed(_ pressed: Bool) {
        guard isPressedState != pressed else { return }
        isPressedState = pressed
        if pressed { TouchPadHaptics.tap() }
        backgroundColor = pressed
            ? UIColor.white.withAlphaComponent(0.38)
            : UIColor(white: 0.09, alpha: 0.42)
        layer.borderColor = UIColor.white.withAlphaComponent(pressed ? 0.65 : 0.24).cgColor
        transform = pressed ? CGAffineTransform(scaleX: 0.93, y: 0.93) : .identity
        onChange?(pressed)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.formUnion(touches)
        setPressed(!activeTouches.isEmpty)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.subtract(touches)
        setPressed(!activeTouches.isEmpty)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.subtract(touches)
        setPressed(!activeTouches.isEmpty)
    }
}

struct TouchPadButton: UIViewRepresentable {
    let title: String
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> PadButtonUIView {
        let view = PadButtonUIView()
        view.configure(title: title, onChange: onChange)
        return view
    }

    func updateUIView(_ uiView: PadButtonUIView, context: Context) {
        uiView.configure(title: title, onChange: onChange)
    }
}

// MARK: - 8-Way Sliding Multi-Touch D-Pad

final class TouchDPadUIView: UIView {
    struct State: Equatable {
        var up = false, down = false, left = false, right = false
    }

    var onChange: ((State) -> Void)?
    private var activeTouches = Set<UITouch>()
    private var current = State()
    private let upCell = UILabel(), downCell = UILabel(), leftCell = UILabel(), rightCell = UILabel()
    private let centerCap = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        for (cell, text) in [(upCell, "▲"), (downCell, "▼"), (leftCell, "◀"), (rightCell, "▶")] {
            cell.text = text
            cell.textColor = UIColor.white.withAlphaComponent(0.92)
            cell.font = .systemFont(ofSize: 13, weight: .bold)
            cell.textAlignment = .center
            cell.backgroundColor = UIColor(white: 0.09, alpha: 0.44)
            cell.layer.cornerRadius = 11
            cell.layer.masksToBounds = true
            cell.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
            cell.layer.borderWidth = 1
            cell.isUserInteractionEnabled = false
            addSubview(cell)
        }
        centerCap.backgroundColor = UIColor(white: 0.09, alpha: 0.32)
        centerCap.layer.cornerRadius = 10
        centerCap.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        centerCap.layer.borderWidth = 1
        centerCap.isUserInteractionEnabled = false
        addSubview(centerCap)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        let cell = side / 3
        let ox = (bounds.width - side) / 2
        let oy = (bounds.height - side) / 2
        upCell.frame = CGRect(x: ox + cell, y: oy, width: cell, height: cell).insetBy(dx: 2, dy: 2)
        downCell.frame = CGRect(x: ox + cell, y: oy + cell * 2, width: cell, height: cell).insetBy(dx: 2, dy: 2)
        leftCell.frame = CGRect(x: ox, y: oy + cell, width: cell, height: cell).insetBy(dx: 2, dy: 2)
        rightCell.frame = CGRect(x: ox + cell * 2, y: oy + cell, width: cell, height: cell).insetBy(dx: 2, dy: 2)
        centerCap.frame = CGRect(x: ox + cell, y: oy + cell, width: cell, height: cell).insetBy(dx: 5, dy: 5)
    }

    private func recompute() {
        var next = State()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let deadzone = min(bounds.width, bounds.height) * 0.12
        for touch in activeTouches {
            let p = touch.location(in: self)
            let dx = p.x - center.x
            let dy = p.y - center.y
            let dist = hypot(dx, dy)
            guard dist >= deadzone else { continue }
            let angle = atan2(dy, dx) * 180 / .pi // -180..180, 0=right, 90=down, -90=up
            if angle >= -67.5 && angle <= 67.5 { next.right = true }
            if angle >= 112.5 || angle <= -112.5 { next.left = true }
            if angle >= 22.5 && angle <= 157.5 { next.down = true }
            if angle <= -22.5 && angle >= -157.5 { next.up = true }
        }
        if next != current {
            let pressedAnyNew = (next.up && !current.up) || (next.down && !current.down)
                || (next.left && !current.left) || (next.right && !current.right)
            if pressedAnyNew { TouchPadHaptics.tap() }
            current = next
            updateHighlights()
            onChange?(next)
        }
    }

    private func updateHighlights() {
        let restBg = UIColor(white: 0.09, alpha: 0.44)
        let activeBg = UIColor.white.withAlphaComponent(0.42)
        let restBorder = UIColor.white.withAlphaComponent(0.22).cgColor
        let activeBorder = UIColor.white.withAlphaComponent(0.68).cgColor
        for (cell, active) in [(upCell, current.up), (downCell, current.down), (leftCell, current.left), (rightCell, current.right)] {
            cell.backgroundColor = active ? activeBg : restBg
            cell.layer.borderColor = active ? activeBorder : restBorder
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.formUnion(touches)
        recompute()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        recompute()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.subtract(touches)
        recompute()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.subtract(touches)
        recompute()
    }
}

struct TouchDPad: UIViewRepresentable {
    let onChange: (TouchDPadUIView.State) -> Void
    func makeUIView(context: Context) -> TouchDPadUIView {
        let view = TouchDPadUIView()
        view.onChange = onChange
        return view
    }
    func updateUIView(_ uiView: TouchDPadUIView, context: Context) {
        uiView.onChange = onChange
    }
}

// MARK: - Multi-Touch Diamond Action Pad (Supports Rolling Thumb & Simultaneous Multi-Button)

final class TouchDiamondPadUIView: UIView {
    struct Labels: Equatable {
        let top: String?
        let left: String?
        let right: String?
        let bottom: String?
    }

    struct State: Equatable {
        var top = false, left = false, right = false, bottom = false
    }

    var onChange: ((State) -> Void)?
    private var labels = Labels(top: nil, left: nil, right: nil, bottom: nil)
    private var activeTouches = Set<UITouch>()
    private var current = State()
    private let topView = UILabel(), leftView = UILabel(), rightView = UILabel(), bottomView = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        for cell in [topView, leftView, rightView, bottomView] {
            cell.textColor = UIColor.white.withAlphaComponent(0.95)
            cell.font = .systemFont(ofSize: 17, weight: .bold)
            cell.textAlignment = .center
            cell.backgroundColor = UIColor(white: 0.09, alpha: 0.46)
            cell.layer.borderColor = UIColor.white.withAlphaComponent(0.26).cgColor
            cell.layer.borderWidth = 1
            cell.layer.masksToBounds = true
            cell.isUserInteractionEnabled = false
            addSubview(cell)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(labels: Labels, onChange: @escaping (State) -> Void) {
        self.onChange = onChange
        guard self.labels != labels else { return }
        self.labels = labels
        topView.text = labels.top; topView.isHidden = labels.top == nil
        leftView.text = labels.left; leftView.isHidden = labels.left == nil
        rightView.text = labels.right; rightView.isHidden = labels.right == nil
        bottomView.text = labels.bottom; bottomView.isHidden = labels.bottom == nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        let ox = (bounds.width - side) / 2
        let oy = (bounds.height - side) / 2
        let twoButtonOnly = labels.top == nil && labels.left == nil && labels.right != nil && labels.bottom != nil
        if twoButtonOnly {
            let d = side * 0.44
            bottomView.frame = CGRect(x: ox + side * 0.06, y: oy + side * 0.46, width: d, height: d)
            rightView.frame = CGRect(x: ox + side * 0.50, y: oy + side * 0.14, width: d, height: d)
            topView.frame = .zero
            leftView.frame = .zero
        } else {
            let d = side * 0.36
            let midX = ox + (side - d) / 2
            let midY = oy + (side - d) / 2
            topView.frame = CGRect(x: midX, y: oy + 2, width: d, height: d)
            bottomView.frame = CGRect(x: midX, y: oy + side - d - 2, width: d, height: d)
            leftView.frame = CGRect(x: ox + 2, y: midY, width: d, height: d)
            rightView.frame = CGRect(x: ox + side - d - 2, y: midY, width: d, height: d)
        }
        for cell in [topView, leftView, rightView, bottomView] {
            cell.layer.cornerRadius = cell.bounds.width / 2
        }
    }

    private func recompute() {
        var next = State()
        let refWidth: CGFloat = !rightView.isHidden && rightView.bounds.width > 1
            ? rightView.bounds.width
            : (!bottomView.isHidden && bottomView.bounds.width > 1 ? bottomView.bounds.width : 44)
        let hitRadius = max(28, refWidth * 0.66)
        let hitRadiusSq = hitRadius * hitRadius
        let fallbackRadiusSq = (hitRadius * 1.45) * (hitRadius * 1.45)

        for touch in activeTouches {
            let p = touch.location(in: self)
            var matchedAny = false
            var nearestDistSq = CGFloat.greatestFiniteMagnitude
            var nearestIndex = -1

            func test(_ view: UILabel, index: Int) -> Bool {
                guard !view.isHidden && view.bounds.width > 1 else { return false }
                let dx = p.x - view.center.x
                let dy = p.y - view.center.y
                let distSq = dx * dx + dy * dy
                if distSq < nearestDistSq {
                    nearestDistSq = distSq
                    nearestIndex = index
                }
                if distSq <= hitRadiusSq {
                    matchedAny = true
                    return true
                }
                return false
            }

            if test(topView, index: 0) { next.top = true }
            if test(leftView, index: 1) { next.left = true }
            if test(rightView, index: 2) { next.right = true }
            if test(bottomView, index: 3) { next.bottom = true }

            if !matchedAny && nearestDistSq <= fallbackRadiusSq {
                switch nearestIndex {
                case 0: next.top = true
                case 1: next.left = true
                case 2: next.right = true
                case 3: next.bottom = true
                default: break
                }
            }
        }
        if next != current {
            let pressedAnyNew = (next.top && !current.top) || (next.left && !current.left)
                || (next.right && !current.right) || (next.bottom && !current.bottom)
            if pressedAnyNew { TouchPadHaptics.tap() }
            current = next
            updateHighlights()
            onChange?(next)
        }
    }

    private func updateHighlights() {
        let restBg = UIColor(white: 0.09, alpha: 0.46)
        let activeBg = UIColor.white.withAlphaComponent(0.44)
        let restBorder = UIColor.white.withAlphaComponent(0.26).cgColor
        let activeBorder = UIColor.white.withAlphaComponent(0.72).cgColor
        for (cell, active) in [(topView, current.top), (leftView, current.left), (rightView, current.right), (bottomView, current.bottom)] {
            cell.backgroundColor = active ? activeBg : restBg
            cell.layer.borderColor = active ? activeBorder : restBorder
            cell.transform = active ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.formUnion(touches)
        recompute()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        recompute()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.subtract(touches)
        recompute()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouches.subtract(touches)
        recompute()
    }
}

struct TouchDiamondPad: UIViewRepresentable {
    let labels: TouchDiamondPadUIView.Labels
    let onChange: (TouchDiamondPadUIView.State) -> Void

    func makeUIView(context: Context) -> TouchDiamondPadUIView {
        let view = TouchDiamondPadUIView()
        view.configure(labels: labels, onChange: onChange)
        return view
    }

    func updateUIView(_ uiView: TouchDiamondPadUIView, context: Context) {
        uiView.configure(labels: labels, onChange: onChange)
    }
}

// MARK: - Multi-Touch Analog Stick

final class TouchAnalogStickUIView: UIView {
    var invertY = false
    var onChange: ((Float, Float) -> Void)?
    private var activeTouch: UITouch?
    private let baseView = UIView()
    private let knobView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        baseView.backgroundColor = UIColor(white: 0.09, alpha: 0.42)
        baseView.layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor
        baseView.layer.borderWidth = 1
        baseView.isUserInteractionEnabled = false
        addSubview(baseView)

        knobView.backgroundColor = UIColor.white.withAlphaComponent(0.42)
        knobView.layer.borderColor = UIColor.white.withAlphaComponent(0.55).cgColor
        knobView.layer.borderWidth = 1
        knobView.layer.shadowColor = UIColor.black.cgColor
        knobView.layer.shadowOpacity = 0.35
        knobView.layer.shadowRadius = 4
        knobView.layer.shadowOffset = CGSize(width: 0, height: 2)
        knobView.isUserInteractionEnabled = false
        addSubview(knobView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        baseView.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        baseView.layer.cornerRadius = side / 2
        let knob = side * 0.40
        knobView.bounds = CGRect(x: 0, y: 0, width: knob, height: knob)
        knobView.layer.cornerRadius = knob / 2
        if activeTouch == nil {
            knobView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
    }

    private func updateStick(for touch: UITouch?) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard let touch else {
            UIView.animate(withDuration: 0.14, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0.4, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.knobView.center = center
                self.knobView.backgroundColor = UIColor.white.withAlphaComponent(0.42)
            }
            onChange?(0, 0)
            return
        }
        let maxRadius = max(16, min(bounds.width, bounds.height) * 0.36)
        let point = touch.location(in: self)
        var dx = point.x - center.x
        var dy = point.y - center.y
        let dist = hypot(dx, dy)
        if dist > maxRadius {
            dx = dx / dist * maxRadius
            dy = dy / dist * maxRadius
        }
        knobView.center = CGPoint(x: center.x + dx, y: center.y + dy)
        knobView.backgroundColor = UIColor.white.withAlphaComponent(0.62)
        let nx = Float(dx / maxRadius)
        let ny = Float((invertY ? -dy : dy) / maxRadius)
        onChange?(nx, ny)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let touch = touches.first else { return }
        activeTouch = touch
        updateStick(for: touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        updateStick(for: activeTouch)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        updateStick(for: nil)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        updateStick(for: nil)
    }
}

struct TouchAnalogStick: UIViewRepresentable {
    var invertY: Bool = false
    let onChange: (Float, Float) -> Void

    func makeUIView(context: Context) -> TouchAnalogStickUIView {
        let view = TouchAnalogStickUIView()
        view.invertY = invertY
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: TouchAnalogStickUIView, context: Context) {
        uiView.invertY = invertY
        uiView.onChange = onChange
    }
}

// MARK: - Shared Haptics & Player HUD Components

@MainActor
enum TouchPadHaptics {
    static let defaultsKey = "phone.player.haptics"
    private static let generator = UIImpactFeedbackGenerator(style: .light)
    private static var cachedEnabled: Bool = {
        if UserDefaults.standard.object(forKey: defaultsKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: defaultsKey)
    }()
    private static let observer: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: UserDefaults.didChangeNotification,
        object: nil,
        queue: .main
    ) { _ in
        MainActor.assumeIsolated {
            if UserDefaults.standard.object(forKey: defaultsKey) == nil {
                cachedEnabled = true
            } else {
                cachedEnabled = UserDefaults.standard.bool(forKey: defaultsKey)
            }
        }
    }

    static var isEnabled: Bool {
        _ = observer
        return cachedEnabled
    }

    static func tap() {
        guard isEnabled else { return }
        generator.impactOccurred(intensity: 0.65)
    }
}

struct PlayerFloatingPill: View {
    let title: String
    let hasController: Bool
    let onPause: () -> Void

    var body: some View {
        Button(action: onPause) {
            HStack(spacing: 7) {
                Image(systemName: "pause.fill")
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                if hasController {
                    Text("·")
                        .foregroundStyle(.white.opacity(0.45))
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(red: 0.28, green: 0.84, blue: 0.50))
                }
            }
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Color.black.opacity(0.42), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        }
        .buttonStyle(PhoneTactileButtonStyle(pressedScale: 0.95))
        .accessibilityLabel("暂停与菜单")
    }
}

struct PlayerPauseOverlay<ExtraContent: View>: View {
    let title: String
    let subtitle: String
    let hasController: Bool
    @Binding var showVirtualPad: Bool
    @Binding var padOpacity: Double
    @Binding var hapticsEnabled: Bool
    let isExiting: Bool
    let onResume: () -> Void
    let onExit: () -> Void
    @ViewBuilder let extraContent: () -> ExtraContent
    @State private var confirmingExit = false
    @State private var scrollContentHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    init(
        title: String,
        subtitle: String = "进度已自动保存",
        hasController: Bool,
        showVirtualPad: Binding<Bool>,
        padOpacity: Binding<Double>,
        hapticsEnabled: Binding<Bool>,
        isExiting: Bool = false,
        onResume: @escaping () -> Void,
        onExit: @escaping () -> Void,
        @ViewBuilder extraContent: @escaping () -> ExtraContent = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.hasController = hasController
        self._showVirtualPad = showVirtualPad
        self._padOpacity = padOpacity
        self._hapticsEnabled = hapticsEnabled
        self.isExiting = isExiting
        self.onResume = onResume
        self.onExit = onExit
        self.extraContent = extraContent
    }

    var body: some View {
        GeometryReader { geometry in
            let verticalMargin: CGFloat = geometry.size.width > geometry.size.height ? 32 : 80
            let availableHeight = max(0, geometry.size.height - verticalMargin)
            let chromeHeight = headerHeight + footerHeight + 64
            let measuredHeight = scrollContentHeight > 0 && headerHeight > 0 && footerHeight > 0
                ? min(availableHeight, chromeHeight + scrollContentHeight)
                : nil
            ZStack {
                Color.black.opacity(0.64)
                    .ignoresSafeArea()
                    .onTapGesture {
                        if !isExiting { onResume() }
                    }

                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title)
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(hasController ? "\(subtitle) · 已连接实体手柄" : subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.58))
                        }
                        Spacer()
                        Button(action: onResume) {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.84))
                                .frame(width: 30, height: 30)
                                .background(Color.white.opacity(0.11), in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.12), lineWidth: 0.75))
                        }
                        .buttonStyle(PhoneTactileButtonStyle(pressedScale: 0.92))
                        .disabled(isExiting)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 12) {
                        Toggle("显示虚拟按键", isOn: $showVirtualPad)
                            .font(.system(size: 13, weight: .medium))
                            .tint(.white)

                        if showVirtualPad {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("按键透明度")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.70))
                                    Spacer()
                                    Text("\(Int(padOpacity * 100))%")
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.84))
                                }
                                Slider(value: $padOpacity, in: 0.25...1.0)
                                    .tint(.white)
                            }
                        }

                        Toggle("按键震动反馈", isOn: $hapticsEnabled)
                            .font(.system(size: 13, weight: .medium))
                            .tint(.white)

                            extraContent()
                        }
                        .padding(14)
                        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.75))
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { height in
                            if height > 0, abs(scrollContentHeight - height) > 0.5 {
                                scrollContentHeight = height
                            }
                        }
                    }
                    .frame(height: scrollContentHeight > 0 && headerHeight > 0 && footerHeight > 0
                           ? min(scrollContentHeight, max(0, availableHeight - chromeHeight))
                           : nil)
                    .scrollBounceBehavior(.basedOnSize)

                    VStack(spacing: 9) {
                        Button(action: onResume) {
                            Text("继续游戏")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color(white: 0.06))
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(Color(white: 0.94), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(PhoneTactileButtonStyle())
                        .disabled(isExiting)

                        Button {
                            confirmingExit = true
                        } label: {
                            Text(isExiting ? "正在退出…" : "退出游戏")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color(red: 1.0, green: 0.52, blue: 0.56))
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.red.opacity(0.28), lineWidth: 0.75))
                        }
                        .buttonStyle(PhoneTactileButtonStyle())
                        .disabled(isExiting)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
                }
                .padding(20)
                .frame(width: min(360, max(0, geometry.size.width - 32)))
                .frame(height: measuredHeight)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .background(Color(white: 0.08).opacity(0.76), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.65), radius: 32, y: 14)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .alert("退出游戏？", isPresented: $confirmingExit) {
            Button("取消", role: .cancel) { }
            Button("退出游戏", role: .destructive, action: onExit)
        } message: {
            Text("当前游戏将结束。")
        }
    }
}
