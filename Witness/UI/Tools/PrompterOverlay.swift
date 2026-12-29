import SwiftUI
import UIKit

/// The teleprompter card. It hugs its own height and sits next to the front lens, so reading looks like eye contact.
struct PrompterOverlay: View {
    let store: WitnessStore
    @Binding var showControls: Bool
    let isOtherCameraMode: Bool
    let isLandscape: Bool
    let isLandscapeLeft: Bool
    let onOpenScript: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var resume = PrompterResume()

    /// Width of the card when it is tucked beside the lens in landscape.
    static let landscapeCardWidth: CGFloat = 352
    private static let portraitCardWidth: CGFloat = 420
    private static let landscapeControlsWidth: CGFloat = 272
    private static let cardSpacing: CGFloat = 8
    private static let stripHeight: CGFloat = 44
    private static let dividerHeight: CGFloat = 0.5

    private static func headerHeight(isLandscape: Bool) -> CGFloat { isLandscape ? 36 : 40 }

    /// Full height of the card without the Aa controls, so the viewfinder can keep the second camera clear of it.
    static func cardHeight(textSize: Double, isLandscape: Bool, isOtherCameraMode: Bool = false) -> CGFloat {
        let metrics = PrompterMetrics(
            textSize: textSize,
            isLandscape: isLandscape,
            isOtherCameraMode: isOtherCameraMode
        )
        return headerHeight(isLandscape: isLandscape) + metrics.viewportHeight + dividerHeight + stripHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            if store.prompter.script.allSatisfy(\.isWhitespace) {
                if !isLocked { chooseScript }
            } else {
                deck
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .onChange(of: showControls, initial: true) { _, isShown in
            guard isShown else { return }
            Task { await store.backend?.refreshSpeechModelStatus() }
        }
        .onChange(of: store.phase) { _, phase in
            guard showControls else { return }
            switch phase {
            case .countdown, .recording:
                withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) { showControls = false }
            default:
                break
            }
        }
        .onDisappear { resume.finishNow(store) }
    }

    /// A take is starting, rolling or being saved, so the script must stay put.
    private var isLocked: Bool { store.phase.isBusy }

    // MARK: - No Script Yet

    private var chooseScript: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: Self.cardSpacing) {
                GlassTextButton(title: "Choose Script", id: "prompter.choose") {
                    WT.hapticSelect()
                    onOpenScript()
                }
                GlassCircleButton(symbol: "xmark", label: "Close script", id: "prompter.close", action: close)
            }
        }
    }

    // MARK: - Card and Controls

    private var deck: some View {
        // The controls open away from the lens, so the text never moves while they are up.
        let controlsFirst = isOtherCameraMode ? !isLandscape : (isLandscape && isLandscapeLeft)
        let layout = isLandscape
            ? AnyLayout(HStackLayout(alignment: .top, spacing: Self.cardSpacing))
            : AnyLayout(VStackLayout(spacing: Self.cardSpacing))
        return GlassEffectContainer(spacing: 0) {
            layout {
                if showControls && controlsFirst { controls }
                card
                    .layoutPriority(isLandscape ? 1 : 0)
                if showControls && !controlsFirst { controls }
            }
        }
    }

    private var cardMaxWidth: CGFloat {
        if isOtherCameraMode { return 720 }
        return isLandscape ? Self.landscapeCardWidth : Self.portraitCardWidth
    }

    private var card: some View {
        let metrics = PrompterMetrics(
            textSize: store.setup.script.size,
            isLandscape: isLandscape,
            isOtherCameraMode: isOtherCameraMode
        )
        return VStack(spacing: 0) {
            header
            PrompterViewport(store: store, metrics: metrics, resume: resume)
                .frame(height: metrics.viewportHeight)
            Rectangle()
                .fill(WT.hairlineSoft)
                .frame(height: Self.dividerHeight)
            strip
        }
        .frame(maxWidth: cardMaxWidth)
        .modifier(PrompterSurface(isOtherCameraMode: isOtherCameraMode))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("prompter.overlay")
    }

    private var controls: some View {
        PrompterControls(store: store, isLandscape: isLandscape, scrollsWhenTight: !isOtherCameraMode)
            .frame(
                minWidth: isLandscape ? 244 : nil,
                idealWidth: isLandscape ? Self.landscapeControlsWidth : nil,
                maxWidth: isLandscape ? Self.landscapeControlsWidth : cardMaxWidth
            )
            .modifier(PrompterSurface(isOtherCameraMode: isOtherCameraMode))
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("prompter.controls_panel")
    }

    private func close() {
        resume.cancel()
        WT.hapticSelect()
        onClose()
    }

    // MARK: - Header

    private var header: some View {
        let height = Self.headerHeight(isLandscape: isLandscape)
        let script = store.activeScript
        return HStack(spacing: 0) {
            Button {
                WT.hapticSelect()
                onOpenScript()
            } label: {
                HStack(spacing: 8) {
                    Text(script?.title ?? "Script")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if script != nil {
                        Text("Take \(store.activeScriptNextTakeNumber)")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.white.opacity(0.14), in: .capsule)
                    }
                }
                .padding(.leading, PrompterMetrics.textInset)
                .padding(.trailing, isLocked ? PrompterMetrics.textInset : 0)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PrompterButtonStyle())
            .disabled(isLocked)
            .accessibilityHint(isLocked ? "" : "Opens this script")
            .accessibilityIdentifier("prompter.script")

            if !isLocked {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(width: WT.hitMin, height: height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PrompterButtonStyle())
                .accessibilityLabel("Close script")
                .accessibilityIdentifier("prompter.close")
                .transition(.opacity)
            }
        }
        .frame(height: height)
    }

    // MARK: - Bottom Strip

    private var strip: some View {
        let prompter = store.prompter
        let isPlaying = prompter.isRunning && !prompter.isPaused
        return HStack(spacing: 0) {
            if prompter.beats.count >= 2 {
                let menu = PrompterBeatMenu(beats: prompter.beats, activeIndex: prompter.activeBeatIndex) { beat in
                    resume.cancel()
                    WT.hapticSelect()
                    store.backend?.prompterSeek(wordIndex: beat.wordIndex)
                }
                .equatable()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        PrompterStatus(store: store)
                        menu.fixedSize(horizontal: true, vertical: false)
                    }
                    HStack(spacing: 0) {
                        PrompterStatus(store: store, compact: true)
                        menu
                    }
                }
                .layoutPriority(1)
            } else {
                PrompterStatus(store: store)
            }

            Spacer(minLength: 4)

            stripButton("arrow.counterclockwise", label: "Restart script", id: "prompter.reset") {
                resume.cancel()
                WT.hapticSelect()
                store.backend?.prompterReset()
            }
            stripButton(
                isPlaying ? "pause.fill" : "play.fill",
                label: isPlaying ? "Pause script" : "Play script",
                id: "prompter.play_pause"
            ) {
                resume.cancel()
                WT.hapticSelect()
                store.backend?.prompterTogglePlayPause()
            }
            stripButton(
                "textformat.size",
                label: "Script controls",
                id: "prompter.controls",
                isOn: showControls
            ) {
                WT.hapticSelect()
                withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) { showControls.toggle() }
            }
        }
        .padding(.leading, PrompterMetrics.textInset)
        .padding(.trailing, 4)
        .frame(height: Self.stripHeight)
    }

    private func stripButton(
        _ symbol: String,
        label: String,
        id: String,
        isOn: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(isOn ? 1 : 0.86))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 32, height: 32)
                .background(Color.white.opacity(isOn ? 0.18 : 0), in: .circle)
                .frame(width: WT.hitMin, height: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(PrompterButtonStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

// MARK: - Sizes

private struct PrompterMetrics: Equatable {
    static let textInset: CGFloat = 16
    static let fade: CGFloat = 18
    /// Where the first line starts at the top of the script, just clear of the fade.
    static let topPadding: CGFloat = 16

    let fontSize: CGFloat
    let lineHeight: CGFloat
    let rowPitch: CGFloat
    let viewportHeight: CGFloat
    /// The reading line, measured from the top of the viewport. High up, close to the lens.
    let eyeLine: CGFloat

    init(textSize: Double, isLandscape: Bool, isOtherCameraMode: Bool) {
        let size = textSize.isFinite ? min(56, max(18, textSize.rounded())) : 26
        fontSize = CGFloat(size)
        lineHeight = UIFont.systemFont(ofSize: fontSize, weight: .semibold).lineHeight.rounded(.up)
        rowPitch = lineHeight + max(3, (lineHeight * 0.14).rounded())
        viewportHeight = if isOtherCameraMode {
            min(138, max(116, (rowPitch * 3.4).rounded()))
        } else if isLandscape {
            min(138, max(116, (rowPitch * 3.3).rounded()))
        } else {
            min(176, max(148, (rowPitch * 4.4).rounded()))
        }
        // Auto-Scroll drifts half a row either side of the line, so leave that much room under the fade.
        let clearOfFade = Self.topPadding + lineHeight / 2 + rowPitch * 0.35
        eyeLine = min(viewportHeight / 2, max(viewportHeight * 0.30, clearOfFade))
    }
}

// MARK: - Surface

/// Glass with a dark wash inside it, so white text holds up over a bright window.
private struct PrompterSurface: ViewModifier {
    let isOtherCameraMode: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        if isOtherCameraMode {
            content
                .background(Color.black.opacity(0.88))
                .clipShape(shape)
                .overlay {
                    shape
                        .strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
                        .allowsHitTesting(false)
                }
                .contentShape(shape)
        } else {
            content
                .background(Color.black.opacity(0.42))
                .clipShape(shape)
                .contentShape(shape)
                .glassEffect(WT.chromeGlass, in: shape)
        }
    }
}

/// Dims on press only. A disabled title must stay readable during a take.
private struct PrompterButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.45 : 1)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: configuration.isPressed)
    }
}

// MARK: - Resume After a Drag

/// Starts the script again shortly after a drag, unless something else happens first.
@MainActor
private final class PrompterResume {
    private var task: Task<Void, Never>?

    var isPending: Bool { task != nil }

    func schedule(_ store: WitnessStore) {
        cancel()
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            self?.finishNow(store)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    /// Resumes at once if a resume was due. Rotating mid-take must not leave the script paused.
    func finishNow(_ store: WitnessStore) {
        guard isPending else { return }
        cancel()
        if store.prompter.isRunning { store.backend?.prompterSetPaused(false) }
    }
}

// MARK: - Scrolling Text

private struct PrompterViewport: View {
    let store: WitnessStore
    let metrics: PrompterMetrics
    let resume: PrompterResume

    private struct Pose: Equatable {
        var scroll: CGFloat = 0
        /// Reading line on screen. It only leaves its resting place at the very top of a script.
        var eye: CGFloat = 0
    }

    private struct Target: Equatable {
        var pose: Pose
        var revision: Int
        var isGliding: Bool
    }

    private struct Scrub {
        var startScroll: CGFloat
        var baseTranslation: CGFloat
        var startRow: Int?
        var row: Int?
        var wasPlaying: Bool
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cache = PrompterLayoutCache()
    @State private var pose = Pose()
    @State private var placedRevision = -1
    @State private var scrub: Scrub?
    @State private var jumpCount = 0
    @GestureState private var isTouching = false

    /// Auto-Scroll moves all the time. Voice moves line by line, as each line is spoken.
    private var followsPace: Bool {
        store.setup.script.move != .voice || store.prompter.isUsingAutoFallback
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(80, proxy.size.width - PrompterMetrics.textInset * 2)
            let layout = cache.layout(script: store.prompter.script, width: width, metrics: metrics)
            text(layout, width: width)
        }
        .onDisappear {
            if scrub?.wasPlaying == true { store.backend?.prompterSetPaused(false) }
            scrub = nil
        }
    }

    private func text(_ layout: PrompterLayout, width: CGFloat) -> some View {
        let prompter = store.prompter
        let restingRow = layout.rowIndex(forWord: prompter.currentWordIndex)
        let activeRow = scrub?.row ?? restingRow
        let activeWord = activeRow == restingRow
            ? prompter.currentWordIndex
            : activeRow.map { layout.rows[$0].words.lowerBound } ?? 0
        let isWaiting = scrub == nil && !prompter.isRunning && prompter.currentWordIndex == 0
        let target = restingTarget(layout)

        return ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                ForEach(visibleRows(layout)) { row in
                    rowView(row, activeRow: activeRow, activeWord: activeWord, isWaiting: isWaiting, width: width)
                }
            }
            .offset(x: PrompterMetrics.textInset, y: PrompterMetrics.topPadding - pose.scroll)
            .id(jumpCount)
            .transition(.opacity)

            if !layout.spokenRows.isEmpty {
                Capsule()
                    .fill(Color.white.opacity(0.40))
                    .frame(width: 2, height: 14)
                    .offset(x: 6, y: pose.eye - 7)
            }
        }
        .frame(
            width: width + PrompterMetrics.textInset * 2,
            height: metrics.viewportHeight,
            alignment: .topLeading
        )
        .scaleEffect(x: store.setup.script.mirrored ? -1 : 1, y: 1)
        .mask { fadeMask }
        .clipped()
        .contentShape(Rectangle())
        .gesture(scrubGesture(layout))
        .onChange(of: isTouching) { _, touching in
            // Also runs when the system takes the touch away, which never reaches onEnded.
            if !touching { endScrub(layout) }
        }
        .onChange(of: target, initial: true) { _, next in
            if scrub == nil { move(to: next) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(activeRow.map { layout.rows[$0].spokenText } ?? "No spoken lines")
        .accessibilityHint("Swipe up or down to change line")
        .accessibilityAdjustableAction { direction in
            guard let restingRow, let place = layout.spokenRows.firstIndex(of: restingRow) else { return }
            let next = direction == .increment ? place + 1 : place - 1
            guard layout.spokenRows.indices.contains(next) else { return }
            seek(to: layout.rows[layout.spokenRows[next]].words.lowerBound)
        }
        .accessibilityIdentifier("prompter.viewport")
    }

    private var fadeMask: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                .frame(height: PrompterMetrics.fade)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: PrompterMetrics.fade)
            Color.clear
                .frame(height: 8)
        }
    }

    // MARK: Rows

    /// One spare viewport above and below covers every animated move. Longer moves cross-fade.
    private func visibleRows(_ layout: PrompterLayout) -> ArraySlice<PrompterRow> {
        let top = pose.scroll - PrompterMetrics.topPadding - metrics.viewportHeight
        let bottom = pose.scroll + metrics.viewportHeight * 2
        return layout.rows(from: top, to: bottom)
    }

    @ViewBuilder
    private func rowView(
        _ row: PrompterRow,
        activeRow: Int?,
        activeWord: Int,
        isWaiting: Bool,
        width: CGFloat
    ) -> some View {
        let tone: PrompterRowText.Tone = if isWaiting {
            row.id == activeRow ? .first : .waiting
        } else if let activeRow, row.id == activeRow {
            .active(word: activeWord)
        } else {
            row.id < (activeRow ?? 0) ? .spoken : .upcoming
        }
        let text = PrompterRowText(row: row, tone: tone, fontSize: metrics.fontSize, width: width)
            .equatable()

        if row.kind == .heading {
            text
                .contentShape(Rectangle().inset(by: -12))
                .onTapGesture { seek(to: row.words.lowerBound) }
                .offset(y: row.y)
                .transition(.identity)
        } else {
            text
                .offset(y: row.y)
                .transition(.identity)
        }
    }

    private func seek(to word: Int) {
        resume.cancel()
        WT.hapticSelect()
        store.backend?.prompterSeek(wordIndex: word)
    }

    // MARK: Movement

    private func restingTarget(_ layout: PrompterLayout) -> Target {
        let prompter = store.prompter
        let center = followsPace
            ? layout.glidingCenter(at: prompter.wordProgress)
            : layout.rowIndex(forWord: prompter.currentWordIndex).map { layout.rows[$0].centerY } ?? 0
        let scroll = scrollOffset(forCenter: center)
        return Target(
            pose: Pose(scroll: scroll, eye: center + PrompterMetrics.topPadding - scroll),
            revision: layout.revision,
            isGliding: followsPace && prompter.isRunning && !prompter.isPaused
        )
    }

    private func scrollOffset(forCenter center: CGFloat) -> CGFloat {
        max(0, center + PrompterMetrics.topPadding - metrics.eyeLine)
    }

    private func move(to target: Target) {
        if placedRevision != target.revision {
            // New text, size or width: put the line straight back on the reading line.
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) {
                placedRevision = target.revision
                pose = target.pose
            }
            return
        }
        let distance = abs(target.pose.scroll - pose.scroll)
        if distance > metrics.viewportHeight {
            withAnimation(.easeOut(duration: 0.18)) {
                jumpCount += 1
                pose = target.pose
            }
        } else if target.isGliding, distance < metrics.rowPitch * 0.6 {
            // Bridges the gap between two pace updates, so the glide runs at the display's own rate.
            withAnimation(.linear(duration: 0.05)) { pose = target.pose }
        } else {
            withAnimation(WT.motion(.spring(duration: 0.28, bounce: 0), reduce: reduceMotion)) {
                pose = target.pose
            }
        }
    }

    // MARK: Drag to Scrub

    private func scrubGesture(_ layout: PrompterLayout) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .updating($isTouching) { _, state, _ in state = true }
            .onChanged { value in
                guard !layout.spokenRows.isEmpty else { return }
                var current = scrub ?? beginScrub(layout, translation: value.translation.height)
                let travel = value.translation.height - current.baseTranslation
                let scroll = min(max(0, current.startScroll - travel), maxScroll(layout))
                current.row = nearestRow(layout, scroll: scroll)
                scrub = current
                pose = Pose(scroll: scroll, eye: eyeLine(layout, scroll: scroll))
            }
            .onEnded { _ in endScrub(layout) }
    }

    private func beginScrub(_ layout: PrompterLayout, translation: CGFloat) -> Scrub {
        let isPlaying = store.prompter.isRunning && !store.prompter.isPaused
        let wasPlaying = isPlaying || resume.isPending
        resume.cancel()
        if isPlaying { store.backend?.prompterSetPaused(true) }
        let row = layout.rowIndex(forWord: store.prompter.currentWordIndex)
        return Scrub(
            startScroll: pose.scroll,
            baseTranslation: translation,
            startRow: row,
            row: row,
            wasPlaying: wasPlaying
        )
    }

    private func endScrub(_ layout: PrompterLayout) {
        guard let ended = scrub else { return }
        scrub = nil
        // A nudge that stays on the same line keeps the reader's exact word.
        if let row = ended.row, row != ended.startRow, layout.rows.indices.contains(row) {
            store.backend?.prompterSeek(wordIndex: layout.rows[row].words.lowerBound)
            let scroll = scrollOffset(forCenter: layout.rows[row].centerY)
            settle(Pose(scroll: scroll, eye: layout.rows[row].centerY + PrompterMetrics.topPadding - scroll))
        } else {
            settle(restingTarget(layout).pose)
        }
        if ended.wasPlaying { resume.schedule(store) }
    }

    private func settle(_ next: Pose) {
        withAnimation(WT.motion(.spring(duration: 0.28, bounce: 0), reduce: reduceMotion)) { pose = next }
    }

    private func maxScroll(_ layout: PrompterLayout) -> CGFloat {
        layout.spokenRows.last.map { scrollOffset(forCenter: layout.rows[$0].centerY) } ?? 0
    }

    private func nearestRow(_ layout: PrompterLayout, scroll: CGFloat) -> Int? {
        layout.spokenRows.min {
            abs(scrollOffset(forCenter: layout.rows[$0].centerY) - scroll)
                < abs(scrollOffset(forCenter: layout.rows[$1].centerY) - scroll)
        }
    }

    /// Slides from the first line to the resting reading line over the first row of travel.
    private func eyeLine(_ layout: PrompterLayout, scroll: CGFloat) -> CGFloat {
        guard let first = layout.spokenRows.first else { return metrics.eyeLine }
        let start = min(metrics.eyeLine, layout.rows[first].centerY + PrompterMetrics.topPadding)
        return start + (metrics.eyeLine - start) * min(1, scroll / metrics.rowPitch)
    }
}

// MARK: - One Row of Text

private struct PrompterRowText: View, Equatable {
    enum Tone: Equatable {
        /// Before the script starts: the opening line, then everything after it.
        case first, waiting
        case spoken, upcoming
        case active(word: Int)
    }

    let row: PrompterRow
    let tone: Tone
    let fontSize: CGFloat
    let width: CGFloat

    nonisolated static func == (lhs: PrompterRowText, rhs: PrompterRowText) -> Bool {
        lhs.tone == rhs.tone && lhs.fontSize == rhs.fontSize && lhs.width == rhs.width && lhs.row == rhs.row
    }

    var body: some View {
        Text(styled)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .allowsTightening(true)
            .truncationMode(.tail)
            .frame(width: width, height: row.height, alignment: .leading)
    }

    private var styled: AttributedString {
        if row.kind == .heading {
            var title = AttributedString(row.spokenText.uppercased())
            title.swiftUI.font = PrompterLayout.headingFont
            title.swiftUI.kern = 0.6
            title.swiftUI.foregroundColor = Color.white.opacity(0.55)
            return title
        }
        let wordFont = Font.system(size: fontSize, weight: .semibold)
        let cueFont = Font.system(size: PrompterLayout.cueSize(for: fontSize), weight: .medium).italic()
        var line = AttributedString()
        var wordIndex = row.words.lowerBound
        for (place, piece) in row.pieces.enumerated() {
            var run: AttributedString
            let space = place == 0 ? "" : " "
            switch piece {
            case .word(let word):
                run = AttributedString(space + word)
                run.swiftUI.font = wordFont
                run.swiftUI.foregroundColor = Color.white.opacity(opacity(ofWord: wordIndex))
                wordIndex += 1
            case .cue(let text):
                run = AttributedString(space + text)
                run.swiftUI.font = cueFont
                run.swiftUI.foregroundColor = Color.white.opacity(tone == .spoken ? 0.30 : 0.48)
            }
            line.append(run)
        }
        return line
    }

    private func opacity(ofWord index: Int) -> Double {
        switch tone {
        case .first: 0.96
        case .waiting: 0.72
        case .spoken: 0.38
        case .upcoming: 0.62
        case .active(let word): index < word ? 0.38 : (index == word ? 1 : 0.90)
        }
    }
}

// MARK: - Text Layout

private struct PrompterRow: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case heading, cue, spoken }
    enum Piece: Equatable, Sendable { case word(String), cue(String) }

    let id: Int
    let kind: Kind
    let pieces: [Piece]
    /// Spoken words on this row. Empty for headings and cues, where it marks the next word.
    let words: Range<Int>
    let y: CGFloat
    let height: CGFloat

    var centerY: CGFloat { y + height / 2 }

    var spokenText: String {
        pieces.compactMap { if case .word(let word) = $0 { word } else { nil } }.joined(separator: " ")
    }
}

private struct PrompterLayout {
    static let headingFont = Font.system(size: 12, weight: .semibold)
    static func cueSize(for fontSize: CGFloat) -> CGFloat { max(13, (fontSize * 0.62).rounded()) }

    var rows: [PrompterRow] = []
    /// Positions in rows that hold spoken words.
    var spokenRows: [Int] = []
    var revision = 0

    /// The row holding a word. Past the end, the last row stays active.
    func rowIndex(forWord word: Int) -> Int? {
        guard !spokenRows.isEmpty else { return nil }
        var low = 0
        var high = spokenRows.count - 1
        while low < high {
            let mid = (low + high) / 2
            if word >= rows[spokenRows[mid]].words.upperBound { low = mid + 1 } else { high = mid }
        }
        return spokenRows[low]
    }

    /// Continuous height for a fractional word position. Each row sits exactly on the reading line at its middle word.
    func glidingCenter(at progress: Double) -> CGFloat {
        guard let first = spokenRows.first, let last = spokenRows.last else { return 0 }
        func middle(_ row: Int) -> Double {
            Double(rows[row].words.lowerBound) + Double(rows[row].words.count) / 2
        }
        guard progress.isFinite, progress > middle(first) else { return rows[first].centerY }
        guard progress < middle(last) else { return rows[last].centerY }
        var low = 0
        var high = spokenRows.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if middle(spokenRows[mid]) <= progress { low = mid } else { high = mid }
        }
        let from = spokenRows[low]
        let to = spokenRows[high]
        let part = (progress - middle(from)) / max(0.001, middle(to) - middle(from))
        return rows[from].centerY + (rows[to].centerY - rows[from].centerY) * CGFloat(part)
    }

    func rows(from top: CGFloat, to bottom: CGFloat) -> ArraySlice<PrompterRow> {
        var low = 0
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].y + rows[mid].height < top { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < rows.count, rows[end].y <= bottom { end += 1 }
        return rows[low..<end]
    }
}

/// Keeps the parsed and wrapped script, so pace updates never parse or measure anything.
@MainActor
private final class PrompterLayoutCache {
    private var script: String?
    private var document = ParsedScriptDocument.empty
    private var width: CGFloat = 0
    private var fontSize: CGFloat = 0
    private var cached = PrompterLayout()

    func layout(script: String, width rawWidth: CGFloat, metrics: PrompterMetrics) -> PrompterLayout {
        let width = rawWidth.rounded(.down)
        let isSameScript = self.script == script
        if isSameScript, self.width == width, fontSize == metrics.fontSize { return cached }
        if !isSameScript { document = ScriptDocumentParser.parse(script) }
        self.script = script
        self.width = width
        fontSize = metrics.fontSize
        var next = Self.build(document, width: width, metrics: metrics)
        next.revision = cached.revision + 1
        cached = next
        return next
    }

    private static func build(
        _ document: ParsedScriptDocument,
        width: CGFloat,
        metrics: PrompterMetrics
    ) -> PrompterLayout {
        let wordFont = UIFont.systemFont(ofSize: metrics.fontSize, weight: .semibold)
        let cueFont = UIFont.systemFont(ofSize: PrompterLayout.cueSize(for: metrics.fontSize), weight: .medium)
        let cueHeight = (cueFont.lineHeight + 2).rounded(.up)
        let rowGap = metrics.rowPitch - metrics.lineHeight
        let paragraphGap = (metrics.lineHeight * 0.28).rounded()
        // A little slack for kerning across spaces, so a full row never has to shrink.
        let limit = width - 3

        var wordWidths: [String: CGFloat] = [:]
        var cueWidths: [String: CGFloat] = [:]
        func measure(_ text: String, _ font: UIFont, _ widths: inout [String: CGFloat]) -> CGFloat {
            if let known = widths[text] { return known }
            let size = (text as NSString).size(withAttributes: [.font: font]).width
            widths[text] = size
            return size
        }
        let wordSpace = measure(" ", wordFont, &wordWidths)
        let cueSpace = measure(" ", cueFont, &cueWidths)

        var layout = PrompterLayout()
        var y: CGFloat = 0

        func add(_ kind: PrompterRow.Kind, _ pieces: [PrompterRow.Piece], _ words: Range<Int>, _ height: CGFloat) {
            if kind == .spoken { layout.spokenRows.append(layout.rows.count) }
            layout.rows.append(PrompterRow(
                id: layout.rows.count,
                kind: kind,
                pieces: pieces,
                words: words,
                y: y,
                height: height
            ))
            y += height + (kind == .heading ? 4 : rowGap)
        }

        for paragraph in document.paragraphs {
            if !layout.rows.isEmpty, layout.rows.last?.kind != .heading {
                y += paragraph.isHeading ? 12 : paragraphGap
            }

            var pieces: [PrompterRow.Piece] = []
            var lineWidth: CGFloat = 0
            var lineStart = paragraph.startWordIndex
            var wordCount = 0

            func breakLine() {
                guard !pieces.isEmpty else { return }
                add(
                    wordCount > 0 ? .spoken : .cue,
                    pieces,
                    lineStart..<(lineStart + wordCount),
                    wordCount > 0 ? metrics.lineHeight : cueHeight
                )
                pieces = []
                lineWidth = 0
                lineStart += wordCount
                wordCount = 0
            }

            func place(_ piece: PrompterRow.Piece, width pieceWidth: CGFloat, space: CGFloat) {
                if !pieces.isEmpty, lineWidth + space + pieceWidth > limit { breakLine() }
                lineWidth += (pieces.isEmpty ? 0 : space) + pieceWidth
                pieces.append(piece)
                if case .word = piece { wordCount += 1 }
            }

            for segment in paragraph.segments {
                switch segment {
                case .heading(_, let title, let wordIndex):
                    add(.heading, [.word(title)], wordIndex..<wordIndex, 18)
                case .cue(let text, _, _):
                    for part in "[\(text)]".split(whereSeparator: \.isWhitespace) {
                        let part = String(part)
                        place(.cue(part), width: measure(part, cueFont, &cueWidths), space: cueSpace)
                    }
                case .spoken(let words, _):
                    for word in words {
                        place(.word(word), width: measure(word, wordFont, &wordWidths), space: wordSpace)
                    }
                }
            }
            breakLine()
        }
        return layout
    }
}

// MARK: - Status

private struct PrompterStatus: View {
    let store: WitnessStore
    var compact = false

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(dot)
                .frame(width: 6, height: 6)
            Text(label(compact: compact))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.70))
                .lineLimit(1)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label(compact: false))
        .accessibilityIdentifier("prompter.status")
    }

    private var dot: Color {
        let prompter = store.prompter
        guard !prompter.isPaused else { return .white.opacity(0.35) }
        if prompter.isListening { return WT.ok }
        return prompter.isRunning ? WT.ink : .white.opacity(0.35)
    }

    private func label(compact: Bool) -> String {
        let prompter = store.prompter
        if prompter.isRunning && prompter.isPaused { return "Paused" }
        if prompter.isListening { return "Listening" }
        if scrollsByPace {
            let pace = "\(Int(store.setup.script.pace.rounded())) WPM"
            return compact ? pace : "Auto · \(pace)"
        }
        return "Voice"
    }

    /// Says what will really happen: Voice without permission or its language file runs on Auto-Scroll.
    private var scrollsByPace: Bool {
        if store.setup.script.move != .voice || store.prompter.isUsingAutoFallback { return true }
        if store.permissions.speech == .denied { return true }
        return switch store.prompter.speechModel {
        case .unknown, .installed: false
        case .unavailable, .notInstalled, .downloading, .unsupported, .failed: true
        }
    }
}

// MARK: - Beat Menu

/// Equatable, so an open menu isn't rebuilt by every pace update.
private struct PrompterBeatMenu: View, Equatable {
    let beats: [ScriptBeat]
    let activeIndex: Int?
    let onSelect: (ScriptBeat) -> Void

    nonisolated static func == (lhs: PrompterBeatMenu, rhs: PrompterBeatMenu) -> Bool {
        lhs.activeIndex == rhs.activeIndex && lhs.beats == rhs.beats
    }

    private var title: String {
        beats.first { $0.index == activeIndex }?.title ?? "Beats"
    }

    var body: some View {
        Menu {
            ForEach(beats) { beat in
                Button { onSelect(beat) } label: {
                    if beat.index == activeIndex {
                        Label(beat.title, systemImage: "checkmark")
                    } else {
                        Text(beat.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("·")
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.white.opacity(0.70))
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Jump to beat")
        .accessibilityValue(title)
        .accessibilityIdentifier("prompter.beats")
    }
}

// MARK: - Aa Controls

private struct PrompterControls: View {
    let store: WitnessStore
    let isLandscape: Bool
    /// Off when the panel sits in the bottom stack, which always has room for it.
    let scrollsWhenTight: Bool

    @ScaledMetric(relativeTo: .footnote) private var labelWidth: CGFloat = 60
    @ScaledMetric(relativeTo: .footnote) private var valueWidth: CGFloat = 58

    private var script: Setup.Script { store.setup.script }
    private var rowHeight: CGFloat { isLandscape ? 36 : WT.hitMin }

    var body: some View {
        if scrollsWhenTight {
            ViewThatFits(in: .vertical) {
                rows
                ScrollView { rows }
                    .scrollBounceBehavior(.basedOnSize)
            }
        } else {
            rows
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            Picker("Mode", selection: mode) {
                Text("Voice").tag(Setup.Script.Move.voice)
                Text("Auto").tag(Setup.Script.Move.speed)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.bottom, 4)
            .accessibilityIdentifier("prompter.mode")

            if script.move == .voice { speechRow }

            slider(
                "Speed",
                value: script.pace,
                range: 100...220,
                step: 5,
                unit: "WPM",
                id: "prompter.pace"
            ) { next in store.updateSetup { $0.script.pace = next } }

            slider(
                "Text Size",
                value: script.size,
                range: 18...44,
                step: 2,
                unit: "pt",
                id: "prompter.size"
            ) { next in store.updateSetup { $0.script.size = next } }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    countdownToggle.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 16)
                    mirrorToggle.fixedSize(horizontal: true, vertical: false)
                }
                VStack(spacing: 0) {
                    countdownToggle
                    mirrorToggle
                }
            }
        }
        .font(.footnote)
        .foregroundStyle(.white)
        .padding(.horizontal, PrompterMetrics.textInset)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    /// Older setups can still hold the retired tap mode, which now reads as Auto.
    private var mode: Binding<Setup.Script.Move> {
        Binding(
            get: { script.move == .voice ? .voice : .speed },
            set: { next in
                store.updateSetup { $0.script.move = next }
                if next == .voice { Task { await store.backend?.refreshSpeechModelStatus() } }
            }
        )
    }

    // MARK: Voice Status

    @ViewBuilder
    private var speechRow: some View {
        switch store.permissions.speech {
        case .undetermined:
            speechLine("Voice needs Speech Recognition", action: "Allow", id: "prompter.speech.allow") {
                Task {
                    await store.backend?.requestOptionalPermission(.speech)
                    await store.backend?.refreshSpeechModelStatus()
                }
            }
        case .denied:
            speechLine("Using Auto · Speech off", action: "Settings", id: "prompter.speech.settings") {
                WT.openAppSettings()
            }
        case .granted:
            switch store.prompter.speechModel {
            case .unknown, .installed:
                EmptyView()
            case .notInstalled(let localeID):
                speechLine(
                    "On-device voice (\(localeID)) not downloaded",
                    action: "Download",
                    id: "prompter.speech.download",
                    run: installVoice
                )
            case .downloading(_, let fraction):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(Self.downloadText(fraction))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.70))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: rowHeight)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("prompter.speech.progress")
            case .failed(let message):
                speechLine(message, action: "Retry", id: "prompter.speech.retry", run: installVoice)
            case .unavailable, .unsupported:
                speechLine("Voice unavailable · Using Auto")
            }
        }
    }

    private func installVoice() {
        Task { await store.backend?.installSpeechModel() }
    }

    private static func downloadText(_ fraction: Double?) -> String {
        guard let fraction, fraction.isFinite, fraction > 0 else { return "Downloading voice…" }
        return "Downloading voice… \(Int(min(1, fraction) * 100))%"
    }

    private func speechLine(
        _ text: String,
        action: String? = nil,
        id: String = "prompter.speech.status",
        run: @escaping () -> Void = {}
    ) -> some View {
        HStack(spacing: 10) {
            Text(text)
                .foregroundStyle(.white.opacity(0.70))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let action {
                Button {
                    WT.hapticSelect()
                    run()
                } label: {
                    Text(action)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 12)
                        .frame(minHeight: 28)
                        .background(Color.white.opacity(0.18), in: .capsule)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PrompterButtonStyle())
                .accessibilityIdentifier(id)
            }
        }
        .frame(minHeight: rowHeight)
    }

    // MARK: Rows

    private func slider(
        _ title: String,
        value: Double,
        range: ClosedRange<Double>,
        step: Double,
        unit: String,
        id: String,
        onChange: @escaping (Double) -> Void
    ) -> some View {
        let text = "\(Int(value.rounded())) \(unit)"
        // Steps are applied here because a stepped Slider draws a tick for every step.
        let binding = Binding(
            get: { min(max(value, range.lowerBound), range.upperBound) },
            set: { raw in
                let next = min(max((raw / step).rounded() * step, range.lowerBound), range.upperBound)
                if next != value { onChange(next) }
            }
        )
        // Keep at least 60 pt of track in the narrowest landscape panel.
        return HStack(spacing: isLandscape ? 6 : 10) {
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: min(labelWidth, isLandscape ? 70 : 86), alignment: .leading)
                .accessibilityHidden(true)
            Slider(value: binding, in: range) { Text(title) }
                .labelsHidden()
                .tint(WT.ink)
                .accessibilityValue(text)
                .accessibilityIdentifier(id)
            Text(text)
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.70))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: min(valueWidth, isLandscape ? 70 : 82), alignment: .trailing)
                .accessibilityHidden(true)
        }
        .frame(height: rowHeight)
    }

    private var countdownToggle: some View {
        toggle("Countdown 3s", isOn: script.countdown, id: "prompter.countdown") { next in
            store.updateSetup { $0.script.countdown = next }
        }
    }

    private var mirrorToggle: some View {
        toggle("Mirror", isOn: script.mirrored, id: "prompter.mirror") { next in
            store.updateSetup { $0.script.mirrored = next }
        }
    }

    private func toggle(
        _ title: String,
        isOn: Bool,
        id: String,
        onChange: @escaping (Bool) -> Void
    ) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: onChange)) {
            Text(title).lineLimit(1)
        }
        .witnessSwitch()
        .padding(.trailing, 2)
        .frame(minHeight: rowHeight)
        .accessibilityIdentifier(id)
    }
}
