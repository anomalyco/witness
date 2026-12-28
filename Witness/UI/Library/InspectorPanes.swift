import SwiftUI
import UIKit
import AVFoundation
import CoreGraphics
import simd

// MARK: - 1. Chromeless AVPlayerLayer Host

struct InspectorPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer?

    final class PlayerHostView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }

        var playerLayer: AVPlayerLayer {
            // Guaranteed by `layerClass`.
            layer as! AVPlayerLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            isOpaque = true
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = UIColor.black.cgColor
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    func makeUIView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerHostView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    static func dismantleUIView(_ uiView: PlayerHostView, coordinator: ()) {
        uiView.playerLayer.player = nil
    }
}

// MARK: - 2. Depth Inspector Pane

private enum DepthPalette: String, CaseIterable, Identifiable, Sendable {
    case turbo
    case grey
    case confidence

    var id: String { rawValue }
    var label: String {
        switch self {
        case .turbo: "Turbo"
        case .grey: "Grey"
        case .confidence: "Confidence"
        }
    }
}

private struct DepthRenderKey: Equatable {
    let frameToken: UInt64
    let palette: DepthPalette
    let confidenceOverlay: Bool
}

private struct RenderedDepth: @unchecked Sendable {
    let image: CGImage
    let minM: Float?
    let maxM: Float?
}

private enum DepthImageRenderer {
    /// Accurate 6-term polynomial approximation of Google's Turbo colormap (`raw` in `0...1`).
    static func turbo(_ raw: Float) -> (Float, Float, Float) {
        let x = min(max(raw, 0), 1)

        var r: Float = 59.28637943
        r = r * x - 152.94239396
        r = r * x + 132.13108234
        r = r * x - 42.66032258
        r = r * x + 4.61539260
        r = r * x + 0.13572138

        var g: Float = 2.82956984
        g = g * x + 4.27729857
        g = g * x - 14.18503333
        g = g * x + 4.84296658
        g = g * x + 2.19418839
        g = g * x + 0.09140261

        var b: Float = 27.34824973
        b = b * x - 89.90310912
        b = b * x + 110.36276771
        b = b * x - 60.58204836
        b = b * x + 12.64194608
        b = b * x + 0.10667330

        return (min(max(r, 0), 1), min(max(g, 0), 1), min(max(b, 0), 1))
    }

    /// Maps normalized distance `0` (nearest) ... `1` (farthest) to sRGB `0...1`.
    static func sampleRGB(norm: Float, palette: DepthPalette) -> (Float, Float, Float) {
        let clamped = norm.isFinite ? min(max(norm, 0), 1) : 0
        switch palette {
        case .turbo:
            return turbo(1.0 - clamped)
        case .grey:
            let v = 0.08 + (1.0 - clamped) * 0.92
            return (v, v, v)
        case .confidence:
            return (0.188, 0.820, 0.345)
        }
    }

    static func render(
        frame: DepthFrameData,
        palette: DepthPalette,
        confidenceOverlay: Bool
    ) -> RenderedDepth? {
        guard !Task.isCancelled else { return nil }
        let w = frame.width
        let h = frame.height
        guard w > 0, h > 0 else { return nil }
        let count = w * h
        guard frame.metres.count >= count else { return nil }

        var lo = frame.minM
        var hi = frame.maxM
        var reportedMin: Float? = (lo.isFinite && lo > 0) ? lo : nil
        var reportedMax: Float? = (hi.isFinite && hi > 0) ? hi : nil
        if !lo.isFinite || !hi.isFinite || lo <= 0 || hi <= lo {
            var scanMin = Float.greatestFiniteMagnitude
            var scanMax: Float = 0
            for i in 0..<count {
                let d = frame.metres[i]
                if d.isFinite, d > 0 {
                    if d < scanMin { scanMin = d }
                    if d > scanMax { scanMax = d }
                }
            }
            if scanMin.isFinite, scanMax > scanMin {
                lo = scanMin
                hi = scanMax
                reportedMin = scanMin
                reportedMax = scanMax
            } else if scanMin.isFinite, scanMax > 0 {
                lo = max(0.01, scanMin * 0.9)
                hi = scanMax * 1.1
                reportedMin = scanMin
                reportedMax = scanMax
            } else {
                lo = 0.2
                hi = 5.0
                reportedMin = nil
                reportedMax = nil
            }
        }
        let span = hi - lo
        let invSpan: Float = (span.isFinite && span > 1e-6) ? (1.0 / span) : 0.0

        var bytes = [UInt8](repeating: 0, count: count * 4)
        let hasConf = (frame.confidence?.count ?? 0) >= count

        let completed: Bool = frame.metres.withUnsafeBufferPointer { mBuf in
            bytes.withUnsafeMutableBufferPointer { outBuf in
                if hasConf, let conf = frame.confidence {
                    return conf.withUnsafeBufferPointer { cBuf in
                        fillPixels(
                            metres: mBuf,
                            confidence: cBuf,
                            out: outBuf,
                            width: w,
                            height: h,
                            lo: lo,
                            invSpan: invSpan,
                            palette: palette,
                            confidenceOverlay: confidenceOverlay
                        )
                    }
                } else {
                    return fillPixels(
                        metres: mBuf,
                        confidence: nil,
                        out: outBuf,
                        width: w,
                        height: h,
                        lo: lo,
                        invSpan: invSpan,
                        palette: palette,
                        confidenceOverlay: false
                    )
                }
            }
        }

        guard completed, !Task.isCancelled else { return nil }

        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let cgImage = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            return nil
        }
        return RenderedDepth(image: cgImage, minM: reportedMin, maxM: reportedMax)
    }

    private static func fillPixels(
        metres: UnsafeBufferPointer<Float>,
        confidence: UnsafeBufferPointer<UInt8>?,
        out: UnsafeMutableBufferPointer<UInt8>,
        width: Int,
        height: Int,
        lo: Float,
        invSpan: Float,
        palette: DepthPalette,
        confidenceOverlay: Bool
    ) -> Bool {
        guard let mBase = metres.baseAddress, let oBase = out.baseAddress else { return false }
        let cBase = confidence?.baseAddress

        for y in 0..<height {
            if (y & 63) == 0, Task.isCancelled { return false }
            let rowStart = y * width
            for x in 0..<width {
                let i = rowStart + x
                let o = i * 4
                let d = mBase[i]
                guard d.isFinite, d > 0 else {
                    oBase[o] = 0
                    oBase[o + 1] = 0
                    oBase[o + 2] = 0
                    oBase[o + 3] = 255
                    continue
                }

                if palette == .confidence {
                    if let cBase {
                        switch cBase[i] {
                        case 0:
                            oBase[o] = 255; oBase[o + 1] = 69; oBase[o + 2] = 58
                        case 1:
                            oBase[o] = 255; oBase[o + 1] = 214; oBase[o + 2] = 10
                        default:
                            oBase[o] = 48; oBase[o + 1] = 209; oBase[o + 2] = 88
                        }
                    } else {
                        oBase[o] = 72; oBase[o + 1] = 76; oBase[o + 2] = 84
                    }
                    oBase[o + 3] = 255
                    continue
                }

                let rawNorm = (d - lo) * invSpan
                let norm = rawNorm.isFinite ? rawNorm : 0.5
                var (r, g, b) = sampleRGB(norm: norm, palette: palette)

                if confidenceOverlay, let cBase {
                    let c = cBase[i]
                    if c == 0 {
                        let t: Float = ((x + y) & 3) == 0 ? 0.62 : 0.36
                        r += (1.0 - r) * t
                        g += (0.270588 - g) * t
                        b += (0.227451 - b) * t
                    } else if c == 1 {
                        let t: Float = 0.24
                        r += (1.0 - r) * t
                        g += (0.839216 - g) * t
                        b += (0.039216 - b) * t
                    }
                }

                let sr = r.isFinite ? min(max(r, 0), 1) : 0
                let sg = g.isFinite ? min(max(g, 0), 1) : 0
                let sb = b.isFinite ? min(max(b, 0), 1) : 0
                oBase[o] = UInt8((sr * 255.0).rounded())
                oBase[o + 1] = UInt8((sg * 255.0).rounded())
                oBase[o + 2] = UInt8((sb * 255.0).rounded())
                oBase[o + 3] = 255
            }
        }
        return true
    }
}

struct InspectorDepthPane: View {
    let store: WitnessStore
    let streams: [DepthStreamRef]
    let currentTime: Double
    let duration: Double
    var videos: [VideoStreamRef] = []

    @State private var selectedStreamID: String = ""
    @State private var palette: DepthPalette = .turbo
    @State private var showConfidenceOverlay: Bool = false
    @State private var frame: DepthFrameData?
    @State private var frameToken: UInt64 = 0
    @State private var rendered: RenderedDepth?
    @State private var isLoading: Bool = false
    @State private var loadFailed: Bool = false
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration: UInt64 = 0
    @State private var pendingRequest: (stream: DepthStreamRef, index: Int)?
    @State private var loadedKey: String?
    @State private var probePoint: CGPoint?
    @GestureState private var isDraggingProbe: Bool = false
    @State private var manualFrameIndex: Int = 0

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeStream: DepthStreamRef? {
        if let selected = streams.first(where: { $0.id == selectedStreamID }) {
            return selected
        }
        let isScanRoom: (DepthStreamRef) -> Bool = {
            $0.id == "scan/room_depth" || $0.label == "Room Depth (Scan)"
        }
        return streams.first(where: { isScanRoom($0) && $0.confidenceBinURL != nil })
            ?? streams.first(where: { $0.confidenceBinURL != nil })
            ?? streams.first(where: isScanRoom)
            ?? streams.first
    }

    private var usesManualScrub: Bool {
        guard let stream = activeStream else { return false }
        return duration <= 0.001 && stream.frameCount > 1
    }

    private var targetIndex: Int {
        guard let stream = activeStream, stream.frameCount > 0 else { return 0 }
        if usesManualScrub {
            return min(max(manualFrameIndex, 0), stream.frameCount - 1)
        }
        guard currentTime.isFinite, duration.isFinite else { return 0 }
        let frac = min(max(currentTime / max(duration, 0.001), 0), 1)
        let idx = Int((frac * Double(stream.frameCount - 1)).rounded())
        return min(max(idx, 0), stream.frameCount - 1)
    }

    private var streamBinding: Binding<String> {
        Binding(
            get: { activeStream?.id ?? "" },
            set: { selectedStreamID = $0 }
        )
    }

    private var renderKey: DepthRenderKey {
        DepthRenderKey(
            frameToken: frameToken,
            palette: palette,
            confidenceOverlay: showConfidenceOverlay
        )
    }

    private var hasConfidence: Bool {
        guard let frame, let conf = frame.confidence else { return false }
        return conf.count >= frame.width * frame.height && frame.width > 0
    }

    var body: some View {
        Group {
            if let stream = activeStream {
                VStack(spacing: 0) {
                    controlsBar(stream: stream)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(WT.sheet)

                    Rectangle()
                        .fill(WT.hairlineSoft)
                        .frame(height: WT.hairlineWidth)

                    depthViewport(stream: stream)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(WT.canvas)

                    if usesManualScrub {
                        manualSliderBar(stream: stream)
                    }

                    Rectangle()
                        .fill(WT.hairlineSoft)
                        .frame(height: WT.hairlineWidth)

                    statsStrip(stream: stream)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(WT.sheet)
                }
                .onAppear {
                    requestFrameLoad(stream: stream, index: targetIndex)
                }
                .onChange(of: "\(stream.binURL.path)#\(stream.id)") { _, _ in
                    cancelFrameLoad()
                    probePoint = nil
                    frame = nil
                    rendered = nil
                    frameToken &+= 1
                    loadedKey = nil
                    loadFailed = false
                    manualFrameIndex = 0
                    let nextIndex = usesManualScrub ? 0 : targetIndex
                    requestFrameLoad(stream: stream, index: nextIndex)
                }
                .onChange(of: targetIndex) { _, nextIndex in
                    requestFrameLoad(stream: stream, index: nextIndex)
                }
                .onChange(of: stream.frameCount) { _, _ in
                    requestFrameLoad(stream: stream, index: targetIndex)
                }
                .onDisappear {
                    cancelFrameLoad()
                }
                .task(id: renderKey) {
                    await renderCurrentFrame()
                }
            } else {
                InspectorEmptyState(
                    symbol: "cube.transparent",
                    title: "No Depth Streams",
                    detail: "Record with LiDAR or TrueDepth enabled to inspect per-frame depth."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WT.sheet)
            }
        }
        .tint(WT.ink)
    }

    @ViewBuilder
    private func controlsBar(stream: DepthStreamRef) -> some View {
        let isCompactHeight = verticalSizeClass == .compact
        if isCompactHeight {
            HStack(spacing: 8) {
                if streams.count > 1 {
                    streamPicker(stream: stream)
                        .frame(maxWidth: 260)
                } else {
                    Text(stream.label)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                paletteControls
                    .frame(maxWidth: 340)
            }
        } else {
            VStack(spacing: 6) {
                if streams.count > 1 {
                    streamPicker(stream: stream)
                }
                paletteControls
            }
        }
    }

    @ViewBuilder
    private func streamPicker(stream: DepthStreamRef) -> some View {
        if streams.count <= 3 {
            WitnessSegmentedBar(
                items: streams.map(\.id),
                selection: streamBinding,
                label: { id in streams.first { $0.id == id }?.label ?? id },
                idPrefix: "inspector.depth.stream",
                compact: true
            )
            .frame(minHeight: WT.hitMin)
        } else {
            Menu {
                ForEach(streams) { item in
                    Button {
                        selectedStreamID = item.id
                        WT.hapticSelect()
                    } label: {
                        if item.id == stream.id {
                            Label(item.label, systemImage: "checkmark")
                        } else {
                            Text(item.label)
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(stream.label)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WT.inkSecondary)
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(WT.base, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                }
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
            }
            .tint(WT.ink)
            .accessibilityLabel("Depth stream, \(stream.label)")
            .accessibilityIdentifier("inspector.depth.stream_menu")
        }
    }

    private var paletteControls: some View {
        HStack(spacing: 8) {
            WitnessSegmentedBar(
                items: DepthPalette.allCases,
                selection: $palette,
                label: \.label,
                idPrefix: "inspector.depth.palette",
                compact: true
            )
            .frame(minHeight: WT.hitMin)

            if palette != .confidence, hasConfidence {
                Button {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        showConfidenceOverlay.toggle()
                    }
                    WT.hapticSelect()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(showConfidenceOverlay ? WT.base : WT.warn)
                            .frame(width: 6, height: 6)
                        Text("Conf")
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(showConfidenceOverlay ? WT.base : WT.inkSecondary)
                    .padding(.horizontal, 11)
                    .frame(height: 38)
                    .background(
                        showConfidenceOverlay ? WT.ink : WT.base,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(
                                showConfidenceOverlay ? Color.clear : WT.hairlineSoft,
                                lineWidth: WT.hairlineWidth
                            )
                    }
                    .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Confidence overlay")
                .accessibilityValue(showConfidenceOverlay ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
                .accessibilityIdentifier("inspector.depth.confidence_overlay")
            }
        }
    }

    private func depthViewport(stream: DepthStreamRef) -> some View {
        GeometryReader { geo in
            let rotation = rotationDegrees(for: stream)
            let isQuarterTurn = rotation == 90 || rotation == 270
            let rawW = frame?.width ?? stream.width
            let rawH = frame?.height ?? stream.height
            let w = isQuarterTurn ? rawH : rawW
            let h = isQuarterTurn ? rawW : rawH
            let aspect: CGFloat = (w > 0 && h > 0) ? CGFloat(w) / CGFloat(h) : (isQuarterTurn ? (3.0 / 4.0) : (4.0 / 3.0))
            let fitted = ViewfinderGeometry.fittedRect(in: geo.size, aspect: aspect, fill: false)

            ZStack {
                Color.clear

                if let rendered {
                    Image(decorative: rendered.image, scale: 1.0, orientation: Self.imageOrientation(forClockwiseDegrees: rotation))
                        .interpolation(.none)
                        .resizable()
                        .frame(width: fitted.width, height: fitted.height)
                        .position(x: fitted.midX, y: fitted.midY)
                        .accessibilityLabel("Depth frame \(targetIndex + 1) of \(max(stream.frameCount, 1))")

                    if let probe = probePoint, frame != nil {
                        let px = fitted.minX + probe.x * fitted.width
                        let py = fitted.minY + probe.y * fitted.height
                        DepthCrosshair()
                            .position(x: px, y: py)
                            .allowsHitTesting(false)
                    }
                } else if isLoading {
                    ProgressView()
                        .tint(WT.ink)
                } else if loadFailed || stream.frameCount == 0 {
                    Text("Depth frame unavailable")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WT.inkTertiary)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($isDraggingProbe) { value, state, _ in
                        guard frame != nil, fitted.width > 1, fitted.height > 1 else { return }
                        if !state, ViewfinderGeometry.normalizedPoint(for: value.startLocation, in: fitted) != nil {
                            state = true
                        }
                    }
                    .onChanged { value in
                        guard frame != nil, fitted.width > 1, fitted.height > 1 else { return }
                        guard ViewfinderGeometry.normalizedPoint(for: value.startLocation, in: fitted) != nil else {
                            probePoint = nil
                            return
                        }
                        if let norm = ViewfinderGeometry.normalizedPoint(for: value.location, in: fitted) {
                            probePoint = norm
                        } else {
                            let cx = min(max((value.location.x - fitted.minX) / fitted.width, 0), 1)
                            let cy = min(max((value.location.y - fitted.minY) / fitted.height, 0), 1)
                            probePoint = CGPoint(x: cx, y: cy)
                        }
                    }
            )
            .onChange(of: isDraggingProbe) { _, dragging in
                if dragging {
                    WT.hapticSelect()
                }
            }
            .overlay(alignment: probeReadoutAlignment(in: geo.size, fitted: fitted)) {
                if let probe = probePoint, probe.x.isFinite, probe.y.isFinite, let frame,
                   let sample = frame.depth(atNormalized: Self.unrotateNormalizedPoint(probe, clockwiseDegrees: rotation)) {
                    probeReadout(metres: sample.metres, confidence: sample.confidence)
                        .padding(10)
                } else if palette == .confidence, frame != nil, !hasConfidence {
                    Text("No confidence map in this stream")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(WT.base.opacity(0.88), in: .capsule)
                        .overlay(Capsule().strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth))
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityIdentifier("inspector.depth.canvas")
        }
    }

    private func probeReadoutAlignment(in container: CGSize, fitted: CGRect) -> Alignment {
        guard let probe = probePoint, container.height > 1 else { return .top }
        let py = fitted.minY + probe.y * fitted.height
        return py < container.height * 0.28 ? .bottom : .top
    }

    private func probeReadout(metres: Float, confidence: UInt8?) -> some View {
        let valid = metres.isFinite && metres > 0
        let d = Double(metres)
        let metricText = d >= 100 ? String(format: "%.2f m", d) : String(format: "%.3f m", d)
        let imperialText = Formatters.distance(d, imperial: true)

        return Button {
            probePoint = nil
            WT.hapticLight()
        } label: {
            HStack(spacing: 8) {
                if valid {
                    Text("\(metricText) · \(imperialText)")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(WT.ink)
                } else {
                    Text("Invalid · No return")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                }

                if let confidence {
                    let info = confidenceDisplay(Int(confidence))
                    HStack(spacing: 4) {
                        Circle()
                            .fill(info.color)
                            .frame(width: 6, height: 6)
                        Text(info.label)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(WT.inkSecondary)
                    }
                }

                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WT.inkTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(WT.base.opacity(0.90), in: .capsule)
            .overlay {
                Capsule().strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
            }
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(valid ? "Depth \(metricText), \(imperialText)" : "Invalid depth sample")
        .accessibilityHint("Tap to clear probe")
        .accessibilityIdentifier("inspector.depth.probe_readout")
    }

    private func manualSliderBar(stream: DepthStreamRef) -> some View {
        let maxIdx = Double(max(stream.frameCount - 1, 1))
        let binding = Binding<Double>(
            get: { Double(min(max(manualFrameIndex, 0), stream.frameCount - 1)) },
            set: { if $0.isFinite { manualFrameIndex = Int($0.rounded()) } }
        )
        return HStack(spacing: 10) {
            Slider(value: binding, in: 0...maxIdx, step: 1)
                .tint(WT.ink)
                .accessibilityLabel("Depth frame")
                .accessibilityValue("Frame \(targetIndex + 1) of \(stream.frameCount)")
                .accessibilityIdentifier("inspector.depth.frame_slider")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: WT.hitMin)
        .background(WT.sheet)
    }

    private func statsStrip(stream: DepthStreamRef) -> some View {
        let w = frame?.width ?? stream.width
        let h = frame?.height ?? stream.height
        let minVal = rendered?.minM ?? (frame.flatMap { $0.minM.isFinite && $0.minM > 0 ? $0.minM : nil })
        let maxVal = rendered?.maxM ?? (frame.flatMap { $0.maxM.isFinite && $0.maxM > 0 ? $0.maxM : nil })
        let validText = frame.map { WT.percentString(Double($0.validFraction)) } ?? "—"
        let shownIndex = frame?.index ?? targetIndex
        let frameText = stream.frameCount > 0 ? "Frame \(shownIndex + 1)/\(stream.frameCount)" : "Frame 0/0"
        let formatText = "\(w)×\(h) · \(stream.type)"

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                rangeLegend(minVal: minVal, maxVal: maxVal)
                Text("Valid \(validText)")
                    .foregroundStyle(WT.inkSecondary)
                Spacer(minLength: 8)
                Text(formatText)
                    .foregroundStyle(WT.inkTertiary)
                Text(frameText)
                    .foregroundStyle(WT.ink)
            }
            .font(.system(size: 12, weight: .medium).monospacedDigit())

            VStack(spacing: 4) {
                HStack(spacing: 10) {
                    rangeLegend(minVal: minVal, maxVal: maxVal)
                    Spacer(minLength: 6)
                    Text("Valid \(validText)")
                        .foregroundStyle(WT.inkSecondary)
                }
                HStack(spacing: 10) {
                    Text(formatText)
                        .foregroundStyle(WT.inkTertiary)
                    Spacer(minLength: 6)
                    Text(frameText)
                        .foregroundStyle(WT.ink)
                }
            }
            .font(.system(size: 12, weight: .medium).monospacedDigit())
        }
    }

    @ViewBuilder
    private func rangeLegend(minVal: Float?, maxVal: Float?) -> some View {
        let minText = minVal.map { String(format: "%.2f m", Double($0)) } ?? "—"
        let maxText = maxVal.map { String(format: "%.2f m", Double($0)) } ?? "—"

        if palette == .confidence {
            HStack(spacing: 10) {
                confidenceLegendItem("Low", color: WT.tally)
                confidenceLegendItem("Med", color: WT.warn)
                confidenceLegendItem("High", color: WT.ok)
            }
        } else {
            HStack(spacing: 6) {
                Text(minText)
                    .foregroundStyle(WT.ink)
                DepthScaleBar(palette: palette)
                    .frame(width: 40, height: 5)
                Text(maxText)
                    .foregroundStyle(WT.ink)
            }
        }
    }

    private func confidenceLegendItem(_ label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).foregroundStyle(WT.inkSecondary)
        }
    }

    private func rotationDegrees(for stream: DepthStreamRef) -> Int {
        let id = stream.id.lowercased()
        let matched: VideoStreamRef? = {
            if id.hasPrefix("scan/") || id.contains("scan") {
                return videos.first { $0.id == "scan" }
                    ?? videos.first { $0.id == "back" }
                    ?? videos.first { $0.id == "room" }
            }
            if id.contains("face") {
                return videos.first { $0.id == "face" }
            }
            if id.contains("room") {
                return videos.first { $0.id == "room" }
                    ?? videos.first { $0.id == "back" }
            }
            if id.contains("back") {
                return videos.first { $0.id == "back" }
                    ?? videos.first { $0.id == "room" }
            }
            return videos.first(where: \.isMain) ?? videos.first
        }()
        let raw = matched?.rotation ?? Self.infoRotation(for: stream) ?? 0
        switch ((raw % 360) + 360) % 360 {
        case 90: return 90
        case 180: return 180
        case 270: return 270
        default: return 0
        }
    }

    /// Reads `cameras[role].rotation` from the sibling `info.json` (e.g. `take/info.json`)
    /// when a depth stream was recorded without a matching `.mov` video stream.
    private static func infoRotation(for stream: DepthStreamRef) -> Int? {
        let infoURL = stream.binURL.deletingLastPathComponent().appending(path: "info.json")
        guard let info = SafeJSON.readDictionary(from: infoURL) else { return nil }
        let id = stream.id.lowercased()
        let roles: [String]
        if id.hasPrefix("scan/") || id.contains("scan") {
            roles = ["scan", "back", "room"]
        } else if id.contains("face") {
            roles = ["face"]
        } else if id.contains("room") {
            roles = ["room", "back"]
        } else if id.contains("back") {
            roles = ["back", "room"]
        } else {
            roles = ["back", "room", "face"]
        }
        if let cameras = info["cameras"] as? [String: [String: Any]] {
            for role in roles {
                if let rot = (cameras[role]?["rotation"] as? NSNumber)?.intValue {
                    return rot
                }
            }
        }
        return (info["rotation"] as? NSNumber)?.intValue
    }

    private static func imageOrientation(forClockwiseDegrees deg: Int) -> Image.Orientation {
        switch deg {
        case 90: .right
        case 180: .down
        case 270: .left
        default: .up
        }
    }

    private static func unrotateNormalizedPoint(_ p: CGPoint, clockwiseDegrees deg: Int) -> CGPoint {
        let x = min(max(p.x, 0), 1)
        let y = min(max(p.y, 0), 1)
        switch deg {
        case 90: return CGPoint(x: y, y: 1.0 - x)
        case 180: return CGPoint(x: 1.0 - x, y: 1.0 - y)
        case 270: return CGPoint(x: 1.0 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }

    @MainActor
    private func cancelFrameLoad() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        pendingRequest = nil
        isLoading = false
    }

    @MainActor
    private func requestFrameLoad(stream: DepthStreamRef, index: Int) {
        guard stream.frameCount > 0 else {
            cancelFrameLoad()
            loadedKey = nil
            frame = nil
            rendered = nil
            frameToken &+= 1
            loadFailed = true
            return
        }
        let key = "\(stream.binURL.path)#\(stream.id)_\(index)"
        if loadedKey == key, pendingRequest == nil, loadTask == nil, frame != nil {
            return
        }
        pendingRequest = (stream, index)
        guard loadTask == nil else { return }

        loadGeneration &+= 1
        let gen = loadGeneration
        isLoading = true
        loadTask = Task { @MainActor in
            defer {
                if loadGeneration == gen {
                    loadTask = nil
                    isLoading = false
                }
            }
            while !Task.isCancelled, loadGeneration == gen, let next = pendingRequest {
                pendingRequest = nil
                let nextKey = "\(next.stream.binURL.path)#\(next.stream.id)_\(next.index)"
                if loadedKey == nextKey, frame != nil {
                    continue
                }
                let loaded = await store.backend?.loadDepthFrame(stream: next.stream, index: next.index)
                guard !Task.isCancelled, loadGeneration == gen else { return }
                guard let current = activeStream,
                      current.id == next.stream.id,
                      current.binURL == next.stream.binURL else { continue }
                if let loaded {
                    frame = loaded
                    loadedKey = nextKey
                    loadFailed = false
                    frameToken &+= 1
                } else if frame == nil {
                    loadFailed = true
                }
            }
        }
    }

    @MainActor
    private func renderCurrentFrame() async {
        guard let snapshot = frame else { return }
        let token = frameToken
        let mode = palette
        let overlay = showConfidenceOverlay && mode != .confidence
        let work = Task.detached(priority: .userInitiated) {
            DepthImageRenderer.render(frame: snapshot, palette: mode, confidenceOverlay: overlay)
        }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled, frameToken == token, frame != nil else { return }
        if let result {
            rendered = result
        }
    }
}

private struct DepthCrosshair: View {
    var body: some View {
        Canvas { ctx, size in
            let cx = size.width * 0.5
            let cy = size.height * 0.5
            let gap: CGFloat = 4
            let arm: CGFloat = 11

            var lines = Path()
            lines.move(to: CGPoint(x: cx - arm, y: cy))
            lines.addLine(to: CGPoint(x: cx - gap, y: cy))
            lines.move(to: CGPoint(x: cx + gap, y: cy))
            lines.addLine(to: CGPoint(x: cx + arm, y: cy))
            lines.move(to: CGPoint(x: cx, y: cy - arm))
            lines.addLine(to: CGPoint(x: cx, y: cy - gap))
            lines.move(to: CGPoint(x: cx, y: cy + gap))
            lines.addLine(to: CGPoint(x: cx, y: cy + arm))

            let ring = Path(ellipseIn: CGRect(x: cx - gap, y: cy - gap, width: gap * 2, height: gap * 2))

            ctx.stroke(lines, with: .color(.black.opacity(0.75)), lineWidth: 2.5)
            ctx.stroke(ring, with: .color(.black.opacity(0.75)), lineWidth: 2.2)
            ctx.stroke(lines, with: .color(WT.ink), lineWidth: 1.2)
            ctx.stroke(ring, with: .color(WT.ink), lineWidth: 1.0)
        }
        .frame(width: 26, height: 26)
    }
}

private struct DepthScaleBar: View {
    let palette: DepthPalette

    var body: some View {
        Canvas { ctx, size in
            let steps = 24
            let stepW = size.width / CGFloat(steps)
            for i in 0..<steps {
                let norm = Float(i) / Float(steps - 1)
                let (r, g, b) = DepthImageRenderer.sampleRGB(norm: norm, palette: palette)
                let rect = CGRect(x: CGFloat(i) * stepW, y: 0, width: stepW + 0.5, height: size.height)
                ctx.fill(Path(rect), with: .color(Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: 1)))
            }
        }
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth))
        .accessibilityHidden(true)
    }
}

// MARK: - 3. Audio Inspector Pane

struct InspectorAudioPane: View {
    let store: WitnessStore
    let detail: RecordingDetail

    @State private var selectedTrackID: String = ""
    @State private var showDualFB: Bool = true
    @State private var waveforms: [String: WaveformData] = [:]
    @State private var loadingIDs: Set<String> = []
    @State private var failedIDs: Set<String> = []
    @State private var audioPlayer: AVAudioPlayer?
    @State private var preparedTrackID: String?
    @State private var isPlaying: Bool = false
    @State private var playTime: Double = 0
    @State private var playbackError: String?
    @State private var pollTask: Task<Void, Never>?

    private var isCaptureActive: Bool {
        InspectorPlaybackAudioSession.isCaptureActive(store)
    }
    @State private var selectedIRIndex: Int = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeTrack: AudioTrackRef? {
        detail.audioTracks.first { $0.id == selectedTrackID } ?? detail.audioTracks.first
    }

    private var frontTrack: AudioTrackRef? {
        detail.audioTracks.first { $0.role == "front" }
    }

    private var backTrack: AudioTrackRef? {
        detail.audioTracks.first { $0.role == "back" }
    }

    private var canShowDualFB: Bool {
        guard frontTrack != nil, backTrack != nil, let role = activeTrack?.role else { return false }
        return role == "front" || role == "back"
    }

    private var isDualActive: Bool {
        canShowDualFB && showDualFB
    }

    private var hasAnyAudio: Bool {
        !detail.audioTracks.isEmpty ||
        detail.roomTone != nil ||
        !detail.irSnapshots.isEmpty ||
        !detail.wildTracks.isEmpty
    }

    var body: some View {
        Group {
            if hasAnyAudio {
                ScrollView(.vertical) {
                    VStack(spacing: 16) {
                        if let track = activeTrack {
                            if detail.audioTracks.count > 1 {
                                trackSwitcher(active: track)
                            }
                            waveformSection(track: track)
                        }

                        if detail.audioCorrelation != nil || detail.audioDistinctness != .single {
                            correlationSection
                        }

                        if hasSyncContent {
                            syncSection
                        }

                        if let rt = detail.roomTone {
                            roomToneSection(rt)
                        }

                        if !detail.irSnapshots.isEmpty {
                            impulseResponseSection
                        }

                        if !detail.wildTracks.isEmpty {
                            wildTracksSection
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 28)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                .background(WT.sheet)
                .task(id: "\(detail.bundle.id)_\(activeTrack?.id ?? "")") {
                    await loadNeededWaveforms()
                }
                .onChange(of: activeTrack?.id) { _, _ in
                    stopPlayback(resetTime: true)
                }
                .onChange(of: detail.bundle.id) { _, _ in
                    stopPlayback(resetTime: true)
                    waveforms.removeAll()
                    loadingIDs.removeAll()
                    failedIDs.removeAll()
                    selectedTrackID = ""
                    selectedIRIndex = 0
                }
                .onChange(of: isCaptureActive) { _, capturing in
                    if capturing {
                        stopPlayback(resetTime: false)
                    }
                }
                .onDisappear {
                    stopPlayback(resetTime: false)
                }
            } else {
                InspectorEmptyState(
                    symbol: "waveform.slash",
                    title: "No Audio Recorded",
                    detail: "This bundle contains no audio stems, room tone, or impulse responses."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WT.sheet)
            }
        }
        .tint(WT.ink)
    }

    private func trackSwitcher(active: AudioTrackRef) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(detail.audioTracks) { track in
                    let isSelected = track.id == active.id
                    Button {
                        guard selectedTrackID != track.id else { return }
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            selectedTrackID = track.id
                        }
                        WT.hapticSelect()
                    } label: {
                        HStack(spacing: 5) {
                            Text(track.label)
                                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            if track.clippedSamples > 0 {
                                Circle()
                                    .fill(WT.tally)
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .foregroundStyle(isSelected ? WT.base : WT.inkSecondary)
                        .padding(.horizontal, 13)
                        .frame(height: 36)
                        .background(
                            isSelected ? WT.ink : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        )
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(track.clippedSamples > 0 ? "\(track.label), clipped" : track.label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("inspector.audio.track.\(track.id)")
                }
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .mask(EdgeFadeMask(leading: 8, trailing: 18))
        .frame(height: 44)
        .background(WT.base, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
    }

    private func waveformSection(track: AudioTrackRef) -> some View {
        let wave = waveforms[track.id]
        let frontWave = frontTrack.flatMap { waveforms[$0.id] }
        let backWave = backTrack.flatMap { waveforms[$0.id] }
        let trackDuration = resolvedDuration(for: track, wave: wave)
        let timelineDuration: Double = {
            if isDualActive, let f = frontTrack, let b = backTrack {
                return max(
                    resolvedDuration(for: f, wave: frontWave),
                    resolvedDuration(for: b, wave: backWave),
                    0.001
                )
            }
            return max(trackDuration, 0.001)
        }()

        let sampleRate = (wave?.sampleRate ?? 0) > 0 ? (wave?.sampleRate ?? track.sampleRate) : track.sampleRate
        let channels = (wave?.channels ?? 0) > 0 ? (wave?.channels ?? track.channels) : track.channels
        let formatLine = "\(formatSampleRate(sampleRate)) · \(track.bitDepth)-bit · \(channels) ch"

        let peak = wave?.peakDBFS ?? track.peakDBFS
        let rms = wave?.rmsDBFS ?? track.rmsDBFS
        let lufs = wave?.lufsI ?? track.lufsI
        let clipped = wave?.clippedSamples ?? track.clippedSamples

        return WitnessSection(title: "Waveform") {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.label)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)
                    Text(formatLine)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if canShowDualFB {
                    Button {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            showDualFB.toggle()
                        }
                        WT.hapticSelect()
                    } label: {
                        Text("Dual F/B")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(showDualFB ? WT.base : WT.inkSecondary)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(
                                showDualFB ? WT.ink : WT.base,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(showDualFB ? Color.clear : WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                            }
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityLabel("Dual front and back waveform")
                    .accessibilityValue(showDualFB ? "On" : "Off")
                    .accessibilityAddTraits(.isToggle)
                    .accessibilityIdentifier("inspector.audio.dual_toggle")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)

            WaveformCanvasView(
                lanes: makeWaveformLanes(active: track),
                totalDuration: timelineDuration,
                playTime: playTime,
                onScrub: { newTime in
                    seek(to: newTime, maxDuration: trackDuration)
                }
            )
            .frame(height: isDualActive ? 148 : 104)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .accessibilityIdentifier("inspector.audio.waveform")

            HStack(spacing: 12) {
                Button {
                    togglePlayback(for: track)
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .frame(width: 36, height: 36)
                        .background(WT.ink, in: .circle)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel(isPlaying ? "Pause \(track.label)" : "Play \(track.label)")
                .accessibilityIdentifier("inspector.audio.play_pause")

                Text(Formatters.duration(playTime, showTenths: true))
                    .font(WT.mono(13, weight: .semibold))
                    .foregroundStyle(WT.ink)
                Text("/")
                    .font(WT.mono(12, weight: .regular))
                    .foregroundStyle(WT.inkTertiary)
                Text(Formatters.duration(trackDuration, showTenths: true))
                    .font(WT.mono(13, weight: .regular))
                    .foregroundStyle(WT.inkSecondary)

                Spacer(minLength: 8)

                if let wave, !wave.detectedSyncOffsetsS.isEmpty {
                    HStack(spacing: 4) {
                        Rectangle()
                            .fill(WT.warn)
                            .frame(width: 2, height: 10)
                        Text("\(wave.detectedSyncOffsetsS.count) sync")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                    }
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 14)
            .padding(.bottom, playbackError == nil ? 6 : 2)

            if let playbackError {
                HStack(spacing: 6) {
                    Circle()
                        .fill(WT.warn)
                        .frame(width: 6, height: 6)
                    Text(playbackError)
                        .font(.system(size: 12))
                        .foregroundStyle(WT.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            WitnessDivider(leading: 0)

            HStack(spacing: 0) {
                InspectorMetricCell(
                    label: "Peak",
                    value: peak.map { "\(WT.dbString($0)) dB" } ?? "—"
                )
                InspectorMetricCell(
                    label: "RMS",
                    value: rms.map { "\(WT.dbString($0)) dB" } ?? "—"
                )
                InspectorMetricCell(
                    label: "LUFS-I",
                    value: lufs.map { WT.lufsString($0) } ?? "—"
                )
                InspectorMetricCell(
                    label: "Clipped",
                    value: "\(clipped)",
                    valueColor: clipped > 0 ? WT.tally : WT.ink
                )
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
        }
    }

    private func makeWaveformLanes(active: AudioTrackRef) -> [WaveformLane] {
        if isDualActive, let f = frontTrack, let b = backTrack {
            return [
                WaveformLane(
                    id: f.id,
                    tag: "F · \(f.label)",
                    waveform: waveforms[f.id],
                    duration: resolvedDuration(for: f, wave: waveforms[f.id]),
                    isHighlighted: active.id == f.id,
                    isLoading: loadingIDs.contains(f.id),
                    isFailed: failedIDs.contains(f.id)
                ),
                WaveformLane(
                    id: b.id,
                    tag: "B · \(b.label)",
                    waveform: waveforms[b.id],
                    duration: resolvedDuration(for: b, wave: waveforms[b.id]),
                    isHighlighted: active.id == b.id,
                    isLoading: loadingIDs.contains(b.id),
                    isFailed: failedIDs.contains(b.id)
                ),
            ]
        }
        return [
            WaveformLane(
                id: active.id,
                tag: nil,
                waveform: waveforms[active.id],
                duration: resolvedDuration(for: active, wave: waveforms[active.id]),
                isHighlighted: true,
                isLoading: loadingIDs.contains(active.id),
                isFailed: failedIDs.contains(active.id)
            ),
        ]
    }

    private var correlationSection: some View {
        WitnessSection(title: "Front / Back Separation") {
            AudioCorrelationBar(
                correlation: detail.audioCorrelation ?? 0,
                diffDB: detail.audioDiffDB ?? 0,
                distinctness: detail.audioDistinctness
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if let strategy = detail.audioStrategy, !strategy.isEmpty {
                WitnessDivider()
                WitnessValueRow(title: "Strategy", value: Self.formattedAudioStrategy(strategy), monospaced: false)
            }
        }
    }

    private static func formattedAudioStrategy(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "foa": "FOA · 4-ch"
        case "ports": "Multi-Cam Ports"
        case "stereo": "Stereo"
        case "directional": "Directional"
        case "external": "External"
        case "auto": "Auto"
        default: raw
        }
    }

    private var activeSyncOffsets: [Double] {
        guard let id = activeTrack?.id else { return [] }
        return waveforms[id]?.detectedSyncOffsetsS ?? []
    }

    private var hasSyncContent: Bool {
        !activeSyncOffsets.isEmpty || !detail.slateEvents.isEmpty
    }

    private var syncSection: some View {
        let offsets = activeSyncOffsets
        let frontFirst = frontTrack.flatMap { waveforms[$0.id]?.detectedSyncOffsetsS.first }
        let backFirst = backTrack.flatMap { waveforms[$0.id]?.detectedSyncOffsetsS.first }
        let maxDur = activeTrack.map { resolvedDuration(for: $0, wave: waveforms[$0.id]) } ?? 0

        return WitnessSection(title: "Sync & Slate") {
            ForEach(Array(offsets.enumerated()), id: \.offset) { idx, offset in
                if idx > 0 { WitnessDivider() }
                Button {
                    seek(to: offset, maxDuration: maxDur)
                    WT.hapticLight()
                } label: {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(WT.warn)
                            .frame(width: 6, height: 6)
                        Text(offsets.count == 1 ? "Detected sync chirp" : "Detected chirp \(idx + 1)")
                            .font(.system(size: 14.5))
                            .foregroundStyle(WT.ink)
                        Spacer(minLength: 8)
                        Text(String(format: "%.3f s", offset))
                            .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
                .accessibilityIdentifier("inspector.audio.sync.\(idx)")
            }

            if let f = frontFirst, let b = backFirst {
                if !offsets.isEmpty { WitnessDivider() }
                WitnessValueRow(
                    title: "Front–Back offset",
                    value: String(format: "%+.2f ms", (b - f) * 1000.0)
                )
            }

            ForEach(Array(detail.slateEvents.enumerated()), id: \.element.id) { idx, ev in
                if idx > 0 || !offsets.isEmpty || (frontFirst != nil && backFirst != nil) {
                    WitnessDivider()
                }
                let rel = detail.firstHostTime > 0 ? (ev.tHostScheduled - detail.firstHostTime) : nil
                let avDeltaMs: Double? = {
                    guard let flash = ev.tHostFlashPresented, let peak = ev.tHostAudioPeak else { return nil }
                    return (peak - flash) * 1000.0
                }()
                let valueText: String = {
                    var parts: [String] = []
                    if let rel, rel.isFinite {
                        parts.append(String(format: "%.3f s", rel))
                    }
                    if let avDeltaMs, avDeltaMs.isFinite {
                        parts.append(String(format: "A/V %+.1f ms", avDeltaMs))
                    } else if ev.outputLatencyS > 0 {
                        parts.append(String(format: "lat %.1f ms", ev.outputLatencyS * 1000.0))
                    }
                    return parts.isEmpty ? ev.timecode : parts.joined(separator: " · ")
                }()
                WitnessValueRow(
                    title: formatSlateKind(ev.kind),
                    value: valueText,
                    subtitle: "SC\(ev.scene)-\(ev.shot) T\(ev.take) · \(ev.timecode)"
                )
            }
        }
    }

    private func roomToneSection(_ rt: RoomToneSnapshot) -> some View {
        let dur = rt.elapsedSeconds > 0 ? rt.elapsedSeconds : rt.targetSeconds
        let visibleSpikes = Array(rt.spikes.prefix(12))
        let overflow = max(0, rt.spikes.count - visibleSpikes.count)

        return WitnessSection(title: "Room Tone") {
            RoomToneTraceChart(snapshot: rt, height: 110)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            WitnessDivider(leading: 0)

            HStack(spacing: 0) {
                InspectorMetricCell(label: "Floor", value: "\(WT.dbString(rt.noiseFloorDBFS)) dB")
                InspectorMetricCell(label: "Low", value: "\(WT.dbString(rt.lowBandDB)) dB")
                InspectorMetricCell(label: "Mid", value: "\(WT.dbString(rt.midBandDB)) dB")
                InspectorMetricCell(label: "High", value: "\(WT.dbString(rt.highBandDB)) dB")
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 8)

            WitnessDivider()

            WitnessValueRow(
                title: "Status",
                value: rt.isClean
                    ? "Clean · \(Formatters.duration(dur))"
                    : "\(rt.spikes.count) \(rt.spikes.count == 1 ? "spike" : "spikes") · \(Formatters.duration(dur))",
                valueColor: rt.isClean ? WT.ok : WT.warn
            )

            ForEach(visibleSpikes) { spike in
                WitnessDivider()
                HStack(spacing: 10) {
                    Circle()
                        .fill(WT.warn)
                        .frame(width: 6, height: 6)
                    Text(String(format: "%.2fs", spike.atSeconds))
                        .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(WT.ink)
                    Spacer(minLength: 8)
                    Text("\(WT.dbString(spike.peakDBFS)) dBFS")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                    Text(String(format: "+%.1f dB", Double(spike.deltaAboveFloorDB)))
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(WT.warn)
                        .frame(minWidth: 60, alignment: .trailing)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 38)
            }

            if overflow > 0 {
                WitnessDivider()
                Text("+\(overflow) more spikes")
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(WT.inkTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
    }

    private var impulseResponseSection: some View {
        let safeIndex = min(max(selectedIRIndex, 0), detail.irSnapshots.count - 1)
        let ir = detail.irSnapshots[safeIndex]
        let binding = Binding<Int>(
            get: { safeIndex },
            set: { selectedIRIndex = $0 }
        )

        return WitnessSection(title: "Impulse Response") {
            if detail.irSnapshots.count > 1 {
                WitnessSegmentedBar(
                    items: Array(detail.irSnapshots.indices),
                    selection: binding,
                    label: { idx in "IR \(idx + 1) · \(detail.irSnapshots[idx].method.rawValue.capitalized)" },
                    idPrefix: "inspector.audio.ir_picker",
                    scrollable: detail.irSnapshots.count > 3,
                    compact: true
                )
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }

            SchroederDecayChart(snapshot: ir, height: 130)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            WitnessDivider(leading: 0)

            HStack(spacing: 0) {
                InspectorMetricCell(label: "EDT", value: formatRT(ir.edtSeconds))
                InspectorMetricCell(label: "T20", value: formatRT(ir.t20Seconds))
                InspectorMetricCell(label: "T30", value: formatRT(ir.t30Seconds))
                InspectorMetricCell(label: "RT60", value: formatRT(ir.rt60Seconds))
                InspectorMetricCell(
                    label: "SNR",
                    value: ir.snrDB.isFinite ? String(format: "%.0f dB", Double(ir.snrDB)) : "—"
                )
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 6)

            if !ir.octaveRT60.isEmpty {
                WitnessDivider(leading: 0)
                OctaveRT60Bars(octaveRT60: ir.octaveRT60, height: 92)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }

            if !ir.qualityNote.isEmpty {
                WitnessDivider()
                Text(ir.qualityNote)
                    .font(.system(size: 13))
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
    }

    private var wildTracksSection: some View {
        WitnessSection(title: "Wild Tracks") {
            ForEach(Array(detail.wildTracks.enumerated()), id: \.element.id) { idx, wild in
                if idx > 0 { WitnessDivider() }
                let matching = detail.audioTracks.first { $0.url.lastPathComponent == wild.filename }
                let subtitle = wild.note.isEmpty ? wild.filename : wild.note
                let stats = "\(WT.dbString(wild.peakDBFS)) dB · \(WT.lufsString(wild.lufsI)) LUFS"

                Group {
                    if let matching {
                        Button {
                            selectedTrackID = matching.id
                            WT.hapticSelect()
                        } label: {
                            wildRowContent(wild: wild, subtitle: subtitle, stats: stats, selectable: true)
                        }
                        .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
                        .accessibilityIdentifier("inspector.audio.wild.\(idx)")
                    } else {
                        wildRowContent(wild: wild, subtitle: subtitle, stats: stats, selectable: false)
                    }
                }
            }
        }
    }

    private func wildRowContent(wild: WildTrackInfo, subtitle: String, stats: String, selectable: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(wild.tag.isEmpty ? "Wild Track" : wild.tag)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(WT.inkTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(Formatters.duration(wild.durationSeconds, showTenths: true))
                    .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.ink)
                Text(stats)
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
            }
            if selectable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WT.inkTertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: WT.rowHeight)
        .contentShape(Rectangle())
    }

    private func resolvedDuration(for track: AudioTrackRef, wave: WaveformData?) -> Double {
        if preparedTrackID == track.id, let player = audioPlayer, player.duration > 0 {
            return player.duration
        }
        if let wave, wave.durationSeconds > 0 { return wave.durationSeconds }
        return max(0, track.durationSeconds)
    }

    @MainActor
    private func loadNeededWaveforms() async {
        var queue: [AudioTrackRef] = []
        if let active = activeTrack { queue.append(active) }
        if let f = frontTrack, let b = backTrack {
            if !queue.contains(where: { $0.id == f.id }) { queue.append(f) }
            if !queue.contains(where: { $0.id == b.id }) { queue.append(b) }
        }
        for track in queue {
            guard !Task.isCancelled else { return }
            guard waveforms[track.id] == nil, !loadingIDs.contains(track.id), !failedIDs.contains(track.id) else {
                continue
            }
            loadingIDs.insert(track.id)
            let data = await store.backend?.loadWaveform(track: track, buckets: 240)
            guard !Task.isCancelled else {
                loadingIDs.remove(track.id)
                return
            }
            loadingIDs.remove(track.id)
            if let data {
                waveforms[track.id] = data
            } else {
                failedIDs.insert(track.id)
            }
        }
    }

    @MainActor
    private func togglePlayback(for track: AudioTrackRef) {
        WT.hapticLight()
        if isPlaying {
            audioPlayer?.pause()
            isPlaying = false
            pollTask?.cancel()
            pollTask = nil
            restoreAudioSessionIfNeeded()
            return
        }

        guard !isCaptureActive else {
            playbackError = "Stop recording before playing back audio."
            return
        }

        playbackError = nil
        if preparedTrackID != track.id || audioPlayer == nil {
            guard FileManager.default.fileExists(atPath: track.url.path) else {
                playbackError = "Audio file is missing from this bundle."
                return
            }
            guard InspectorPlaybackAudioSession.activate(owner: "audioPane", store: store) else {
                playbackError = "Stop recording before playing back audio."
                return
            }

            do {
                let player = try AVAudioPlayer(contentsOf: track.url)
                guard player.prepareToPlay() else {
                    playbackError = unplayableMessage(for: track)
                    restoreAudioSessionIfNeeded()
                    return
                }
                audioPlayer = player
                preparedTrackID = track.id
            } catch {
                playbackError = unplayableMessage(for: track)
                restoreAudioSessionIfNeeded()
                return
            }
        }

        guard let player = audioPlayer else { return }
        guard InspectorPlaybackAudioSession.activate(owner: "audioPane", store: store) else {
            playbackError = "Stop recording before playing back audio."
            return
        }
        if player.duration > 0 {
            if playTime >= player.duration - 0.05 {
                playTime = 0
            }
            player.currentTime = min(max(playTime, 0), max(0, player.duration - 0.01))
        }
        guard player.play() else {
            playbackError = unplayableMessage(for: track)
            audioPlayer = nil
            preparedTrackID = nil
            isPlaying = false
            restoreAudioSessionIfNeeded()
            return
        }

        isPlaying = true
        pollTask?.cancel()
        pollTask = Task { @MainActor in
            while !Task.isCancelled {
                guard let current = audioPlayer else {
                    isPlaying = false
                    restoreAudioSessionIfNeeded()
                    break
                }
                if current.isPlaying {
                    playTime = current.currentTime
                } else {
                    isPlaying = false
                    playTime = current.currentTime < 0.05 ? 0 : current.currentTime
                    restoreAudioSessionIfNeeded()
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    @MainActor
    private func seek(to seconds: Double, maxDuration: Double) {
        let clamped = min(max(seconds, 0), max(maxDuration, 0))
        playTime = clamped
        if let player = audioPlayer, player.duration > 0 {
            player.currentTime = min(clamped, max(0, player.duration - 0.01))
        }
    }

    @MainActor
    private func stopPlayback(resetTime: Bool) {
        pollTask?.cancel()
        pollTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        preparedTrackID = nil
        isPlaying = false
        playbackError = nil
        if resetTime {
            playTime = 0
        }
        restoreAudioSessionIfNeeded()
    }

    @MainActor
    private func restoreAudioSessionIfNeeded() {
        InspectorPlaybackAudioSession.deactivate(owner: "audioPane", store: store)
    }

    private func unplayableMessage(for track: AudioTrackRef) -> String {
        let ext = track.url.pathExtension.uppercased()
        if track.channels > 2 {
            return "Cannot preview \(track.channels)-channel \(ext.isEmpty ? "audio" : ext) inline. Export stems to audition."
        }
        return "This audio file cannot be played directly."
    }

    private func formatSampleRate(_ hz: Double) -> String {
        guard hz > 0, hz.isFinite else { return "—" }
        let khz = hz / 1000.0
        return abs(khz - khz.rounded()) < 0.01 ? "\(Int(khz.rounded())) kHz" : String(format: "%.1f kHz", khz)
    }

    private func formatRT(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "—" }
        return String(format: "%.2fs", seconds)
    }

    private func formatSlateKind(_ raw: String) -> String {
        switch raw {
        case "head_clap": "Head clap"
        case "tail_clap": "Tail clap"
        case "chirp": "Sync chirp"
        case "pop": "1 kHz pop"
        default: sentenceCaseSnake(raw)
        }
    }
}

private struct WaveformLane: Identifiable {
    let id: String
    let tag: String?
    let waveform: WaveformData?
    let duration: Double
    let isHighlighted: Bool
    let isLoading: Bool
    let isFailed: Bool
}

private struct WaveformCanvasView: View {
    let lanes: [WaveformLane]
    let totalDuration: Double
    let playTime: Double
    let onScrub: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let safeTotal = max(totalDuration, 0.001)
            let progress = min(max(playTime / safeTotal, 0), 1)

            ZStack {
                Canvas { ctx, size in
                    guard size.width > 1, size.height > 1, !lanes.isEmpty else { return }
                    let laneH = size.height / CGFloat(lanes.count)

                    // Subtle played-region wash.
                    let headX = CGFloat(progress) * size.width
                    if headX > 0.5 {
                        ctx.fill(
                            Path(CGRect(x: 0, y: 0, width: headX, height: size.height)),
                            with: .color(WT.ink.opacity(0.05))
                        )
                    }

                    for (laneIdx, lane) in lanes.enumerated() {
                        let top = CGFloat(laneIdx) * laneH
                        let midY = top + laneH * 0.5
                        let padY: CGFloat = lane.tag != nil ? 12 : 6
                        let halfAmp = max(4, laneH * 0.5 - padY)

                        // Zero-crossing hairline.
                        var zero = Path()
                        zero.move(to: CGPoint(x: 0, y: midY))
                        zero.addLine(to: CGPoint(x: size.width, y: midY))
                        ctx.stroke(zero, with: .color(WT.hairlineSoft), lineWidth: 0.5)

                        if laneIdx > 0 {
                            var sep = Path()
                            sep.move(to: CGPoint(x: 0, y: top))
                            sep.addLine(to: CGPoint(x: size.width, y: top))
                            ctx.stroke(sep, with: .color(WT.hairline), lineWidth: 0.5)
                        }

                        if let wave = lane.waveform, !wave.peaks.isEmpty {
                            let ratio = lane.duration > 0 ? min(max(lane.duration / safeTotal, 0.01), 1.0) : 1.0
                            let activeW = size.width * CGFloat(ratio)
                            let n = wave.peaks.count
                            let step = activeW / CGFloat(n)
                            let barW = max(1.0, step * 0.72)

                            var peakPath = Path()
                            var rmsPath = Path()
                            for i in 0..<n {
                                let rawP = wave.peaks[i]
                                let p = rawP.isFinite ? min(max(abs(CGFloat(rawP)), 0), 1) : 0
                                let rawR = i < wave.rms.count ? wave.rms[i] : 0
                                let r = rawR.isFinite ? min(max(abs(CGFloat(rawR)), 0), p) : 0
                                let x = CGFloat(i) * step + (step - barW) * 0.5
                                let ph = max(0.75, p * halfAmp)
                                peakPath.addRect(CGRect(x: x, y: midY - ph, width: barW, height: ph * 2))
                                if r > 0.002 {
                                    let rh = max(0.75, r * halfAmp)
                                    rmsPath.addRect(CGRect(x: x, y: midY - rh, width: barW, height: rh * 2))
                                }
                            }

                            let peakAlpha = lane.isHighlighted ? 0.45 : 0.24
                            let rmsAlpha = lane.isHighlighted ? 0.92 : 0.52
                            ctx.fill(peakPath, with: .color(WT.ink.opacity(peakAlpha)))
                            ctx.fill(rmsPath, with: .color(WT.ink.opacity(rmsAlpha)))

                            // Detected sync-offset ticks.
                            if !wave.detectedSyncOffsetsS.isEmpty {
                                var ticks = Path()
                                var caps = Path()
                                for offset in wave.detectedSyncOffsetsS where offset.isFinite && offset >= 0 && offset <= safeTotal {
                                    let tx = CGFloat(offset / safeTotal) * size.width
                                    ticks.move(to: CGPoint(x: tx, y: top + 1))
                                    ticks.addLine(to: CGPoint(x: tx, y: top + laneH - 1))
                                    caps.addRect(CGRect(x: tx - 2, y: top + 1, width: 4, height: 3))
                                }
                                ctx.stroke(ticks, with: .color(WT.warn), lineWidth: 1.0)
                                ctx.fill(caps, with: .color(WT.warn))
                            }
                        } else if lane.isFailed {
                            let msg = Text("Waveform unavailable")
                                .font(.system(size: 11))
                                .foregroundStyle(WT.inkTertiary)
                            ctx.draw(msg, at: CGPoint(x: size.width * 0.5, y: midY), anchor: .center)
                        }

                        if let tag = lane.tag {
                            let label = Text(tag)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(lane.isHighlighted ? WT.ink : WT.inkTertiary)
                            ctx.draw(label, at: CGPoint(x: 6, y: top + 8), anchor: .leading)
                        }
                    }

                    // 1.5 pt playhead line.
                    let clampedX = min(max(headX, 0.75), size.width - 0.75)
                    var head = Path()
                    head.move(to: CGPoint(x: clampedX, y: 0))
                    head.addLine(to: CGPoint(x: clampedX, y: size.height))
                    ctx.stroke(head, with: .color(WT.ink), lineWidth: 1.5)
                }

                if lanes.allSatisfy({ $0.waveform == nil }) && lanes.contains(where: \.isLoading) {
                    ProgressView()
                        .tint(WT.ink)
                        .controlSize(.small)
                }
            }
            .background(WT.base, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
            }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(coordinateSpace: .local)
                    .onEnded { value in
                        guard geo.size.width > 1 else { return }
                        let frac = min(max(Double(value.location.x / geo.size.width), 0), 1)
                        onScrub(frac * safeTotal)
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .local)
                    .onChanged { value in
                        guard geo.size.width > 1,
                              abs(value.translation.width) > abs(value.translation.height) else { return }
                        let frac = min(max(Double(value.location.x / geo.size.width), 0), 1)
                        onScrub(frac * safeTotal)
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Audio waveform")
            .accessibilityValue("\(Formatters.duration(playTime, showTenths: true)) of \(Formatters.duration(safeTotal, showTenths: true))")
            .accessibilityAdjustableAction { direction in
                let step = max(0.5, safeTotal * 0.05)
                switch direction {
                case .increment: onScrub(min(safeTotal, playTime + step))
                case .decrement: onScrub(max(0, playTime - step))
                @unknown default: break
                }
            }
        }
    }
}

/// Coordinates `AVAudioSession` `.playback` switching across Inspector video and audio panes
/// without clobbering active captures or a capture session already restored by `resumeFromModal()`.
@MainActor
enum InspectorPlaybackAudioSession {
    private struct Saved: @unchecked Sendable {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
        let preferredInput: AVAudioSessionPortDescription?
    }

    private static let audioQueue = DispatchQueue(label: "anomaly.witness.inspector.audio", qos: .userInitiated)
    nonisolated(unsafe) private static var saved: Saved?
    nonisolated(unsafe) private static var isPlaybackActive = false
    private static var activeOwners: Set<String> = []

    static func isCaptureActive(_ store: WitnessStore) -> Bool {
        store.phase.isActivelyRecording
            || store.roomTone.phase == .countdown
            || store.roomTone.phase == .recording
            || store.isRecordingWildTrack
            || store.irSnapshot.phase == .armed
            || store.irSnapshot.phase == .capturing
            || store.irSnapshot.phase == .analyzing
    }

    @discardableResult
    static func activate(owner: String, store: WitnessStore?) -> Bool {
        if let store, isCaptureActive(store) { return false }
        activeOwners.insert(owner)
        // Defer AVAudioSession IPC off @MainActor and skip if a capture session is still tearing down.
        let canSwitchNow = store.map { $0.sessionOwner == SessionOwner.none } ?? true
        guard canSwitchNow else { return true }
        audioQueue.async {
            let session = AVAudioSession.sharedInstance()
            if saved == nil, session.category != .playback {
                // Never restore FOA's private AVAudioSessionModeSpatialCapture after playback;
                // AVCaptureSession re-enters it automatically on resume.
                let safeMode: AVAudioSession.Mode = (session.mode.rawValue == "AVAudioSessionModeSpatialCapture")
                    ? .videoRecording
                    : session.mode
                saved = Saved(
                    category: session.category,
                    mode: safeMode,
                    options: session.categoryOptions,
                    preferredInput: session.preferredInput
                )
            }
            let needsCat = session.category != .playback || session.mode != .default
            if needsCat {
                try? session.setCategory(.playback, mode: .default, options: [])
            }
            if needsCat || !isPlaybackActive {
                try? session.setActive(true)
                isPlaybackActive = true
            }
        }
        return true
    }

    /// Releases an owner without flipping back to `.playAndRecord` on every pause;
    /// `restoreIfNeeded(store:)` restores when the Inspector sheet dismisses.
    static func deactivate(owner: String, store: WitnessStore?) {
        _ = store
        activeOwners.remove(owner)
    }

    static func restoreIfNeeded(store: WitnessStore?) {
        activeOwners.removeAll()
        if let store, isCaptureActive(store) || store.sessionOwner != .none {
            audioQueue.async {
                saved = nil
                isPlaybackActive = false
            }
            return
        }
        audioQueue.async {
            isPlaybackActive = false
            guard let previous = saved else { return }
            saved = nil
            let session = AVAudioSession.sharedInstance()
            // If resumeFromModal() already reapplied the capture audio session, do not overwrite it.
            guard session.category == .playback else { return }
            try? session.setCategory(previous.category, mode: previous.mode, options: previous.options)
            if let input = previous.preferredInput {
                try? session.setPreferredInput(input)
            }
        }
    }
}

// MARK: - 4. Data & Metadata Inspector Pane

struct InspectorDataPane: View {
    let store: WitnessStore
    let detail: RecordingDetail
    let onJumpToTime: (Double) -> Void
    let onAppend: (CaptureMode, String?) -> Void
    let onDeleted: () -> Void

    @State private var localManifest: ManifestReport?
    @State private var isManifestBusy: Bool = false
    @State private var notesDraft: String
    @State private var slateDraft: SlateMetadata
    @State private var takeText: String
    @State private var savedNotes: String
    @State private var savedSlate: SlateMetadata?
    @State private var isSavingNotes: Bool = false
    @State private var isDeleting: Bool = false
    @FocusState private var focusedField: NoteField?

    private enum NoteField: Hashable {
        case roll, scene, shot, take, notes
    }

    init(
        store: WitnessStore,
        detail: RecordingDetail,
        onJumpToTime: @escaping (Double) -> Void,
        onAppend: @escaping (CaptureMode, String?) -> Void,
        onDeleted: @escaping () -> Void
    ) {
        self.store = store
        self.detail = detail
        self.onJumpToTime = onJumpToTime
        self.onAppend = onAppend
        self.onDeleted = onDeleted
        let initialSlate = detail.slate ?? SlateMetadata()
        _notesDraft = State(initialValue: detail.bundle.notes)
        _slateDraft = State(initialValue: initialSlate)
        _takeText = State(initialValue: String(initialSlate.take))
        _savedNotes = State(initialValue: detail.bundle.notes)
        _savedSlate = State(initialValue: detail.slate)
    }

    private var currentManifest: ManifestReport {
        store.manifestProgress[detail.bundle.id] ?? localManifest ?? detail.manifest
    }

    private var slateFieldsEdited: Bool {
        let base = savedSlate ?? SlateMetadata()
        let parsedTake = Int(takeText.trimmingCharacters(in: .whitespaces)) ?? slateDraft.take
        return slateDraft.roll != base.roll ||
            slateDraft.scene != base.scene ||
            slateDraft.shot != base.shot ||
            parsedTake != base.take
    }

    private var hasUnsavedChanges: Bool {
        notesDraft != savedNotes || slateFieldsEdited
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 16) {
                healthSection

                if !detail.streamStats.isEmpty {
                    streamsSection
                }

                if let cs = detail.clockSync {
                    clockSyncSection(cs)
                }

                if !detail.cameraMetadata.isEmpty || !detail.calibrations.isEmpty {
                    camerasAndLensesSection
                }

                if let ac = detail.acam, !ac.body.isEmpty || !ac.lensModel.isEmpty || !ac.notes.isEmpty {
                    acamSection(ac)
                }

                if let fl = detail.flicker, fl.detectedHz != nil || fl.mainsHz != nil {
                    flickerSection(fl)
                }

                if let sun = detail.sun {
                    sunSection(sun)
                }

                if !detail.surveyPoints.isEmpty || detail.cameraHeightM != nil {
                    surveySection
                }

                manifestSection
                notesAndSlateSection
                appendSection
                bundleInfoSection

                InPlaceConfirmButton(
                    title: "Delete Recording",
                    confirmTitle: "Delete",
                    prompt: "Permanently remove \(detail.bundle.slateCode ?? detail.bundle.name) and all its streams?",
                    accessibilityID: "inspector.delete"
                ) {
                    guard !isDeleting else { return }
                    isDeleting = true
                    Task { @MainActor in
                        await store.backend?.deleteRecording(detail.bundle)
                        onDeleted()
                    }
                }
                .disabled(isDeleting)
                .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 32)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .scrollDismissesKeyboard(.interactively)
        .background(WT.sheet)
        .tint(WT.ink)
        .onChange(of: detail.bundle.id) { _, _ in
            let initial = detail.slate ?? SlateMetadata()
            notesDraft = detail.bundle.notes
            slateDraft = initial
            takeText = String(initial.take)
            savedNotes = detail.bundle.notes
            savedSlate = detail.slate
            localManifest = nil
            isManifestBusy = false
            isSavingNotes = false
            isDeleting = false
            focusedField = nil
        }
    }

    // MARK: Health

    private var healthSection: some View {
        WitnessSection(title: "Health") {
            HStack(spacing: 10) {
                HealthBadge(grade: detail.health.grade)
                Text(detail.health.summary)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: WT.rowHeight)

            if let verdict = detail.verdict {
                WitnessDivider()
                verdictRow(verdict)
            }

            ForEach(Array(detail.health.issues.enumerated()), id: \.offset) { idx, issue in
                WitnessDivider()
                issueRow(issue, index: idx)
            }
        }
    }

    @ViewBuilder
    private func verdictRow(_ v: Verdict) -> some View {
        let gradeColor: Color = {
            switch v.grade {
            case .good: WT.ok
            case .ok: WT.warn
            case .hard: WT.caution
            }
        }()
        let content = VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Trackability")
                    .font(.system(size: 14.5))
                    .foregroundStyle(WT.ink)
                Spacer(minLength: 8)
                Text(v.grade.rawValue)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(gradeColor)
                if let at = v.atSeconds {
                    Text(Formatters.duration(at, showTenths: true))
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(WT.inkTertiary)
                }
            }
            if let why = v.why, !why.isEmpty {
                Text(why)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 0) {
                InspectorMetricCell(
                    label: "Smear",
                    value: "\(formatCompact(v.smearUsual))/\(formatCompact(v.smearWorst))",
                    alignment: .leading
                )
                InspectorMetricCell(
                    label: "Dark",
                    value: WT.percentString(v.darkShare),
                    alignment: .leading
                )
                InspectorMetricCell(
                    label: "Lost",
                    value: WT.percentString(v.lostShare),
                    alignment: .leading
                )
                InspectorMetricCell(
                    label: "LiDAR",
                    value: v.laserReach.map { WT.percentString($0) } ?? "—",
                    alignment: .leading
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())

        if let at = v.atSeconds {
            Button {
                WT.hapticLight()
                onJumpToTime(at)
            } label: {
                content
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
            .accessibilityIdentifier("inspector.health.verdict")
        } else {
            content
        }
    }

    @ViewBuilder
    private func issueRow(_ issue: HealthIssue, index: Int) -> some View {
        let dotColor: Color = {
            switch issue.severity {
            case .info: WT.inkSecondary
            case .warn: WT.warn
            case .error: WT.tally
            }
        }()
        let row = HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(issue.title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WT.ink)
                    if let stream = issue.stream, !stream.isEmpty {
                        Text(stream)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(WT.inkTertiary)
                    }
                }
                if !issue.detail.isEmpty {
                    Text(issue.detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WT.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let at = issue.atSeconds {
                HStack(spacing: 4) {
                    Text(Formatters.duration(at, showTenths: true))
                        .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(WT.inkTertiary)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: WT.rowHeight)
        .contentShape(Rectangle())

        if let at = issue.atSeconds {
            Button {
                WT.hapticLight()
                onJumpToTime(at)
            } label: {
                row
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
            .accessibilityHint("Jump to \(Formatters.duration(at, showTenths: true))")
            .accessibilityIdentifier("inspector.health.issue.\(index)")
        } else {
            row
        }
    }

    // MARK: Streams & Drops

    private var streamsSection: some View {
        WitnessSection(title: "Streams & Drops") {
            ForEach(Array(detail.streamStats.enumerated()), id: \.offset) { idx, stat in
                if idx > 0 { WitnessDivider() }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(stat.stream)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(WT.ink)
                        Spacer(minLength: 8)
                        Text("\(stat.droppedFrames) dropped")
                            .font(.system(size: 13, weight: stat.droppedFrames > 0 ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(stat.droppedFrames > 0 ? WT.tally : WT.inkTertiary)
                    }

                    HStack(spacing: 0) {
                        InspectorMetricCell(
                            label: "Frames",
                            value: "\(stat.writtenFrames)/\(stat.expectedSlots)",
                            alignment: .leading
                        )
                        InspectorMetricCell(
                            label: "FPS",
                            value: "\(formatFPSValue(stat.achievedFPS))/\(formatFPSValue(stat.nominalFPS))",
                            alignment: .leading
                        )
                        InspectorMetricCell(
                            label: "Δt ms (min/med/max)",
                            value: String(format: "%.1f / %.1f / %.1f", stat.minDtMs, stat.medianDtMs, stat.maxDtMs),
                            alignment: .trailing
                        )
                    }

                    if stat.boundaryIgnored > 0 || stat.thermalShed > 0 {
                        let extras = [
                            stat.boundaryIgnored > 0 ? "Boundary ignored: \(stat.boundaryIgnored)" : nil,
                            stat.thermalShed > 0 ? "Thermal shed: \(stat.thermalShed)" : nil,
                        ].compactMap { $0 }.joined(separator: " · ")
                        Text(extras)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(WT.inkTertiary)
                    }

                    if !stat.reasons.isEmpty {
                        let sorted = stat.reasons.sorted {
                            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
                        }
                        let summary = sorted.map { "\(formatDropReason($0.key)) ×\($0.value)" }.joined(separator: " · ")
                        Text(summary)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: Clock Sync

    private static func formattedCanonicalClock(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mach_absolute_time_cmclock_host", "host_mach_absolute":
            "Host (mach_absolute_time)"
        default:
            raw
        }
    }

    private func clockSyncSection(_ cs: ClockSyncReport) -> some View {
        WitnessSection(title: "Clock Sync") {
            HStack(spacing: 12) {
                Text("Canonical clock")
                    .font(.system(size: 15))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(Self.formattedCanonicalClock(cs.canonicalClock))
                    .font(.system(size: 14))
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minHeight: WT.rowHeight)
            WitnessDivider()
            WitnessValueRow(
                title: "Drift",
                value: cs.driftPpm.map { String(format: "%+.2f ppm", $0) } ?? "—"
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Wall-clock bracket",
                value: String(format: "%.3f ms", cs.wallClockBracketS * 1000.0)
            )
            if let ar = cs.arMinusHostS {
                WitnessDivider()
                WitnessValueRow(
                    title: "AR − Host",
                    value: String(format: "%+.3f ms", ar * 1000.0)
                )
            }
            if cs.timecodeStart != nil || cs.timecodeSource != nil {
                WitnessDivider()
                WitnessValueRow(
                    title: "Timecode start",
                    value: cs.timecodeStart ?? "—",
                    subtitle: cs.timecodeSource
                )
            }
            if let ntp = cs.ntp {
                WitnessDivider()
                WitnessValueRow(
                    title: "NTP server",
                    value: ntp.server,
                    monospaced: false,
                    subtitle: "Stratum \(ntp.stratum)"
                )
                WitnessDivider()
                WitnessValueRow(
                    title: "NTP offset",
                    value: String(format: "%+.2f ms", ntp.offsetS * 1000.0)
                )
                WitnessDivider()
                WitnessValueRow(
                    title: "NTP RTT",
                    value: String(format: "%.2f ms", ntp.rttS * 1000.0)
                )
            }
        }
    }

    // MARK: Cameras & Lenses

    private var camerasAndLensesSection: some View {
        let roles = detail.cameraMetadata.keys.sorted()
        return WitnessSection(title: "Cameras & Lenses") {
            ForEach(Array(roles.enumerated()), id: \.element) { rIdx, role in
                if rIdx > 0 { WitnessDivider(leading: 0) }
                let dict = detail.cameraMetadata[role] ?? [:]
                let keys = dict.keys.sorted()
                Text(role.capitalized)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(WT.inkTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 2)

                ForEach(Array(keys.enumerated()), id: \.element) { kIdx, key in
                    if kIdx > 0 { WitnessDivider() }
                    WitnessValueRow(title: formatMetaKey(key), value: dict[key] ?? "—")
                }
            }

            ForEach(Array(detail.calibrations.enumerated()), id: \.element.id) { cIdx, cal in
                if cIdx > 0 || !roles.isEmpty { WitnessDivider(leading: 0) }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(cal.displayName)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(WT.ink)
                        Spacer(minLength: 8)
                        if cal.focalLength35mm.isFinite, cal.focalLength35mm > 0 {
                            Text("\(Int(cal.focalLength35mm.rounded())) mm eq")
                                .font(.system(size: 13, weight: .medium).monospacedDigit())
                                .foregroundStyle(WT.inkSecondary)
                        }
                    }
                    HStack(spacing: 0) {
                        InspectorMetricCell(
                            label: "fx / fy (px)",
                            value: String(format: "%.1f / %.1f", Double(cal.fx), Double(cal.fy)),
                            alignment: .leading
                        )
                        InspectorMetricCell(
                            label: "Rolling shutter",
                            value: cal.readoutMs.map { String(format: "%.2f ms", $0) } ?? "—",
                            alignment: .trailing
                        )
                    }
                    HStack(spacing: 8) {
                        Text("\(cal.refWidth)×\(cal.refHeight)" + (cal.lutEntries > 0 ? " · \(cal.lutEntries)-pt LUT" : ""))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(WT.inkTertiary)
                        Spacer(minLength: 8)
                        Text(WT.readoutSourceLabel(cal.readoutSource))
                            .font(.system(size: 11.5))
                            .foregroundStyle(WT.inkTertiary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: A-Cam Report

    private func acamSection(_ ac: ACamMetadata) -> some View {
        let squeezeText = abs(ac.anamorphicSqueeze - 1.0) > 0.005
            ? String(format: " · %.2f×", ac.anamorphicSqueeze)
            : ""
        let optics = "\(formatCompact(ac.focalLengthMM)) mm · T\(String(format: "%.1f", ac.tStop)) · \(Formatters.distance(ac.focusDistanceM))\(squeezeText)"
        let filters = ac.diffusionFilter.isEmpty ? ac.ndFilter : "\(ac.ndFilter) · \(ac.diffusionFilter)"
        let wb = ac.tint == 0 ? "\(ac.kelvin) K" : "\(ac.kelvin) K · \(ac.tint > 0 ? "+\(ac.tint)" : "\(ac.tint)")"
        let angleText = ac.shutterAngleDeg.isFinite ? "\(Int(ac.shutterAngleDeg.rounded()))°" : "—"
        let exposure = "\(Setup.Camera.formatFPS(ac.fps)) fps · \(angleText) · ISO \(ac.iso)"

        return WitnessSection(title: "A-Cam Report") {
            if !ac.body.isEmpty {
                WitnessValueRow(title: "Body", value: ac.body, monospaced: false)
                WitnessDivider()
            }
            WitnessValueRow(
                title: "Sensor",
                value: String(format: "%.2f × %.2f mm", ac.sensorWidthMM, ac.sensorHeightMM)
            )
            if !ac.lensModel.isEmpty {
                WitnessDivider()
                WitnessValueRow(title: "Lens", value: ac.lensModel, monospaced: false)
            }
            WitnessDivider()
            WitnessValueRow(title: "Optics", value: optics)
            if !filters.isEmpty {
                WitnessDivider()
                WitnessValueRow(title: "ND / Diffusion", value: filters, monospaced: false)
            }
            WitnessDivider()
            WitnessValueRow(title: "Exposure", value: exposure)
            WitnessDivider()
            WitnessValueRow(title: "White balance", value: wb)
            if !ac.colorSpace.isEmpty {
                WitnessDivider()
                WitnessValueRow(title: "Color space", value: ac.colorSpace, monospaced: false)
            }
            if !ac.codec.isEmpty {
                WitnessDivider()
                WitnessValueRow(title: "Codec", value: ac.codec, monospaced: false)
            }
            if let h = ac.cameraHeightM {
                WitnessDivider()
                WitnessValueRow(title: "Camera height", value: Formatters.distance(h))
            }
            if ac.tiltDeg != nil || ac.rollDeg != nil {
                WitnessDivider()
                let tilt = ac.tiltDeg.map { String(format: "%+.1f°", $0) } ?? "—"
                let roll = ac.rollDeg.map { String(format: "%+.1f°", $0) } ?? "—"
                WitnessValueRow(title: "Tilt / Roll", value: "\(tilt) / \(roll)")
            }
            if let dist = ac.subjectDistanceM {
                WitnessDivider()
                WitnessValueRow(title: "Subject distance", value: Formatters.distance(dist))
            }
            if ac.mountOffsetCM.count == 3 {
                WitnessDivider()
                WitnessValueRow(
                    title: "Mount offset",
                    value: String(format: "%.1f, %.1f, %.1f cm", ac.mountOffsetCM[0], ac.mountOffsetCM[1], ac.mountOffsetCM[2])
                )
            }
            if !ac.vfxTags.isEmpty {
                WitnessDivider()
                WitnessValueRow(title: "VFX tags", value: ac.vfxTags.joined(separator: " · "), monospaced: false)
            }
            if !ac.notes.isEmpty {
                WitnessDivider()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Notes")
                        .font(.system(size: 12))
                        .foregroundStyle(WT.inkTertiary)
                    Text(ac.notes)
                        .font(.system(size: 14))
                        .foregroundStyle(WT.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: Flicker

    private func flickerSection(_ fl: FlickerReading) -> some View {
        let sevColor: Color = {
            switch fl.severity.lowercased() {
            case "none": WT.ok
            case "low": WT.inkSecondary
            case "moderate": WT.warn
            case "severe": WT.caution
            default: WT.inkSecondary
            }
        }()
        return WitnessSection(title: "Flicker") {
            WitnessValueRow(
                title: "Detected",
                value: fl.detectedHz.map { String(format: "%.1f Hz", $0) } ?? "—"
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Mains",
                value: fl.mainsHz.map { "\($0) Hz" } ?? "—"
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Modulation",
                value: String(format: "%.1f%%", fl.modulationPercent)
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Severity",
                value: sentenceCaseSnake(fl.severity),
                valueColor: sevColor,
                monospaced: false
            )
        }
    }

    // MARK: Sun Position

    private func sunSection(_ sun: SunPositionInfo) -> some View {
        WitnessSection(title: "Sun Position") {
            HStack(spacing: 12) {
                SunCompassDiagram(
                    azimuthDeg: sun.azimuthDeg,
                    elevationDeg: sun.elevationDeg,
                    trueHeadingDeg: sun.trueHeadingDeg
                )

                VStack(spacing: 6) {
                    sunStatLine("Azimuth", String(format: "%.1f°", sun.azimuthDeg))
                    sunStatLine("Elevation", String(format: "%+.1f°", sun.elevationDeg))
                    sunStatLine("Phase", sentenceCaseSnake(sun.phase), mono: false)
                    if let heading = sun.trueHeadingDeg {
                        sunStatLine("Heading", String(format: "%.1f°", heading))
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if sun.sunriseUTC != nil || sun.sunsetUTC != nil {
                WitnessDivider()
                let rise = sun.sunriseUTC.map(formatUTCTime) ?? "—"
                let set = sun.sunsetUTC.map(formatUTCTime) ?? "—"
                WitnessValueRow(title: "Sunrise / Sunset", value: "\(rise) / \(set)")
            }
            WitnessDivider()
            WitnessValueRow(
                title: "Coordinates",
                value: String(format: "%.5f°, %.5f°", sun.latitude, sun.longitude),
                subtitle: String(format: "Altitude %.1f m", sun.altitudeM)
            )
        }
    }

    private func sunStatLine(_ title: String, _ value: String, mono: Bool = true) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .font(mono ? .system(size: 13, weight: .medium).monospacedDigit() : .system(size: 13, weight: .medium))
                .foregroundStyle(WT.ink)
                .lineLimit(1)
        }
    }

    // MARK: Survey

    private var surveySection: some View {
        let points = detail.surveyPoints
        let totalPath: Double = {
            guard points.count >= 2 else { return 0 }
            var sum = 0.0
            for i in 1..<points.count {
                sum += Double(simd_distance(points[i - 1].position, points[i].position))
            }
            return sum
        }()

        return WitnessSection(title: "Survey") {
            if let h = detail.cameraHeightM {
                WitnessValueRow(
                    title: "Camera height",
                    value: "\(Formatters.distance(h)) · \(Formatters.distance(h, imperial: true))"
                )
            }

            ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
                if idx > 0 || detail.cameraHeightM != nil { WitnessDivider() }
                let conf = confidenceDisplay(pt.confidence)
                let segDist: Double? = idx > 0
                    ? Double(simd_distance(points[idx - 1].position, pt.position))
                    : nil

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(pt.label.isEmpty ? "Point \(idx + 1)" : pt.label)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(WT.ink)
                        Text(pt.kind.label)
                            .font(.system(size: 12))
                            .foregroundStyle(WT.inkTertiary)
                        Spacer(minLength: 8)
                        HStack(spacing: 4) {
                            Circle().fill(conf.color).frame(width: 5.5, height: 5.5)
                            Text(conf.label)
                                .font(.system(size: 11.5))
                                .foregroundStyle(WT.inkSecondary)
                        }
                    }
                    HStack(spacing: 8) {
                        Text(String(
                            format: "X %.3f  Y %.3f  Z %.3f m",
                            Double(pt.position.x),
                            Double(pt.position.y),
                            Double(pt.position.z)
                        ))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                        Spacer(minLength: 4)
                        if let segDist {
                            Text("Δ \(Formatters.distance(segDist))")
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(WT.ink)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }

            if points.count >= 3 {
                WitnessDivider()
                WitnessValueRow(title: "Total path", value: Formatters.distance(totalPath))
            }
        }
    }

    // MARK: SHA-256 Manifest

    private var manifestSection: some View {
        let m = currentManifest
        let isVerifying = m.state == .verifying || isManifestBusy
        let stateInfo = manifestStateDisplay(isVerifying ? .verifying : m.state)

        return WitnessSection(title: "SHA-256 Manifest") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(stateInfo.color)
                        .frame(width: 7, height: 7)
                    Text(stateInfo.label)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(WT.ink)
                    Spacer(minLength: 8)
                    if isVerifying, m.fileCount > 0 {
                        Text("\(m.checkedCount)/\(m.fileCount) files")
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                    } else if m.fileCount > 0 || m.totalBytes > 0 {
                        Text("\(m.fileCount) \(m.fileCount == 1 ? "file" : "files") · \(Formatters.bytes(m.totalBytes))")
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                    }
                }

                if isVerifying {
                    if m.progress > 0 || m.fileCount > 0 {
                        ProgressView(value: min(max(m.progress, 0), 1))
                            .tint(WT.ink)
                    } else {
                        ProgressView()
                            .tint(WT.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                HStack(spacing: 8) {
                    let verifyDisabled = isVerifying || m.state == .missing
                    Button {
                        runVerifyManifest()
                    } label: {
                        Text("Verify")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(verifyDisabled ? WT.inkTertiary : WT.ink)
                            .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                            .background(WT.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .disabled(verifyDisabled)
                    .accessibilityIdentifier("inspector.manifest.verify")

                    let isPrimaryGenerate = m.state == .missing && !isVerifying
                    Button {
                        runGenerateManifest()
                    } label: {
                        Text(m.state == .missing ? "Generate" : "Regenerate")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(isVerifying ? WT.inkTertiary : (isPrimaryGenerate ? WT.base : WT.ink))
                            .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                            .background(
                                isPrimaryGenerate ? WT.ink : WT.elevated,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .disabled(isVerifying)
                    .accessibilityLabel("Generate manifest")
                    .accessibilityIdentifier("inspector.manifest.generate")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if !m.mismatchedFiles.isEmpty {
                WitnessDivider()
                manifestFileList(title: "Mismatched", files: m.mismatchedFiles, color: WT.tally)
            }
            if !m.missingFiles.isEmpty {
                WitnessDivider()
                manifestFileList(title: "Missing", files: m.missingFiles, color: WT.tally)
            }
            if !m.extraFiles.isEmpty {
                WitnessDivider()
                manifestFileList(title: "Extra", files: m.extraFiles, color: WT.warn)
            }
        }
    }

    private func manifestFileList(title: String, files: [String], color: Color) -> some View {
        let cap = 8
        let shown = Array(files.prefix(cap))
        let remaining = max(0, files.count - shown.count)

        return VStack(alignment: .leading, spacing: 4) {
            Text("\(title) (\(files.count))")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(color)
            ForEach(Array(shown.enumerated()), id: \.offset) { _, path in
                Text(path)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if remaining > 0 {
                Text("+\(remaining) more")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(WT.inkTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @MainActor
    private func runVerifyManifest() {
        guard !isManifestBusy else { return }
        isManifestBusy = true
        WT.hapticLight()
        var pending = currentManifest
        pending.state = .verifying
        pending.progress = 0
        localManifest = pending

        Task { @MainActor in
            defer { isManifestBusy = false }
            if let report = await store.backend?.verifyManifest(for: detail.bundle) {
                localManifest = report
                if store.manifestProgress[detail.bundle.id] != nil {
                    store.manifestProgress[detail.bundle.id] = report
                }
                switch report.state {
                case .valid:
                    WT.hapticNotify(.success)
                    store.showToast("Manifest verified")
                case .mismatch:
                    WT.hapticNotify(.warning)
                    store.showToast("Manifest mismatch detected")
                case .error:
                    WT.hapticNotify(.error)
                    store.showToast("Manifest check failed")
                default:
                    break
                }
            } else {
                localManifest = detail.manifest
            }
        }
    }

    @MainActor
    private func runGenerateManifest() {
        guard !isManifestBusy else { return }
        isManifestBusy = true
        WT.hapticLight()
        var pending = currentManifest
        pending.state = .verifying
        pending.progress = 0
        localManifest = pending

        Task { @MainActor in
            defer { isManifestBusy = false }
            if let report = await store.backend?.generateManifest(for: detail.bundle) {
                localManifest = report
                if store.manifestProgress[detail.bundle.id] != nil {
                    store.manifestProgress[detail.bundle.id] = report
                }
                if report.state == .valid {
                    WT.hapticNotify(.success)
                    store.showToast("SHA-256 manifest generated")
                } else if report.state == .error {
                    WT.hapticNotify(.error)
                    store.showToast("Could not generate manifest")
                }
            } else {
                localManifest = detail.manifest
            }
        }
    }

    // MARK: Notes & Slate

    private var notesAndSlateSection: some View {
        WitnessSection(title: "Notes & Slate") {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    slateField("Roll", text: $slateDraft.roll, field: .roll, id: "inspector.notes.roll")
                    slateField("Scene", text: $slateDraft.scene, field: .scene, id: "inspector.notes.scene")
                    slateField("Shot", text: $slateDraft.shot, field: .shot, id: "inspector.notes.shot")
                    slateField("Take", text: $takeText, field: .take, id: "inspector.notes.take", numeric: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(WT.inkTertiary)
                    TextField("Add shot notes", text: $notesDraft, axis: .vertical)
                        .font(.system(size: 14.5))
                        .foregroundStyle(WT.ink)
                        .lineLimit(3...8)
                        .focused($focusedField, equals: .notes)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .frame(minHeight: 72, alignment: .topLeading)
                        .background(WT.base, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                        }
                        .accessibilityLabel("Shot notes")
                        .accessibilityIdentifier("inspector.notes.field")
                }

                Button {
                    saveNotesAndSlate()
                } label: {
                    HStack(spacing: 8) {
                        if isSavingNotes {
                            ProgressView()
                                .tint(hasUnsavedChanges ? WT.base : WT.ink)
                                .controlSize(.small)
                        }
                        Text("Save")
                            .font(.system(size: 14.5, weight: .semibold))
                    }
                    .foregroundStyle(hasUnsavedChanges ? WT.base : WT.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                    .background(
                        hasUnsavedChanges ? WT.ink : WT.elevated,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(isSavingNotes)
                .accessibilityLabel("Save notes and slate")
                .accessibilityIdentifier("inspector.notes.save")
            }
            .padding(14)
        }
    }

    private func slateField(
        _ title: String,
        text: Binding<String>,
        field: NoteField,
        id: String,
        numeric: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(WT.inkTertiary)
            TextField(title, text: text)
                .font(.system(size: 14.5, weight: .medium).monospacedDigit())
                .foregroundStyle(WT.ink)
                .keyboardType(numeric ? .numberPad : .asciiCapable)
                .textInputAutocapitalization(numeric ? .never : .characters)
                .autocorrectionDisabled()
                .focused($focusedField, equals: field)
                .padding(.horizontal, 9)
                .frame(minHeight: WT.hitMin)
                .background(WT.base, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                }
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
        .frame(maxWidth: .infinity)
    }

    @MainActor
    private func saveNotesAndSlate() {
        guard !isSavingNotes else { return }
        focusedField = nil
        isSavingNotes = true

        var updated = slateDraft
        let parsedTake = max(1, Int(takeText.trimmingCharacters(in: .whitespaces)) ?? slateDraft.take)
        updated.take = parsedTake
        updated.roll = updated.roll.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.scene = updated.scene.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.shot = updated.shot.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.notes = notesDraft

        let shouldIncludeSlate = savedSlate != nil || slateFieldsEdited
        let slatePayload: SlateMetadata? = shouldIncludeSlate ? updated : nil
        let notesPayload = notesDraft

        Task { @MainActor in
            defer { isSavingNotes = false }
            await store.backend?.updateRecordingNotes(detail.bundle, notes: notesPayload, slate: slatePayload)
            slateDraft = updated
            takeText = String(parsedTake)
            savedNotes = notesPayload
            if let slatePayload {
                savedSlate = slatePayload
            }
            WT.hapticNotify(.success)
            store.showToast(slatePayload != nil ? "Saved notes and slate" : "Notes saved")
        }
    }

    // MARK: Add to This Shot

    private var appendSection: some View {
        let actions: [(title: String, symbol: String, mode: CaptureMode, sub: String, present: Bool, id: String)] = [
            ("+ 3D Scan", "cube", .scan, "lidar", detail.bundle.hasMesh, "inspector.append.scan"),
            ("+ HDRI", "sun.max", .hdri, "probe", detail.bundle.hasHDRI, "inspector.append.hdri"),
            ("+ Clean Plate", "photo.on.rectangle", .hdri, "clean", detail.bundle.hasCleanPlate, "inspector.append.clean_plate"),
            ("+ Room Tone", "waveform", .audio, "roomtone", detail.bundle.hasRoomTone, "inspector.append.room_tone"),
            ("+ Clap IR", "dot.radiowaves.left.and.right", .audio, "ir", detail.bundle.hasIR, "inspector.append.ir"),
        ]

        return WitnessSection(title: "Add to This Shot") {
            ForEach(Array(actions.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { WitnessDivider() }
                Button {
                    WT.hapticLight()
                    onAppend(item.mode, item.sub)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WT.inkSecondary)
                            .frame(width: 20)
                        Text(item.title)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WT.ink)
                        Spacer(minLength: 8)
                        if item.present {
                            Text("Included")
                                .font(.system(size: 12))
                                .foregroundStyle(WT.inkTertiary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.hitMin)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
                .accessibilityLabel("Add \(item.title.dropFirst(2))")
                .accessibilityIdentifier(item.id)
            }
        }
    }

    // MARK: Bundle Info

    private var bundleInfoSection: some View {
        WitnessSection(title: "Bundle") {
            WitnessValueRow(title: "Name", value: detail.bundle.name, monospaced: false)
            WitnessDivider()
            WitnessValueRow(title: "Size", value: Formatters.bytes(detail.bundle.sizeBytes))
            WitnessDivider()
            WitnessValueRow(
                title: "Device",
                value: detail.deviceModel.isEmpty ? "—" : detail.deviceModel,
                monospaced: false
            )
            WitnessDivider()
            WitnessValueRow(
                title: "OS",
                value: detail.osVersion.isEmpty ? "—" : detail.osVersion
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Schema",
                value: detail.schemaVersion.isEmpty ? "—" : detail.schemaVersion
            )
            if detail.bundle.isExternal {
                WitnessDivider()
                WitnessValueRow(title: "Storage", value: "External", monospaced: false)
            }
            if detail.bundle.recovered {
                WitnessDivider()
                WitnessValueRow(title: "Recovery", value: "Recovered", valueColor: WT.warn, monospaced: false)
            }
            if detail.bundle.isSimulated {
                WitnessDivider()
                WitnessValueRow(title: "Source", value: "Simulated", monospaced: false)
            }
        }
    }

    // MARK: Formatting Helpers

    private func manifestStateDisplay(_ state: ManifestReport.State) -> (label: String, color: Color) {
        switch state {
        case .missing: ("Missing", WT.inkTertiary)
        case .verifying: ("Verifying", WT.warn)
        case .valid: ("Valid", WT.ok)
        case .mismatch: ("Mismatch", WT.tally)
        case .error: ("Error", WT.tally)
        }
    }

    private func formatCompact(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        if abs(value - value.rounded()) < 0.05 { return "\(Int(value.rounded()))" }
        return value > 0 && value < 1 ? String(format: "%.2f", value) : String(format: "%.1f", value)
    }

    private func formatFPSValue(_ fps: Double) -> String {
        guard fps.isFinite, fps > 0 else { return "0" }
        if abs(fps - fps.rounded()) < 0.05 { return "\(Int(fps.rounded()))" }
        return String(format: "%.1f", fps)
    }

    private func formatDropReason(_ raw: String) -> String {
        switch raw {
        case "pts_gap": "PTS gap"
        case "writer_not_ready": "Writer busy"
        case "capture_drop": "Capture drop"
        case "ring_overflow": "Ring overflow"
        case "thermal_shed": "Thermal shed"
        case "ignored_boundary": "Boundary"
        default: sentenceCaseSnake(raw)
        }
    }

    private func formatMetaKey(_ raw: String) -> String {
        if raw.contains("_") && raw == raw.lowercased() {
            return sentenceCaseSnake(raw)
        }
        return raw
    }

    private func formatUTCTime(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "—" }
        let timePart: String
        if let tIdx = trimmed.firstIndex(of: "T") {
            timePart = String(trimmed[trimmed.index(after: tIdx)...])
        } else {
            timePart = trimmed
        }
        let stripped = timePart.replacingOccurrences(of: "Z", with: "")
        if stripped.hasSuffix("UTC") { return stripped }
        if stripped.count >= 5, stripped[stripped.index(stripped.startIndex, offsetBy: 2)] == ":" {
            return "\(stripped.prefix(5)) UTC"
        }
        return "\(stripped) UTC"
    }
}

// MARK: - Sun Compass & Elevation Diagram

private struct SunCompassDiagram: View {
    let azimuthDeg: Double
    let elevationDeg: Double
    let trueHeadingDeg: Double?

    var body: some View {
        let aboveHorizon = elevationDeg >= 0

        HStack(spacing: 6) {
            // 88x88 N/E/S/W compass with cos(elevation) projection.
            Canvas { ctx, size in
                let cx = size.width * 0.5
                let cy = size.height * 0.5
                let center = CGPoint(x: cx, y: cy)
                let outerR: CGFloat = 31

                // Concentric altitude rings: 0° (horizon), 30°, 60°.
                let r30 = outerR * CGFloat(cos(30.0 * .pi / 180.0))
                let r60 = outerR * 0.5
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2)),
                    with: .color(WT.base)
                )
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2)),
                    with: .color(WT.hairlineStrong),
                    lineWidth: 1.0
                )
                for r in [r30, r60] {
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                        with: .color(WT.hairlineSoft),
                        lineWidth: 0.5
                    )
                }

                // Cardinal crosshairs.
                var cross = Path()
                cross.move(to: CGPoint(x: cx - outerR, y: cy))
                cross.addLine(to: CGPoint(x: cx + outerR, y: cy))
                cross.move(to: CGPoint(x: cx, y: cy - outerR))
                cross.addLine(to: CGPoint(x: cx, y: cy + outerR))
                ctx.stroke(cross, with: .color(WT.hairlineSoft), lineWidth: 0.5)

                // Cardinal labels.
                let labelR: CGFloat = 38.5
                let cardinals: [(String, CGFloat, CGFloat, Bool)] = [
                    ("N", 0, -1, true),
                    ("E", 1, 0, false),
                    ("S", 0, 1, false),
                    ("W", -1, 0, false),
                ]
                for (text, dx, dy, isNorth) in cardinals {
                    let t = Text(text)
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isNorth ? WT.ink : WT.inkTertiary)
                    ctx.draw(t, at: CGPoint(x: cx + dx * labelR, y: cy + dy * labelR), anchor: .center)
                }

                // Optional device true-heading tick on the horizon ring.
                if let heading = trueHeadingDeg, heading.isFinite {
                    let hRad = heading * .pi / 180.0
                    let hx = CGFloat(sin(hRad))
                    let hy = CGFloat(-cos(hRad))
                    var tick = Path()
                    tick.move(to: CGPoint(x: cx + hx * (outerR - 4), y: cy + hy * (outerR - 4)))
                    tick.addLine(to: CGPoint(x: cx + hx * (outerR + 2), y: cy + hy * (outerR + 2)))
                    ctx.stroke(tick, with: .color(WT.ink), lineWidth: 1.5)
                }

                // Azimuth ray & sun dot at cos(elevation).
                let azRad = azimuthDeg * .pi / 180.0
                let dx = CGFloat(sin(azRad))
                let dy = CGFloat(-cos(azRad))
                let elevClamped = min(max(elevationDeg, -90), 90)
                let dist = outerR * CGFloat(cos(elevClamped * .pi / 180.0))
                let sunPt = CGPoint(x: cx + dx * dist, y: cy + dy * dist)
                let rimPt = CGPoint(x: cx + dx * outerR, y: cy + dy * outerR)

                var ray = Path()
                ray.move(to: center)
                ray.addLine(to: rimPt)
                ctx.stroke(
                    ray,
                    with: .color(WT.warn.opacity(aboveHorizon ? 0.65 : 0.35)),
                    style: aboveHorizon
                        ? StrokeStyle(lineWidth: 1.2)
                        : StrokeStyle(lineWidth: 1.0, dash: [2.5, 2.5])
                )

                let dotR: CGFloat = 4.0
                let dotRect = CGRect(x: sunPt.x - dotR, y: sunPt.y - dotR, width: dotR * 2, height: dotR * 2)
                if aboveHorizon {
                    ctx.fill(Path(ellipseIn: dotRect), with: .color(WT.warn))
                    ctx.stroke(Path(ellipseIn: dotRect), with: .color(WT.base), lineWidth: 1.0)
                } else {
                    ctx.fill(Path(ellipseIn: dotRect), with: .color(WT.base))
                    ctx.stroke(Path(ellipseIn: dotRect), with: .color(WT.warn.opacity(0.7)), lineWidth: 1.2)
                }
            }
            .frame(width: 88, height: 88)

            // Subtle side elevation arc (-40° ... +90°).
            Canvas { ctx, _ in
                let ox: CGFloat = 4
                let oy: CGFloat = 56
                let r: CGFloat = 23

                // Upper quadrant arc (0° to 90°).
                var upper = Path()
                let steps = 24
                for i in 0...steps {
                    let a = (Double(i) / Double(steps)) * (.pi * 0.5)
                    let pt = CGPoint(x: ox + r * CGFloat(cos(a)), y: oy - r * CGFloat(sin(a)))
                    if i == 0 { upper.move(to: pt) } else { upper.addLine(to: pt) }
                }
                ctx.stroke(upper, with: .color(WT.hairlineStrong), lineWidth: 1.0)

                // Lower dashed arc (0° to -40°).
                var lower = Path()
                for i in 0...10 {
                    let a = -(Double(i) / 10.0) * (40.0 * .pi / 180.0)
                    let pt = CGPoint(x: ox + r * CGFloat(cos(a)), y: oy - r * CGFloat(sin(a)))
                    if i == 0 { lower.move(to: pt) } else { lower.addLine(to: pt) }
                }
                ctx.stroke(lower, with: .color(WT.hairlineSoft), style: StrokeStyle(lineWidth: 0.75, dash: [2, 2]))

                // Horizon & zenith axes.
                var axes = Path()
                axes.move(to: CGPoint(x: ox, y: oy))
                axes.addLine(to: CGPoint(x: ox + r + 2, y: oy))
                axes.move(to: CGPoint(x: ox, y: oy))
                axes.addLine(to: CGPoint(x: ox, y: oy - r - 2))
                ctx.stroke(axes, with: .color(WT.hairlineSoft), lineWidth: 0.75)

                let eDeg = min(max(elevationDeg, -40), 90)
                let eRad = eDeg * .pi / 180.0
                let sunPt = CGPoint(x: ox + r * CGFloat(cos(eRad)), y: oy - r * CGFloat(sin(eRad)))

                var ray = Path()
                ray.move(to: CGPoint(x: ox, y: oy))
                ray.addLine(to: sunPt)
                ctx.stroke(ray, with: .color(WT.warn.opacity(aboveHorizon ? 0.7 : 0.4)), lineWidth: 1.0)

                let dr: CGFloat = 2.8
                let rect = CGRect(x: sunPt.x - dr, y: sunPt.y - dr, width: dr * 2, height: dr * 2)
                if aboveHorizon {
                    ctx.fill(Path(ellipseIn: rect), with: .color(WT.warn))
                } else {
                    ctx.stroke(Path(ellipseIn: rect), with: .color(WT.warn.opacity(0.7)), lineWidth: 1.0)
                }

                let topLbl = Text("90°")
                    .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(WT.inkTertiary)
                ctx.draw(topLbl, at: CGPoint(x: ox, y: oy - r - 9), anchor: .leading)

                let horLbl = Text("0°")
                    .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(WT.inkTertiary)
                ctx.draw(horLbl, at: CGPoint(x: ox + r + 4, y: oy), anchor: .leading)
            }
            .frame(width: 40, height: 88)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: "Sun compass, azimuth %.1f degrees, elevation %+.1f degrees", azimuthDeg, elevationDeg))
    }
}

// MARK: - Shared Private Helpers

private struct InspectorMetricCell: View {
    let label: String
    let value: String
    var valueColor: Color = WT.ink
    var alignment: HorizontalAlignment = .center

    var body: some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
    }
}

private struct InspectorEmptyState: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(WT.inkTertiary)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(WT.ink)
            Text(detail)
                .font(.system(size: 13.5))
                .foregroundStyle(WT.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .padding(24)
    }
}

private func confidenceDisplay(_ level: Int) -> (label: String, color: Color) {
    switch level {
    case 0: ("Low", WT.tally)
    case 1: ("Med", WT.warn)
    default: ("High", WT.ok)
    }
}

private func sentenceCaseSnake(_ raw: String) -> String {
    let spaced = raw.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = spaced.first else { return raw }
    return String(first).uppercased() + spaced.dropFirst().lowercased()
}
