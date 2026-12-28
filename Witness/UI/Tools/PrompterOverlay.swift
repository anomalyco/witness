import SwiftUI
import UIKit

struct PrompterOverlay: View {
    let store: WitnessStore
    let isOtherCameraMode: Bool
    let isLandscape: Bool
    let isLandscapeLeft: Bool
    let onEdit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var layoutCache = PrompterLayoutCache()

    private static let horizontalInset: CGFloat = 16
    private static let dividerHeight: CGFloat = 0.5
    private static let controlStripHeight: CGFloat = 44
    private static let cueBadgeHeight: CGFloat = 14
    private static let cueAllowance: CGFloat = 16
    private static let swipeThreshold: CGFloat = 36

    var body: some View {
        let script = store.prompter.script
        let isEmpty = script.allSatisfy { $0.isWhitespace || $0.isNewline }

        Group {
            if isEmpty {
                writeScriptButton
            } else {
                prompterCard(script: script)
            }
        }
        .padding(outerPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: anchorAlignment)
    }

    // MARK: - Empty State

    @MainActor
    private var writeScriptButton: some View {
        Button {
            WT.hapticSelect()
            onEdit()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "text.alignleft")
                    .font(.system(size: 13, weight: .semibold))
                Text("Write script")
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(WT.ink)
            .padding(.horizontal, 16)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .tint(WT.ink)
        .glassEffect(WT.interactiveGlass, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(WT.hairlineSoft, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityIdentifier("prompter.write")
        .accessibilityLabel("Write script")
    }

    // MARK: - Prompter Card

    @MainActor
    private func prompterCard(script: String) -> some View {
        let rawSize = CGFloat(store.setup.script.size)
        let clampedSize = rawSize.isFinite ? min(CGFloat(56), max(CGFloat(18), rawSize)) : CGFloat(24)
        let fontSizeInt = Int(clampedSize.rounded())
        let metrics = layoutCache.metrics(for: fontSizeInt)
        let lineHeight = metrics.lineHeight
        let rowSpacing = max(CGFloat(3), (lineHeight * 0.14).rounded())
        let rowPitch = lineHeight + rowSpacing
        let viewportHeight = min(maxViewportHeight, (rowPitch * 3.2).rounded())
        let totalCardHeight = viewportTopPadding
            + viewportHeight
            + viewportBottomPadding
            + Self.dividerHeight
            + Self.controlStripHeight
        let currentWordIndex = store.prompter.currentWordIndex

        let cardBody = GeometryReader { proxy in
            let textWidth = max(CGFloat(1), proxy.size.width - Self.horizontalInset * 2)
            let layoutKey = layoutCache.makeKey(
                script: script,
                availableWidth: textWidth,
                fontSize: fontSizeInt
            )
            let rows = layoutCache.rows(for: layoutKey)
            let layoutRevision = layoutCache.revision
            let trailingCue = layoutCache.trailingCue
            let totalWords = rows.last?.wordRange.upperBound ?? 0
            let activeIndex = Self.activeRowIndex(in: rows, currentWordIndex: currentWordIndex)

            VStack(spacing: 0) {
                textViewport(
                    rows: rows,
                    activeIndex: activeIndex,
                    trailingCue: trailingCue,
                    layoutRevision: layoutRevision,
                    fontSize: CGFloat(fontSizeInt),
                    lineHeight: lineHeight,
                    rowPitch: rowPitch,
                    textWidth: textWidth,
                    viewportHeight: viewportHeight
                )

                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(height: Self.dividerHeight)

                controlStrip(
                    rows: rows,
                    activeIndex: activeIndex,
                    totalWords: totalWords
                )
            }
            .frame(width: proxy.size.width, height: totalCardHeight, alignment: .top)
        }
        .frame(maxWidth: cardMaxWidth)
        .frame(height: totalCardHeight)

        return applyCardSurface(to: cardBody)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("prompter.overlay")
    }

    @ViewBuilder
    private func applyCardSurface<Content: View>(to content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        if isOtherCameraMode {
            content
                .clipShape(shape)
                .background(Color.black.opacity(0.88), in: shape)
                .overlay {
                    shape
                        .strokeBorder(WT.hairlineStrong, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        } else {
            content
                .clipShape(shape)
                .glassEffect(WT.strongGlass, in: shape)
                .overlay {
                    shape
                        .strokeBorder(WT.hairlineStrong, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
    }

    // MARK: - Scrolling Text Viewport

    @MainActor
    private func textViewport(
        rows: [PrompterRow],
        activeIndex: Int,
        trailingCue: String?,
        layoutRevision: Int,
        fontSize: CGFloat,
        lineHeight: CGFloat,
        rowPitch: CGFloat,
        textWidth: CGFloat,
        viewportHeight: CGFloat
    ) -> some View {
        let mirrored = store.setup.script.mirrored
        let fadeFraction = min(CGFloat(0.12), CGFloat(5) / max(CGFloat(1), viewportHeight))

        return ZStack(alignment: .top) {
            if rows.isEmpty {
                emptySpokenLinesView(trailingCue: trailingCue)
                    .frame(width: textWidth, height: viewportHeight)
            } else {
                rowsStack(
                    rows: rows,
                    activeIndex: activeIndex,
                    trailingCue: trailingCue,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    rowPitch: rowPitch,
                    textWidth: textWidth,
                    viewportHeight: viewportHeight
                )
                .animation(WT.motion(WT.quick, reduce: reduceMotion), value: activeIndex)
                .id(layoutRevision)
            }
        }
        .frame(width: textWidth, height: viewportHeight, alignment: .top)
        .scaleEffect(x: mirrored ? -1 : 1, y: 1)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: fadeFraction),
                    .init(color: .black, location: 1 - fadeFraction),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .clipped()
        .padding(.horizontal, Self.horizontalInset)
        .padding(.top, viewportTopPadding)
        .padding(.bottom, viewportBottomPadding)
        .contentShape(Rectangle())
        // Gestures attach outside scaleEffect so swipe directions remain un-mirrored.
        .onTapGesture {
            advanceOneRow(rows: rows, activeIndex: activeIndex)
        }
        .gesture(
            DragGesture(minimumDistance: 18, coordinateSpace: .local)
                .onEnded { value in
                    handleSwipe(translation: value.translation, rows: rows, activeIndex: activeIndex)
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("prompter.viewport")
        .accessibilityLabel(
            Self.viewportAccessibilityLabel(
                rows: rows,
                activeIndex: activeIndex,
                trailingCue: trailingCue
            )
        )
        .accessibilityHint("Double tap to advance one line.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                advanceOneRow(rows: rows, activeIndex: activeIndex)
            case .decrement:
                rewindOneRow(rows: rows, activeIndex: activeIndex)
            @unknown default:
                break
            }
        }
    }

    private func rowsStack(
        rows: [PrompterRow],
        activeIndex: Int,
        trailingCue: String?,
        fontSize: CGFloat,
        lineHeight: CGFloat,
        rowPitch: CGFloat,
        textWidth: CGFloat,
        viewportHeight: CGFloat
    ) -> some View {
        let lower = max(0, activeIndex - 2)
        let upper = min(rows.count - 1, activeIndex + 3)
        let activeCenterY = Self.activeCenterY(
            rows: rows,
            activeIndex: activeIndex,
            lineHeight: lineHeight,
            viewportHeight: viewportHeight
        )

        return ZStack(alignment: .top) {
            ForEach(rows[lower...upper]) { row in
                let delta = row.id - activeIndex
                let centerY = Self.rowCenterY(
                    for: row.id,
                    activeIndex: activeIndex,
                    activeCenterY: activeCenterY,
                    rows: rows,
                    rowPitch: rowPitch
                )
                rowView(
                    row: row,
                    delta: delta,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    textWidth: textWidth
                )
                .offset(y: centerY - lineHeight * 0.5)
                .transition(.identity)
            }

            if let trailingCue, upper == rows.count - 1 {
                let lastIndex = rows.count - 1
                let lastCenterY = Self.rowCenterY(
                    for: lastIndex,
                    activeIndex: activeIndex,
                    activeCenterY: activeCenterY,
                    rows: rows,
                    rowPitch: rowPitch
                )
                let delta = lastIndex - activeIndex
                cueBadge(trailingCue)
                    .opacity(delta <= 0 ? 1.0 : (delta == 1 ? 0.45 : 0.0))
                    .offset(y: lastCenterY + lineHeight * 0.5 + 4)
                    .transition(.identity)
            }
        }
        .frame(width: textWidth, height: viewportHeight, alignment: .top)
    }

    private func rowView(
        row: PrompterRow,
        delta: Int,
        fontSize: CGFloat,
        lineHeight: CGFloat,
        textWidth: CGFloat
    ) -> some View {
        let isActive = delta == 0

        return Text(row.text)
            .font(.system(size: fontSize))
            .fontWeight(isActive ? .semibold : .medium)
            .foregroundStyle(Self.rowColor(for: delta))
            .lineLimit(1)
            .allowsTightening(true)
            .minimumScaleFactor(0.72)
            .multilineTextAlignment(.center)
            .frame(width: textWidth, height: lineHeight, alignment: .center)
            .overlay(alignment: .top) {
                if let cue = row.cue {
                    cueBadge(cue)
                        .opacity(delta == 0 ? 1.0 : (delta == 1 ? 0.45 : 0.0))
                        .offset(y: -(Self.cueBadgeHeight + 2))
                }
            }
            .opacity(Self.rowOpacity(for: delta))
    }

    private func cueBadge(_ cue: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(WT.warn)
                .frame(width: 4, height: 4)
            Text(cue)
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(WT.warn)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 6)
        .frame(height: Self.cueBadgeHeight)
        .background(
            WT.warn.opacity(0.13),
            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
        )
    }

    private func emptySpokenLinesView(trailingCue: String?) -> some View {
        VStack(spacing: 6) {
            if let trailingCue {
                cueBadge(trailingCue)
            }
            Text("No spoken lines")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
        }
    }

    // MARK: - Status & Control Strip (Un-mirrored)

    @MainActor
    private func controlStrip(
        rows: [PrompterRow],
        activeIndex: Int,
        totalWords: Int
    ) -> some View {
        let clampedIndex = min(max(0, store.prompter.currentWordIndex), totalWords)
        let canRewind = !rows.isEmpty && clampedIndex > 0
        let hasPendingCue = store.prompter.pendingCue != nil
        let hasProgress = clampedIndex > 0 || hasPendingCue
        let label = statusText

        return HStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                    .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.prompter.isListening)
                    .animation(WT.motion(WT.quick, reduce: reduceMotion), value: hasPendingCue)

                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
            .accessibilityIdentifier("prompter.status")

            Spacer(minLength: 8)

            Text("\(clampedIndex)/\(totalWords)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 4)
                .accessibilityLabel("Word \(clampedIndex) of \(totalWords)")
                .accessibilityIdentifier("prompter.progress")

            Button {
                rewindOneRow(rows: rows, activeIndex: activeIndex)
            } label: {
                Image(systemName: "backward.end")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(canRewind ? WT.inkSecondary : WT.inkTertiary.opacity(0.45))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PrompterIconButtonStyle(reduceMotion: reduceMotion))
            .disabled(!canRewind)
            .accessibilityIdentifier("prompter.back")
            .accessibilityLabel("Previous line")

            Button {
                store.backend?.prompterReset()
                WT.hapticSelect()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(hasProgress ? WT.inkSecondary : WT.inkTertiary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PrompterIconButtonStyle(reduceMotion: reduceMotion))
            .accessibilityIdentifier("prompter.reset")
            .accessibilityLabel("Reset script to start")

            Button {
                WT.hapticSelect()
                onEdit()
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PrompterIconButtonStyle(reduceMotion: reduceMotion))
            .accessibilityIdentifier("prompter.edit")
            .accessibilityLabel("Edit script")
        }
        .padding(.leading, Self.horizontalInset)
        .frame(height: Self.controlStripHeight)
        .tint(WT.ink)
    }

    // MARK: - Actions

    @MainActor
    private func advanceOneRow(rows: [PrompterRow], activeIndex: Int) {
        guard rows.indices.contains(activeIndex) else { return }
        let activeRow = rows[activeIndex]
        let idx = max(0, store.prompter.currentWordIndex)
        let fallback = max(1, activeRow.wordRange.count)
        let delta: Int
        if activeIndex + 1 < rows.count {
            let nextStart = rows[activeIndex + 1].wordRange.lowerBound
            delta = nextStart > idx ? (nextStart - idx) : fallback
        } else {
            let remaining = activeRow.wordRange.upperBound - idx
            delta = remaining > 0 ? remaining : fallback
        }
        store.backend?.prompterStep(delta: delta)
        WT.hapticSelect()
    }

    @MainActor
    private func rewindOneRow(rows: [PrompterRow], activeIndex: Int) {
        guard !rows.isEmpty else { return }
        let idx = max(0, store.prompter.currentWordIndex)
        let targetIndex = max(0, min(activeIndex - 1, rows.count - 1))
        let targetRow = rows[targetIndex]
        let step: Int
        if idx > targetRow.wordRange.lowerBound {
            step = idx - targetRow.wordRange.lowerBound
        } else {
            step = max(1, targetRow.wordRange.count)
        }
        store.backend?.prompterStep(delta: -step)
        WT.hapticSelect()
    }

    @MainActor
    private func handleSwipe(translation: CGSize, rows: [PrompterRow], activeIndex: Int) {
        let dx = translation.width
        let dy = translation.height
        if abs(dx) >= abs(dy) {
            if dx > Self.swipeThreshold {
                rewindOneRow(rows: rows, activeIndex: activeIndex)
            } else if dx < -Self.swipeThreshold {
                advanceOneRow(rows: rows, activeIndex: activeIndex)
            }
        } else {
            if dy > Self.swipeThreshold {
                rewindOneRow(rows: rows, activeIndex: activeIndex)
            } else if dy < -Self.swipeThreshold {
                advanceOneRow(rows: rows, activeIndex: activeIndex)
            }
        }
    }

    // MARK: - Geometry & Status Helpers

    private var anchorAlignment: Alignment {
        if isOtherCameraMode {
            return .bottom
        }
        if isLandscape {
            return isLandscapeLeft ? .trailing : .leading
        }
        return .top
    }

    private var outerPadding: EdgeInsets {
        if isOtherCameraMode {
            return EdgeInsets(top: 0, leading: 12, bottom: 8, trailing: 12)
        }
        if isLandscape {
            return EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
        }
        return EdgeInsets(top: 6, leading: 12, bottom: 0, trailing: 12)
    }

    private var cardMaxWidth: CGFloat {
        if isOtherCameraMode {
            return 720
        }
        return isLandscape ? 356 : 460
    }

    private var maxViewportHeight: CGFloat {
        if isOtherCameraMode {
            return 110
        }
        return isLandscape ? 120 : 150
    }

    private var viewportTopPadding: CGFloat {
        (isOtherCameraMode || isLandscape) ? 6 : 8
    }

    private var viewportBottomPadding: CGFloat {
        4
    }

    @MainActor
    private var statusDotColor: Color {
        if store.prompter.pendingCue != nil {
            return WT.warn
        }
        if store.prompter.isListening {
            return WT.ok
        }
        return WT.inkTertiary
    }

    @MainActor
    private var statusText: String {
        if let note = Self.nonEmptyStatus(store.prompter.statusNote) {
            return note
        }
        if store.prompter.isListening {
            return "Listening"
        }
        return store.setup.script.move.rawValue.capitalized
    }

    private static func rowColor(for delta: Int) -> Color {
        delta <= 0 ? WT.ink : WT.inkSecondary
    }

    private static func rowOpacity(for delta: Int) -> Double {
        switch delta {
        case -1:
            return 0.28
        case 0:
            return 1.0
        case 1:
            return 0.62
        case 2:
            return 0.34
        default:
            return 0.0
        }
    }

    private static func activeRowIndex(in rows: [PrompterRow], currentWordIndex: Int) -> Int {
        guard !rows.isEmpty else { return 0 }
        if currentWordIndex <= 0 {
            return 0
        }
        let lastIndex = rows.count - 1
        if currentWordIndex >= rows[lastIndex].wordRange.upperBound {
            return lastIndex
        }

        var low = 0
        var high = lastIndex
        var matched = 0
        while low <= high {
            let mid = low + (high - low) / 2
            let range = rows[mid].wordRange
            if currentWordIndex < range.lowerBound {
                high = mid - 1
            } else if currentWordIndex >= range.upperBound {
                low = mid + 1
            } else {
                matched = mid
                break
            }
        }

        let row = rows[matched]
        let count = row.wordRange.count
        if count > 0, matched < lastIndex {
            let spoken = currentWordIndex - row.wordRange.lowerBound
            if Double(spoken) / Double(count) > 0.55 {
                return matched + 1
            }
        }
        return matched
    }

    private static func activeCenterY(
        rows: [PrompterRow],
        activeIndex: Int,
        lineHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> CGFloat {
        let activeHasCue = rows[activeIndex].cue != nil
        let topSafe: CGFloat = activeHasCue ? (cueAllowance + 6) : 7
        let bottomSafe: CGFloat = 7
        let minCenter = lineHeight * 0.5 + topSafe
        let maxCenter = viewportHeight - lineHeight * 0.5 - bottomSafe

        let desired: CGFloat
        if rows.count == 1 {
            desired = viewportHeight * 0.5 + (activeHasCue ? 6 : 0)
        } else if activeIndex == 0 {
            desired = minCenter
        } else {
            desired = viewportHeight * 0.46 + (activeHasCue ? 6 : 0)
        }

        guard minCenter <= maxCenter else {
            return viewportHeight * 0.5
        }
        return min(maxCenter, max(minCenter, desired))
    }

    private static func rowCenterY(
        for index: Int,
        activeIndex: Int,
        activeCenterY: CGFloat,
        rows: [PrompterRow],
        rowPitch: CGFloat
    ) -> CGFloat {
        if index == activeIndex {
            return activeCenterY
        }
        var y = activeCenterY
        var cursor = activeIndex
        if index < activeIndex {
            while cursor > index {
                let extra = rows[cursor].cue != nil ? cueAllowance : 0
                y -= (rowPitch + extra)
                cursor -= 1
            }
        } else {
            while cursor < index {
                cursor += 1
                let extra = rows[cursor].cue != nil ? cueAllowance : 0
                y += (rowPitch + extra)
            }
        }
        return y
    }

    private static func viewportAccessibilityLabel(
        rows: [PrompterRow],
        activeIndex: Int,
        trailingCue: String?
    ) -> String {
        guard rows.indices.contains(activeIndex) else {
            if let trailingCue {
                return "Cue \(trailingCue). No spoken lines."
            }
            return "No spoken lines."
        }
        let row = rows[activeIndex]
        var label = row.cue.map { "Cue \($0). \(row.text)" } ?? row.text
        if activeIndex == rows.count - 1, let trailingCue {
            label += " Cue \(trailingCue)."
        }
        return label
    }

    private static func nonEmptyStatus(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func nonEmptyStatus(_ value: String?) -> String? {
        guard let value else { return nil }
        return nonEmptyStatus(value)
    }
}

// MARK: - Cached Line Layout

private struct PrompterRow: Identifiable, Equatable {
    let id: Int
    let text: String
    let wordRange: Range<Int>
    let cue: String?
}

private final class PrompterLayoutCache {
    struct Key: Hashable {
        let script: String
        let widthBucket: Int
        let fontSize: Int

        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.widthBucket == rhs.widthBucket
                && lhs.fontSize == rhs.fontSize
                && lhs.script == rhs.script
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(widthBucket)
            hasher.combine(fontSize)
            hasher.combine(script)
        }
    }

    struct FontMetrics {
        let font: UIFont
        let lineHeight: CGFloat
    }

    private var cachedKey: Key?
    private var cachedRows: [PrompterRow] = []
    private(set) var trailingCue: String?
    private(set) var revision: Int = 0

    private var cachedMetricsFontSize: Int?
    private var cachedMetrics: FontMetrics?

    func metrics(for fontSize: Int) -> FontMetrics {
        if cachedMetricsFontSize == fontSize, let cachedMetrics {
            return cachedMetrics
        }
        let font = UIFont.systemFont(ofSize: CGFloat(fontSize), weight: .semibold)
        let computed = FontMetrics(font: font, lineHeight: font.lineHeight.rounded(.up))
        cachedMetricsFontSize = fontSize
        cachedMetrics = computed
        return computed
    }

    func makeKey(script: String, availableWidth: CGFloat, fontSize: Int) -> Key {
        let safeWidth = availableWidth.isFinite ? availableWidth : 120
        let widthBucket = max(120, Int((safeWidth / 4).rounded()) * 4)
        return Key(script: script, widthBucket: widthBucket, fontSize: fontSize)
    }

    func rows(for key: Key) -> [PrompterRow] {
        if cachedKey == key {
            return cachedRows
        }
        let font = metrics(for: key.fontSize).font
        // Reserve margin for 4 pt bucket rounding and minor subpixel tracking variance.
        let measureWidth = max(CGFloat(60), CGFloat(key.widthBucket) - 8)
        let built = Self.buildRows(script: key.script, font: font, maxWidth: measureWidth)
        cachedKey = key
        cachedRows = built.rows
        trailingCue = built.trailingCue
        revision &+= 1
        return built.rows
    }

    private static func buildRows(
        script: String,
        font: UIFont,
        maxWidth: CGFloat
    ) -> (rows: [PrompterRow], trailingCue: String?) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        var rows: [PrompterRow] = []
        var wordCursor = 0
        var pendingCue: String?

        func appendPendingCue(_ rawName: String) {
            let cue = rawName.uppercased()
            guard !cue.isEmpty else { return }
            if let existing = pendingCue {
                pendingCue = "\(existing) · \(cue)"
            } else {
                pendingCue = cue
            }
        }

        // Parse each line with PrompterEngine.parseScript (which rejects multi-line cues)
        // so overlay display words and wordRange indices stay strictly aligned with the engine.
        let paragraphs = script.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for paragraph in paragraphs {
            let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                continue
            }

            let parsed = PrompterEngine.parseScript(String(paragraph))
            var cueCursor = 0

            var lineText = ""
            var lineStart = wordCursor
            var lineCount = 0

            func flushLine() {
                guard lineCount > 0 else { return }
                rows.append(
                    PrompterRow(
                        id: rows.count,
                        text: lineText,
                        wordRange: lineStart..<(lineStart + lineCount),
                        cue: pendingCue
                    )
                )
                pendingCue = nil
                lineText = ""
                lineCount = 0
            }

            for (localIndex, word) in parsed.displayWords.enumerated() {
                if cueCursor < parsed.cues.count, parsed.cues[cueCursor].wordIndex <= localIndex {
                    // Break before inline cues so the badge renders right above the triggered word.
                    flushLine()
                    while cueCursor < parsed.cues.count, parsed.cues[cueCursor].wordIndex <= localIndex {
                        appendPendingCue(parsed.cues[cueCursor].name)
                        cueCursor += 1
                    }
                }

                if lineCount == 0 {
                    lineText = word
                    lineStart = wordCursor
                    lineCount = 1
                } else {
                    let candidate = lineText + " " + word
                    let candidateWidth = (candidate as NSString).size(withAttributes: attributes).width
                    if candidateWidth <= maxWidth {
                        lineText = candidate
                        lineCount += 1
                    } else {
                        flushLine()
                        lineText = word
                        lineStart = wordCursor
                        lineCount = 1
                    }
                }
                wordCursor += 1
            }

            flushLine()

            while cueCursor < parsed.cues.count {
                appendPendingCue(parsed.cues[cueCursor].name)
                cueCursor += 1
            }
        }

        return (rows, pendingCue)
    }
}

// MARK: - Button Style

private struct PrompterIconButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.45 : 1.0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1.0)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: configuration.isPressed)
    }
}
