import SwiftUI
import CoreGraphics
import Foundation

// MARK: - Floating Draggable Scope Overlay

struct ScopeOverlayView: View {
    let scopeBox: ScopeDataBox
    let mode: Setup.Screen.Scope
    let onCycle: () -> Void
    var availableSize: CGSize? = nil
    var isPaused: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGSize = .zero
    @State private var dragStart: CGSize = .zero
    @State private var imageCache = ScopeImageCache()
    @GestureState private var isDragging = false

    private static let cardWidth: CGFloat = 184
    private static let cardHeight: CGFloat = 108
    private static let cornerRadius: CGFloat = 12
    private static let headerHeight: CGFloat = 18
    private static let fallbackMaxOffsetX: CGFloat = 160
    private static let fallbackMaxOffsetY: CGFloat = 200

    var body: some View {
        Group {
            if mode == .off {
                EmptyView()
            } else {
                activeScope
            }
        }
        .onChange(of: mode) { _, next in
            if next == .off {
                scopeBox.clear()
            }
        }
        .onDisappear {
            scopeBox.clear()
        }
    }

    private var activeScope: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)

        return VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(WT.hairlineSoft)
                .frame(height: WT.hairlineWidth)

            TimelineView(.animation(minimumInterval: 1.0 / 18.0, paused: isPaused)) { _ in
                let snapshot = scopeBox.latest()
                plotContent(snapshot: snapshot)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.34))
        }
        .frame(width: Self.cardWidth, height: Self.cardHeight)
        .clipShape(shape)
        .glassEffect(WT.strongGlass, in: shape)
        .overlay {
            shape.strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
        }
        .contentShape(shape)
        .onTapGesture(count: 2) {
            resetOffset()
        }
        .onTapGesture {
            cycleMode()
        }
        .highPriorityGesture(dragGesture)
        .onChange(of: isDragging) { _, active in
            if !active {
                dragStart = offset
            }
        }
        .onChange(of: availableSize) { _, next in
            let clamped = Self.clampedOffset(width: offset.width, height: offset.height, availableSize: next)
            if clamped != offset {
                offset = clamped
                dragStart = clamped
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("vf.scope")
        .accessibilityLabel("\(mode.label) scope")
        .accessibilityHint("Tap to cycle scope mode, drag to reposition")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            cycleMode()
        }
        .accessibilityAction(named: "Reset position") {
            resetOffset()
        }
        .offset(offset)
    }

    private var headerTitle: String {
        switch mode {
        case .off: ""
        case .histogram: "HIST"
        case .waveform: "WFM"
        case .parade: "RGB PARADE"
        }
    }

    private var headerBar: some View {
        HStack(spacing: 4) {
            Text(headerTitle)
                .font(WT.mono(9.5, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if mode == .waveform || mode == .parade {
                Text("IRE")
                    .font(WT.mono(8, weight: .medium))
                    .tracking(0.3)
                    .foregroundStyle(WT.inkTertiary)
                    .lineLimit(1)
            }

            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(WT.inkTertiary)
        }
        .padding(.horizontal, 9)
        .frame(height: Self.headerHeight)
        .padding(.top, 2)
    }

    @ViewBuilder
    private func plotContent(snapshot: ScopeSnapshot) -> some View {
        let isMatching = snapshot.mode == mode
        switch mode {
        case .off:
            EmptyView()
        case .histogram:
            HistogramPlotView(snapshot: isMatching ? snapshot : ScopeSnapshot())
                .padding(.horizontal, 7)
                .padding(.top, 5)
                .padding(.bottom, 6)
        case .waveform:
            let image = isMatching ? imageCache.waveform(for: snapshot, mode: mode) : nil
            WaveformFrameView(showParadeDividers: false) {
                if let image {
                    Image(decorative: image, scale: 1, orientation: .up)
                        .resizable()
                        .interpolation(.low)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        case .parade:
            let images = isMatching ? imageCache.parade(for: snapshot, mode: mode) : ScopeImageCache.ParadeImages()
            WaveformFrameView(showParadeDividers: true) {
                HStack(spacing: 0) {
                    paradePanel(images.r)
                    paradePanel(images.g)
                    paradePanel(images.b)
                }
            }
        }
    }

    @ViewBuilder
    private func paradePanel(_ image: CGImage?) -> some View {
        if let image {
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable()
                .interpolation(.low)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($isDragging) { _, state, _ in
                state = true
            }
            .onChanged { value in
                let clamped = Self.clampedOffset(
                    width: dragStart.width + value.translation.width,
                    height: dragStart.height + value.translation.height,
                    availableSize: availableSize
                )
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    offset = clamped
                }
            }
            .onEnded { value in
                let clamped = Self.clampedOffset(
                    width: dragStart.width + value.translation.width,
                    height: dragStart.height + value.translation.height,
                    availableSize: availableSize
                )
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    offset = clamped
                }
                dragStart = clamped
            }
    }

    @MainActor
    private func cycleMode() {
        WT.hapticSelect()
        onCycle()
    }

    @MainActor
    private func resetOffset() {
        guard offset != .zero || dragStart != .zero else { return }
        WT.hapticLight()
        dragStart = .zero
        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
            offset = .zero
        }
    }

    private static func clampedOffset(width: CGFloat, height: CGFloat, availableSize: CGSize?) -> CGSize {
        let maxX: CGFloat
        let maxY: CGFloat
        if let availableSize, availableSize.width.isFinite, availableSize.height.isFinite {
            maxX = max(0, availableSize.width - cardWidth)
            maxY = max(0, availableSize.height - cardHeight)
        } else {
            maxX = fallbackMaxOffsetX
            maxY = fallbackMaxOffsetY
        }
        return CGSize(
            width: min(max(width, 0), maxX),
            height: min(max(height, -maxY), 0)
        )
    }
}

// MARK: - 128-Bin RGB + Luma Histogram

private struct HistogramPlotView: View {
    let snapshot: ScopeSnapshot

    private static let redColor = Color(hex: 0xFF453A)
    private static let greenColor = Color(hex: 0x30D158)
    private static let blueColor = Color(hex: 0x4DA3FF)
    private static let channelStroke = StrokeStyle(lineWidth: 0.55, lineCap: .round, lineJoin: .round)
    private static let lumaStroke = StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round)

    var body: some View {
        Canvas { context, size in
            guard size.width > 2, size.height > 3 else { return }
            let plotRect = CGRect(
                x: 1.0,
                y: 1.5,
                width: size.width - 2.0,
                height: size.height - 2.5
            )

            drawGraticule(in: &context, rect: plotRect)

            let binCount = ScopeSnapshot.bins
            let hasR = snapshot.histR.count == binCount
            let hasG = snapshot.histG.count == binCount
            let hasB = snapshot.histB.count == binCount
            let hasL = snapshot.histL.count == binCount
            guard hasR || hasG || hasB || hasL else { return }

            var peak: UInt32 = 0
            var p98: Double = 0
            if hasR {
                peak = max(peak, snapshot.histR.max() ?? 0)
                p98 = max(p98, Self.percentile98(snapshot.histR))
            }
            if hasG {
                peak = max(peak, snapshot.histG.max() ?? 0)
                p98 = max(p98, Self.percentile98(snapshot.histG))
            }
            if hasB {
                peak = max(peak, snapshot.histB.max() ?? 0)
                p98 = max(p98, Self.percentile98(snapshot.histB))
            }
            if hasL {
                peak = max(peak, snapshot.histL.max() ?? 0)
                p98 = max(p98, Self.percentile98(snapshot.histL))
            }
            guard peak > 0 else { return }

            // Suppress extreme single-bin clip spikes while keeping flat frames from amplifying noise.
            let scale = max(p98 * 1.12, Double(peak) * 0.18, 1.0)

            context.drawLayer { layer in
                layer.blendMode = .plusLighter
                if hasR {
                    let paths = Self.histogramPaths(snapshot.histR, scale: scale, in: plotRect)
                    layer.fill(paths.fill, with: .color(Self.redColor.opacity(0.32)))
                    layer.stroke(paths.stroke, with: .color(Self.redColor.opacity(0.45)), style: Self.channelStroke)
                }
                if hasG {
                    let paths = Self.histogramPaths(snapshot.histG, scale: scale, in: plotRect)
                    layer.fill(paths.fill, with: .color(Self.greenColor.opacity(0.24)))
                    layer.stroke(paths.stroke, with: .color(Self.greenColor.opacity(0.40)), style: Self.channelStroke)
                }
                if hasB {
                    let paths = Self.histogramPaths(snapshot.histB, scale: scale, in: plotRect)
                    layer.fill(paths.fill, with: .color(Self.blueColor.opacity(0.28)))
                    layer.stroke(paths.stroke, with: .color(Self.blueColor.opacity(0.45)), style: Self.channelStroke)
                }
            }

            if hasL {
                let luma = Self.histogramPaths(snapshot.histL, scale: scale, in: plotRect, includeFill: false)
                context.stroke(luma.stroke, with: .color(WT.ink), style: Self.lumaStroke)
            }
        }
        .allowsHitTesting(false)
    }

    private func drawGraticule(in context: inout GraphicsContext, rect: CGRect) {
        let guides: [(fraction: CGFloat, opacity: Double)] = [
            (0.25, 0.11),
            (0.50, 0.17),
            (0.75, 0.11)
        ]
        for guide in guides {
            let x = rect.minX + rect.width * guide.fraction
            var line = Path()
            line.move(to: CGPoint(x: x, y: rect.minY))
            line.addLine(to: CGPoint(x: x, y: rect.maxY))
            context.stroke(line, with: .color(Color.white.opacity(guide.opacity)), lineWidth: 0.5)
        }

        var baseline = Path()
        baseline.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        baseline.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        context.stroke(baseline, with: .color(Color.white.opacity(0.16)), lineWidth: 0.5)
    }

    private static func percentile98(_ bins: [UInt32]) -> Double {
        guard !bins.isEmpty else { return 0 }
        let sorted = bins.sorted()
        let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * 0.98).rounded(.down)))
        return Double(sorted[index])
    }

    private static func histogramPaths(
        _ bins: [UInt32],
        scale: Double,
        in rect: CGRect,
        includeFill: Bool = true
    ) -> (fill: Path, stroke: Path) {
        let count = bins.count
        guard count > 1, scale > 0 else { return (Path(), Path()) }
        let stepX = rect.width / CGFloat(count - 1)
        let invScale = 1.0 / scale

        var stroke = Path()
        var fill = Path()
        if includeFill {
            fill.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        }

        for i in 0..<count {
            let ratio = min(1.0, Double(bins[i]) * invScale)
            let normalized = sqrt(ratio)
            let point = CGPoint(
                x: rect.minX + CGFloat(i) * stepX,
                y: rect.maxY - CGFloat(normalized) * rect.height
            )
            if i == 0 {
                stroke.move(to: point)
            } else {
                stroke.addLine(to: point)
            }
            if includeFill {
                fill.addLine(to: point)
            }
        }

        if includeFill {
            fill.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            fill.closeSubpath()
        }
        return (fill, stroke)
    }
}

// MARK: - Waveform & Parade Graticule Frame

private struct WaveformFrameView<Trace: View>: View {
    let showParadeDividers: Bool
    @ViewBuilder let trace: () -> Trace

    private static var verticalInset: CGFloat { 5 }

    var body: some View {
        HStack(spacing: 3) {
            IREAxisLabelsView(verticalInset: Self.verticalInset)
                .frame(width: 17)

            ZStack {
                trace()
                IREGraticuleView(showParadeDividers: showParadeDividers)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, Self.verticalInset)
        }
        .padding(.leading, 5)
        .padding(.trailing, 7)
        .padding(.top, 2)
        .padding(.bottom, 3)
        .allowsHitTesting(false)
    }
}

private struct IREAxisLabelsView: View {
    let verticalInset: CGFloat

    var body: some View {
        Canvas { context, size in
            guard size.height > verticalInset * 2 else { return }
            let top = verticalInset + 0.25
            let bottom = size.height - verticalInset - 0.25
            let mid = (top + bottom) * 0.5

            drawLabel("100", atY: top, rightX: size.width, in: context)
            drawLabel("50", atY: mid, rightX: size.width, in: context)
            drawLabel("0", atY: bottom, rightX: size.width, in: context)
        }
    }

    private func drawLabel(_ text: String, atY y: CGFloat, rightX: CGFloat, in context: GraphicsContext) {
        let resolved = context.resolve(
            Text(text)
                .font(WT.mono(7.5, weight: .medium))
                .foregroundStyle(WT.inkSecondary.opacity(0.82))
        )
        context.draw(resolved, at: CGPoint(x: rightX, y: y), anchor: .trailing)
    }
}

private struct IREGraticuleView: View {
    let showParadeDividers: Bool

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0.5 else { return }
            let levels: [(fraction: CGFloat, opacity: Double)] = [
                (0.00, 0.20),
                (0.25, 0.11),
                (0.50, 0.19),
                (0.75, 0.11),
                (1.00, 0.20)
            ]
            let halfStroke: CGFloat = 0.25
            let usableHeight = size.height - 0.5

            for level in levels {
                let y = halfStroke + level.fraction * usableHeight
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(Color.white.opacity(level.opacity)), lineWidth: 0.5)
            }

            if showParadeDividers {
                for divider in 1...2 {
                    let x = size.width * (CGFloat(divider) / 3.0)
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: 0))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(line, with: .color(WT.hairlineStrong), lineWidth: 0.5)
                }
            }
        }
    }
}

// MARK: - Cached Waveform / Parade CGImage Builder

final class ScopeImageCache {
    struct ParadeImages {
        var r: CGImage?
        var g: CGImage?
        var b: CGImage?
    }

    private struct ChannelTint: Sendable {
        let r: Double
        let g: Double
        let b: Double
        let clipR: Double
        let clipG: Double
        let clipB: Double
    }

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let lumaTint = ChannelTint(r: 0.949, g: 0.949, b: 0.937, clipR: 1.0, clipG: 0.72, clipB: 0.64)
    private static let redTint = ChannelTint(r: 1.0, g: 0.271, b: 0.227, clipR: 1.0, clipG: 0.60, clipB: 0.54)
    private static let greenTint = ChannelTint(r: 0.188, g: 0.820, b: 0.345, clipR: 0.62, clipG: 1.0, clipB: 0.70)
    private static let blueTint = ChannelTint(r: 0.302, g: 0.639, b: 1.0, clipR: 0.66, clipG: 0.85, clipB: 1.0)

    private var cachedVersion: UInt64?
    private var cachedMode: Setup.Screen.Scope?
    private var cachedWaveform: CGImage?
    private var cachedParade = ParadeImages()

    func waveform(for snapshot: ScopeSnapshot, mode: Setup.Screen.Scope) -> CGImage? {
        if cachedVersion == snapshot.version, cachedMode == mode {
            return cachedWaveform
        }
        cachedVersion = snapshot.version
        cachedMode = mode
        cachedParade = ParadeImages()

        let expected = ScopeSnapshot.waveWidth * ScopeSnapshot.waveHeight
        guard snapshot.waveL.count == expected, let maxBin = snapshot.waveL.max(), maxBin > 0 else {
            cachedWaveform = nil
            return nil
        }

        cachedWaveform = makeWaveformImage(
            from: snapshot.waveL,
            maxValue: Double(maxBin),
            tint: Self.lumaTint
        )
        return cachedWaveform
    }

    func parade(for snapshot: ScopeSnapshot, mode: Setup.Screen.Scope) -> ParadeImages {
        if cachedVersion == snapshot.version, cachedMode == mode {
            return cachedParade
        }
        cachedVersion = snapshot.version
        cachedMode = mode
        cachedWaveform = nil

        let expected = ScopeSnapshot.waveWidth * ScopeSnapshot.waveHeight
        let hasR = snapshot.waveR.count == expected
        let hasG = snapshot.waveG.count == expected
        let hasB = snapshot.waveB.count == expected
        guard hasR || hasG || hasB else {
            cachedParade = ParadeImages()
            return cachedParade
        }

        let maxR: UInt16 = hasR ? (snapshot.waveR.max() ?? 0) : 0
        let maxG: UInt16 = hasG ? (snapshot.waveG.max() ?? 0) : 0
        let maxB: UInt16 = hasB ? (snapshot.waveB.max() ?? 0) : 0
        let sharedMax = max(maxR, max(maxG, maxB))
        guard sharedMax > 0 else {
            cachedParade = ParadeImages()
            return cachedParade
        }

        let refMax = Double(sharedMax)
        cachedParade = ParadeImages(
            r: maxR > 0 ? makeWaveformImage(from: snapshot.waveR, maxValue: refMax, tint: Self.redTint) : nil,
            g: maxG > 0 ? makeWaveformImage(from: snapshot.waveG, maxValue: refMax, tint: Self.greenTint) : nil,
            b: maxB > 0 ? makeWaveformImage(from: snapshot.waveB, maxValue: refMax, tint: Self.blueTint) : nil
        )
        return cachedParade
    }

    private func makeWaveformImage(
        from bins: [UInt16],
        maxValue: Double,
        tint: ChannelTint
    ) -> CGImage? {
        let width = ScopeSnapshot.waveWidth
        let height = ScopeSnapshot.waveHeight
        guard bins.count == width * height, maxValue > 0 else { return nil }

        let k = 1.5
        let denom = log1p(maxValue * k)
        guard denom > 0 else { return nil }
        let invDenom = 1.0 / denom

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)

        bins.withUnsafeBufferPointer { srcBuffer in
            pixels.withUnsafeMutableBufferPointer { dstBuffer in
                guard let src = srcBuffer.baseAddress, let dst = dstBuffer.baseAddress else { return }

                for y in 0..<height {
                    // Flip vertically: y = 0 is 0 IRE (bottom), y = 63 is 100 IRE (top).
                    let row = (height - 1) - y
                    let srcRowOffset = y * width
                    let dstRowOffset = row * bytesPerRow
                    let isClip = y == height - 1
                    let isNearClip = y == height - 2

                    let baseR: Double
                    let baseG: Double
                    let baseB: Double
                    if isClip {
                        baseR = tint.clipR
                        baseG = tint.clipG
                        baseB = tint.clipB
                    } else if isNearClip {
                        baseR = tint.r + (tint.clipR - tint.r) * 0.35
                        baseG = tint.g + (tint.clipG - tint.g) * 0.35
                        baseB = tint.b + (tint.clipB - tint.b) * 0.35
                    } else {
                        baseR = tint.r
                        baseG = tint.g
                        baseB = tint.b
                    }

                    for x in 0..<width {
                        let count = src[srcRowOffset + x]
                        if count == 0 { continue }

                        var intensity = log1p(Double(count) * k) * invDenom
                        if isClip {
                            intensity = min(1.0, intensity * 1.2 + 0.12)
                        } else if isNearClip {
                            intensity = min(1.0, intensity * 1.08)
                        } else {
                            intensity = min(1.0, intensity)
                        }

                        let coreLift = max(0.0, intensity - 0.78) * 0.65
                        let r = min(1.0, baseR + (1.0 - baseR) * coreLift)
                        let g = min(1.0, baseG + (1.0 - baseG) * coreLift)
                        let b = min(1.0, baseB + (1.0 - baseB) * coreLift)

                        let alphaScaled = intensity * 255.0
                        let aByte = UInt8(min(255.0, max(0.0, alphaScaled.rounded())))
                        let rByte = min(aByte, UInt8(min(255.0, max(0.0, (r * alphaScaled).rounded()))))
                        let gByte = min(aByte, UInt8(min(255.0, max(0.0, (g * alphaScaled).rounded()))))
                        let bByte = min(aByte, UInt8(min(255.0, max(0.0, (b * alphaScaled).rounded()))))

                        let dstIndex = dstRowOffset + x * 4
                        dst[dstIndex] = rByte
                        dst[dstIndex + 1] = gByte
                        dst[dstIndex + 2] = bByte
                        dst[dstIndex + 3] = aByte
                    }
                }
            }
        }

        let ownedData = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: ownedData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: Self.colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

// MARK: - False Color 11-Band IRE Legend

struct FalseColorLegendView: View {
    init() {}

    private struct Band: Identifiable, Sendable {
        let id: Int
        let color: Color
        let label: String?
    }

    private static let bands: [Band] = [
        Band(id: 0, color: Color(hex: 0x7B2CBF), label: "0"),
        Band(id: 1, color: Color(hex: 0x2563EB), label: "10"),
        Band(id: 2, color: Color(hex: 0x292929), label: nil),
        Band(id: 3, color: Color(hex: 0x4D4D4D), label: nil),
        Band(id: 4, color: Color(hex: 0x22C55E), label: "18%"),
        Band(id: 5, color: Color(hex: 0x7A7A7A), label: nil),
        Band(id: 6, color: Color(hex: 0xF472B6), label: "Skin"),
        Band(id: 7, color: Color(hex: 0xADADAD), label: nil),
        Band(id: 8, color: Color(hex: 0xD1D1D1), label: nil),
        Band(id: 9, color: Color(hex: 0xFACC15), label: "90"),
        Band(id: 10, color: Color(hex: 0xFF3B30), label: "Clip")
    ]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
        let barShape = RoundedRectangle(cornerRadius: 3, style: .continuous)

        VStack(spacing: 2.5) {
            HStack(spacing: 1) {
                ForEach(Self.bands) { band in
                    Rectangle()
                        .fill(band.color)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 6)
            .clipShape(barShape)
            .overlay {
                barShape.strokeBorder(Color.white.opacity(0.14), lineWidth: WT.hairlineWidth)
            }

            HStack(spacing: 1) {
                ForEach(Self.bands) { band in
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 10)
                        .overlay {
                            if let label = band.label {
                                Text(label)
                                    .font(WT.label(8.5, weight: .medium))
                                    .foregroundStyle(WT.ink.opacity(0.84))
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 5.5)
        .padding(.bottom, 4)
        .frame(maxWidth: 280)
        .frame(height: 28)
        .clipShape(shape)
        .glassEffect(WT.strongGlass, in: shape)
        .overlay {
            shape.strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("vf.false_color_legend")
        .accessibilityLabel("False color IRE legend")
        .accessibilityValue("Purple 2 or below, blue 10, green 18%, pink skin, yellow 90, red 96 or above clip")
    }
}
