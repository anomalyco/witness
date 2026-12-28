import SwiftUI

@MainActor
struct PrompterEditorSheet: View {
    let store: WitnessStore
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var text: String
    @State private var lastCommittedText: String
    @State private var selection: TextSelection?
    @State private var actionFeedbackCount = 0
    @State private var commitTask: Task<Void, Never>?
    @FocusState private var isEditorFocused: Bool

    private static let scriptSectionID = "prompter.script.section"
    private static let placeholderText = "Write or paste your script. Add [ride] or [doors] on its own line to trigger practical light cues."

    init(store: WitnessStore, onClose: @escaping () -> Void) {
        self.store = store
        self.onClose = onClose
        let initialScript = store.prompter.script
        _text = State(initialValue: initialScript)
        _lastCommittedText = State(initialValue: initialScript)
    }

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Teleprompter",
                subtitle: headerSubtitle,
                onClose: {
                    isEditorFocused = false
                    commit()
                    onClose()
                },
                closeID: "prompter.editor.close"
            )
            .monospacedDigit()

            GeometryReader { proxy in
                let useTwoColumns = proxy.size.width >= 680
                let leftColumnWidth = min(340, max(280, (proxy.size.width - 48) * 0.43))
                let editorMaxHeight = maxEditorHeight(
                    availableHeight: proxy.size.height,
                    twoColumns: useTwoColumns
                )
                let layout = useTwoColumns
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                    : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))

                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical) {
                        layout {
                            settingsSection
                                .frame(
                                    maxWidth: useTwoColumns ? leftColumnWidth : .infinity,
                                    alignment: .topLeading
                                )

                            scriptColumn(maxEditorHeight: editorMaxHeight)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .id(Self.scriptSectionID)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 28)
                        .animation(
                            WT.motion(WT.spring, reduce: reduceMotion),
                            value: store.setup.script.move
                        )
                        .animation(
                            WT.motion(WT.spring, reduce: reduceMotion),
                            value: store.permissions.speech
                        )
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .scrollEdgeEffectStyle(.soft, for: .vertical)
                    .onChange(of: isEditorFocused) { _, focused in
                        guard focused, !useTwoColumns else { return }
                        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                            scrollProxy.scrollTo(Self.scriptSectionID, anchor: .top)
                        }
                    }
                    .onChange(of: proxy.size.height) { oldHeight, newHeight in
                        guard newHeight < oldHeight, isEditorFocused, !useTwoColumns else { return }
                        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                            scrollProxy.scrollTo(Self.scriptSectionID, anchor: .top)
                        }
                    }
                }
            }
        }
        .background(WT.sheet.ignoresSafeArea())
        .presentationBackground(WT.sheet)
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.6), trigger: actionFeedbackCount)
        .onChange(of: text) { _, _ in
            scheduleCommit()
        }
        .onDisappear {
            commit()
        }
    }

    private var settingsSection: some View {
        let script = store.setup.script

        return WitnessSection {
            Toggle("Show Teleprompter", isOn: showBinding)
                .toggleStyle(.witness)
                .accessibilityIdentifier("prompter.toggle")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(WT.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(Rectangle())

            WitnessDivider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Scroll Mode")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)

                WitnessSegmentedBar(
                    items: Setup.Script.Move.allCases,
                    selection: moveBinding,
                    label: { Self.moveTitle($0) },
                    idPrefix: "prompter.move"
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if script.move == .voice && store.permissions.speech != .granted {
                WitnessDivider()
                speechPermissionRow
            }

            WitnessDivider()

            WitnessSliderRow(
                title: "Text Size",
                valueText: "\(Int(Double(script.size).rounded())) pt",
                value: sizeBinding,
                range: 18...56,
                step: 2
            )
            .monospacedDigit()
            .accessibilityIdentifier("prompter.size")

            if script.move == .speed {
                WitnessDivider()

                WitnessSliderRow(
                    title: "Pace",
                    valueText: "\(Int(Double(script.pace).rounded())) WPM",
                    value: paceBinding,
                    range: 80...220,
                    step: 5
                )
                .monospacedDigit()
                .accessibilityIdentifier("prompter.pace")
            }

            WitnessDivider()

            Toggle("Mirror Text", isOn: mirroredBinding)
                .toggleStyle(.witness)
                .accessibilityIdentifier("prompter.mirror")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(WT.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
        }
    }

    private var speechPermissionRow: some View {
        let canRequest = store.permissions.speech == .undetermined

        return HStack(alignment: .center, spacing: 12) {
            Circle()
                .fill(WT.warn)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)

            Text("On-device speech follow needs Speech Recognition.")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(WT.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if canRequest {
                Button {
                    Task { await store.backend?.requestOptionalPermission(.speech) }
                } label: {
                    Text("Allow")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(WT.ink, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("prompter.speech.allow")
                .accessibilityLabel("Allow Speech Recognition")
            } else {
                Button {
                    WT.openAppSettings()
                } label: {
                    Text("Settings")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(WT.elevated, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(WT.hairline, lineWidth: 0.5)
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("prompter.speech.settings")
                .accessibilityLabel("Open Settings for Speech Recognition")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 52)
    }

    private func scriptColumn(maxEditorHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            cueChipsRow
            scriptHeader
            scriptEditor(maxHeight: maxEditorHeight)
            if !text.isEmpty {
                InPlaceConfirmButton(
                    title: "Clear Script",
                    confirmTitle: "Clear",
                    prompt: "Remove all text from the teleprompter?",
                    accessibilityID: "prompter.editor.clear"
                ) {
                    clearScript()
                }
                .padding(.top, 4)
                .transition(.opacity)
            }
        }
    }

    private var cueChipsRow: some View {
        HStack(spacing: 8) {
            Button {
                insertCue("[ride]")
            } label: {
                Text("+ [ride]")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(PrompterChipButtonStyle(isSecondary: false))
            .accessibilityIdentifier("prompter.cue.ride")
            .accessibilityLabel("Insert ride cue")
            .accessibilityHint("Adds [ride] on its own line in the script.")

            Button {
                insertCue("[doors]")
            } label: {
                Text("+ [doors]")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(PrompterChipButtonStyle(isSecondary: false))
            .accessibilityIdentifier("prompter.cue.doors")
            .accessibilityLabel("Insert doors cue")
            .accessibilityHint("Adds [doors] on its own line in the script.")

            Spacer(minLength: 4)

            Button {
                store.backend?.prompterReset()
                actionFeedbackCount += 1
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .medium))
                    Text("Reset Position")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .buttonStyle(PrompterChipButtonStyle(isSecondary: true))
            .accessibilityIdentifier("prompter.editor.reset")
            .accessibilityLabel("Reset Position")
            .accessibilityHint("Returns the teleprompter to the start of the script.")
        }
    }

    private var scriptHeader: some View {
        HStack(spacing: 8) {
            Text("Script")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .padding(.leading, 4)

            Spacer(minLength: 8)



            if isEditorFocused {
                Button {
                    isEditorFocused = false
                    commit()
                } label: {
                    Text("Done")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(WT.ink, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("prompter.editor.done")
                .accessibilityLabel("Done editing script")
                .transition(.opacity)
            }
        }
        .frame(minHeight: 44)
        .animation(WT.motion(WT.spring, reduce: reduceMotion), value: text.isEmpty)
        .animation(WT.motion(WT.spring, reduce: reduceMotion), value: isEditorFocused)
    }

    private func scriptEditor(maxHeight: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        let sample = text.prefix(1000)
        let newlineCount = sample.reduce(0) { $1.isNewline ? $0 + 1 : $0 }
        let approxLines = max(1, sample.count / 40 + newlineCount + 1)
        let editorHeight = min(max(220, maxHeight), max(220, CGFloat(approxLines) * 24 + 36))

        return Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: editorHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                shape
                    .fill(WT.row)
                    .contentShape(shape)
                    .onTapGesture {
                        isEditorFocused = true
                    }
            }
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(Self.placeholderText)
                        .font(.system(size: 16, weight: .regular))
                        .lineSpacing(4)
                        .foregroundStyle(WT.inkTertiary)
                        .padding(.horizontal, 17)
                        .padding(.vertical, 18)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                TextEditor(text: $text, selection: $selection)
                    .font(.system(size: 16, weight: .regular))
                    .lineSpacing(4)
                    .foregroundStyle(WT.ink)
                    .tint(WT.ink)
                    .scrollContentBackground(.hidden)
                    .focused($isEditorFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("prompter.editor.text")
                    .accessibilityLabel("Teleprompter script")
                    .accessibilityHint(Self.placeholderText)
            }
            .clipShape(shape)
            .overlay {
                shape
                    .strokeBorder(isEditorFocused ? WT.hairline : WT.hairlineSoft, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }

    private var headerSubtitle: String {
        let count = Self.countSpokenWords(in: text)
        let unit = count == 1 ? "word" : "words"
        return "\(count) \(unit) · ~\(estimatedDuration(for: count))"
    }

    private func estimatedDuration(for words: Int) -> String {
        guard words > 0 else { return "0s" }
        let rawPace = Double(store.setup.script.pace)
        let wpm = rawPace > 0 ? min(max(rawPace, 40), 400) : 130
        let totalSeconds = max(1, Int((Double(words) / wpm * 60).rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes == 0 {
            return "\(seconds)s"
        }
        if seconds == 0 {
            return "\(minutes)m"
        }
        return "\(minutes)m \(seconds)s"
    }

    private var showBinding: Binding<Bool> {
        Binding(
            get: { store.setup.script.on },
            set: { newValue in
                guard store.setup.script.on != newValue else { return }
                updateScript { $0.on = newValue }
            }
        )
    }

    private var moveBinding: Binding<Setup.Script.Move> {
        Binding(
            get: { store.setup.script.move },
            set: { newValue in
                guard store.setup.script.move != newValue else { return }
                updateScript { $0.move = newValue }
            }
        )
    }

    private var sizeBinding: Binding<Double> {
        Binding(
            get: { min(max(Double(store.setup.script.size), 18), 56) },
            set: { newValue in
                let clamped = min(max((newValue / 2).rounded() * 2, 18), 56)
                guard Double(store.setup.script.size) != clamped else { return }
                updateScript { $0.size = clamped }
            }
        )
    }

    private var paceBinding: Binding<Double> {
        Binding(
            get: { min(max(Double(store.setup.script.pace), 80), 220) },
            set: { newValue in
                let clamped = min(max((newValue / 5).rounded() * 5, 80), 220)
                guard Double(store.setup.script.pace) != clamped else { return }
                updateScript { $0.pace = clamped }
            }
        )
    }

    private var mirroredBinding: Binding<Bool> {
        Binding(
            get: { store.setup.script.mirrored },
            set: { newValue in
                guard store.setup.script.mirrored != newValue else { return }
                updateScript { $0.mirrored = newValue }
            }
        )
    }

    private func maxEditorHeight(availableHeight: CGFloat, twoColumns: Bool) -> CGFloat {
        if twoColumns {
            return max(220, min(420, availableHeight - 120))
        }
        if verticalSizeClass == .compact {
            return 240
        }
        return isEditorFocused ? 280 : 420
    }

    private func updateScript(_ mutate: (inout Setup.Script) -> Void) {
        store.updateSetup { mutate(&$0.script) }
    }

    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            commit()
        }
    }

    private func commit() {
        commitTask?.cancel()
        commitTask = nil
        guard text != lastCommittedText || store.prompter.script != text else { return }
        lastCommittedText = text
        store.backend?.updatePrompterScript(text)
    }

    private func clearScript() {
        selection = nil
        text = ""
        commit()
        actionFeedbackCount += 1
    }

    private func insertCue(_ token: String) {
        let range = currentInsertionRange()

        var cleanPrefix = String(text[..<range.lowerBound])
        var prefixNewlines = 0
        while let last = cleanPrefix.last, last.isNewline || last == " " || last == "\t" {
            if last.isNewline {
                prefixNewlines += 1
            }
            cleanPrefix.removeLast()
        }

        let leadingSeparator: String
        if cleanPrefix.isEmpty {
            leadingSeparator = ""
        } else if prefixNewlines >= 2 {
            leadingSeparator = "\n\n"
        } else {
            leadingSeparator = "\n"
        }

        var cleanSuffix = String(text[range.upperBound...])
        var suffixNewlines = 0
        while let first = cleanSuffix.first, first.isNewline || first == " " || first == "\t" {
            if first.isNewline {
                suffixNewlines += 1
            }
            cleanSuffix.removeFirst()
        }

        let trailingSeparator: String
        if cleanSuffix.isEmpty {
            trailingSeparator = "\n"
        } else if suffixNewlines >= 2 {
            trailingSeparator = "\n\n"
        } else {
            trailingSeparator = "\n"
        }

        let beforeCursor = cleanPrefix + leadingSeparator + token + "\n"
        let afterCursor = String(trailingSeparator.dropFirst()) + cleanSuffix
        let updated = beforeCursor + afterCursor

        text = updated
        if isEditorFocused {
            let cursorIndex = updated.index(updated.startIndex, offsetBy: beforeCursor.count)
            selection = TextSelection(insertionPoint: cursorIndex)
        } else {
            selection = nil
        }
        commit()
        actionFeedbackCount += 1
    }

    private func currentInsertionRange() -> Range<String.Index> {
        guard isEditorFocused,
              let selection,
              case .selection(let range) = selection.indices,
              range.lowerBound >= text.startIndex,
              range.upperBound <= text.endIndex,
              let lower = range.lowerBound.samePosition(in: text),
              let upper = range.upperBound.samePosition(in: text),
              lower <= upper else {
            return text.endIndex..<text.endIndex
        }
        return lower..<upper
    }

    nonisolated private static func moveTitle(_ move: Setup.Script.Move) -> String {
        switch move {
        case .voice:
            return "Voice"
        case .speed:
            return "Speed"
        case .tap:
            return "Tap"
        }
    }

    nonisolated private static func countSpokenWords(in script: String) -> Int {
        var count = 0
        for line in script.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !isCueLine(trimmed) else { continue }
            count += trimmed.split(whereSeparator: \.isWhitespace).count
        }
        return count
    }

    nonisolated private static func isCueLine(_ trimmedLine: String) -> Bool {
        guard trimmedLine.count > 2,
              trimmedLine.hasPrefix("["),
              trimmedLine.hasSuffix("]") else {
            return false
        }
        let inner = trimmedLine.dropFirst().dropLast()
        return !inner.isEmpty && inner.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-"
        }
    }
}

private struct PrompterChipButtonStyle: ButtonStyle {
    let isSecondary: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return configuration.label
            .foregroundStyle(
                isSecondary
                    ? (configuration.isPressed ? WT.ink : WT.inkSecondary)
                    : WT.ink
            )
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(configuration.isPressed ? WT.elevated : WT.row, in: shape)
            .overlay {
                shape.strokeBorder(
                    isSecondary ? WT.hairlineSoft : WT.hairline,
                    lineWidth: 0.5
                )
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}
