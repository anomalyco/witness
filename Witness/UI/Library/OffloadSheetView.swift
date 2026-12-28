import SwiftUI
import UIKit

@MainActor
struct OffloadSheetView: View {
    let store: WitnessStore
    var selectedBundle: RecordingBundle? = nil
    let onClose: () -> Void

    private enum CopiedItem: Equatable, Sendable {
        case url
        case pin
        case curlTake
        case curlList
    }

    @State private var requirePIN: Bool
    @State private var desiredEnabled: Bool
    @State private var copiedItem: CopiedItem?
    @State private var copyResetTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: WitnessStore,
        selectedBundle: RecordingBundle? = nil,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.selectedBundle = selectedBundle
        self.onClose = onClose
        self._requirePIN = State(initialValue: store.offload.requirePIN)
        self._desiredEnabled = State(initialValue: store.offload.isRunning)
    }

    private var trimmedURL: String {
        store.offload.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedBaseURL: String {
        var value = trimmedURL
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    private var showsPIN: Bool {
        store.offload.requirePIN && !store.offload.pin.isEmpty
    }

    private var activeErrorMessage: String? {
        guard let message = store.offload.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty else {
            return nil
        }
        return message
    }

    private var safeSpeedMBps: Double {
        let speed = store.offload.speedMBps
        return speed.isFinite ? max(0, speed) : 0
    }

    private var targetBundle: RecordingBundle? {
        selectedBundle ?? store.lastRecording
    }

    private static let takeNameAllowedCharacters: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return allowed
    }()

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private var pinHeader: String {
        guard showsPIN else { return "" }
        return "-H \(Self.shellSingleQuote("X-Witness-PIN: \(store.offload.pin)")) "
    }

    private var curlListCommand: String {
        "curl -fsS \(pinHeader)\(Self.shellSingleQuote("\(normalizedBaseURL)/api/takes"))"
    }

    private var serverBinding: Binding<Bool> {
        Binding(
            get: { store.offload.isRunning || desiredEnabled },
            set: { newVal in
                guard let backend = store.backend else { return }
                desiredEnabled = newVal
                if newVal, store.offload.errorMessage != nil {
                    store.offload.errorMessage = nil
                }
                backend.setOffloadServer(enabled: newVal, requirePIN: requirePIN)
            }
        )
    }

    private var pinBinding: Binding<Bool> {
        Binding(
            get: { requirePIN },
            set: { newVal in
                requirePIN = newVal
                if store.offload.isRunning || desiredEnabled {
                    store.backend?.setOffloadServer(enabled: true, requirePIN: newVal)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Wi-Fi Offload",
                subtitle: store.offload.isRunning ? "Server running" : "Direct local transfer",
                onClose: onClose,
                closeID: "offload.close"
            )

            GeometryReader { geo in
                let isWide = geo.size.width >= 600
                ScrollView {
                    content(isWide: isWide)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                        .frame(maxWidth: .infinity)
                        .animation(WT.motion(WT.spring, reduce: reduceMotion), value: store.offload.isRunning)
                        .animation(WT.motion(WT.spring, reduce: reduceMotion), value: showsPIN)
                        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: activeErrorMessage)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                .scrollEdgeEffectStyle(.soft, for: .vertical)
            }
        }
        .background(WT.sheet.ignoresSafeArea())
        .presentationBackground(WT.sheet)
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .onAppear {
            desiredEnabled = store.offload.isRunning
            if store.offload.isRunning {
                requirePIN = store.offload.requirePIN
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .onChange(of: store.offload.requirePIN) { _, newValue in
            // Preserve the user's chosen PIN preference when stop/error resets OffloadStatus().
            if store.offload.isRunning, requirePIN != newValue {
                requirePIN = newValue
            }
            if copiedItem == .pin || copiedItem == .curlTake || copiedItem == .curlList {
                clearCopied()
            }
        }
        .onChange(of: store.offload.pin) { _, _ in
            if copiedItem == .pin || copiedItem == .curlTake || copiedItem == .curlList {
                clearCopied()
            }
        }
        .onChange(of: store.offload.urlString) { _, _ in
            if copiedItem == .url || copiedItem == .curlTake || copiedItem == .curlList {
                clearCopied()
            }
        }
        .onChange(of: store.offload.isRunning) { _, isRunning in
            if isRunning {
                desiredEnabled = true
                if requirePIN != store.offload.requirePIN {
                    requirePIN = store.offload.requirePIN
                }
            } else {
                desiredEnabled = false
                clearCopied()
            }
        }
        .onChange(of: store.offload.errorMessage) { _, newError in
            if let newError, !newError.isEmpty, !store.offload.isRunning {
                desiredEnabled = false
            }
        }
    }

    @ViewBuilder
    private func content(isWide: Bool) -> some View {
        if isWide && store.offload.isRunning && !trimmedURL.isEmpty {
            HStack(alignment: .top, spacing: 20) {
                qrBlock
                    .frame(width: 200)
                    .padding(.top, 4)

                VStack(alignment: .leading, spacing: 16) {
                    serverSection
                    addressSection
                    telemetrySection
                    if !normalizedBaseURL.isEmpty {
                        terminalSection
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: 820)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                serverSection

                if store.offload.isRunning {
                    if !trimmedURL.isEmpty {
                        qrBlock
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    addressSection
                    telemetrySection
                    if !normalizedBaseURL.isEmpty {
                        terminalSection
                    }
                } else {
                    idleNote
                }
            }
            .frame(maxWidth: 540)
        }
    }

    private var serverSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            WitnessSection {
                Toggle(isOn: serverBinding) {
                    HStack(spacing: 8) {
                        Text("Local HTTP Server")
                            .font(.system(size: 15))
                        if store.offload.isRunning {
                            Circle()
                                .fill(WT.ok)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .toggleStyle(.witness)
                .accessibilityLabel("Local HTTP Server")
                .accessibilityIdentifier("offload.toggle")
                .padding(.horizontal, 14)

                WitnessDivider()

                Toggle(isOn: pinBinding) {
                    Text("Require 6-digit PIN")
                        .font(.system(size: 15))
                }
                .toggleStyle(.witness)
                .accessibilityLabel("Require 6-digit PIN")
                .accessibilityIdentifier("offload.pin_toggle")
                .padding(.horizontal, 14)
            }

            if let errorMessage = activeErrorMessage {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(.system(size: 13))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(WT.tally)
                .padding(.horizontal, 4)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Error: \(errorMessage)")
                .accessibilityIdentifier("offload.error")
            }
        }
    }

    private var qrBlock: some View {
        QRCodeView(payload: trimmedURL, size: 176)
            .accessibilityIdentifier("offload.qr")
    }

    private var addressSection: some View {
        WitnessSection {
            if !trimmedURL.isEmpty {
                let isCopied = copiedItem == .url
                Button {
                    copy(trimmedURL, as: .url)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Address")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(WT.inkTertiary)
                            Text(trimmedURL)
                                .font(WT.mono(14, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(WT.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        copyIndicator(isCopied: isCopied)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle(pressedScale: 0.985))
                .accessibilityLabel("Server URL, \(trimmedURL)")
                .accessibilityValue(isCopied ? "Copied" : "")
                .accessibilityHint("Copies the server URL")
                .accessibilityIdentifier("offload.copy_url")
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(WT.inkSecondary)
                    Text("Waiting for local address…")
                        .font(.system(size: 14))
                        .foregroundStyle(WT.inkSecondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: WT.rowHeight)
            }

            if showsPIN {
                let isCopied = copiedItem == .pin
                WitnessDivider()
                Button {
                    copy(store.offload.pin, as: .pin)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("PIN")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(WT.inkTertiary)
                            Text(store.offload.pin)
                                .font(WT.mono(28, weight: .semibold))
                                .monospacedDigit()
                                .tracking(6)
                                .foregroundStyle(WT.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        Spacer(minLength: 8)
                        copyIndicator(isCopied: isCopied)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 68)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle(pressedScale: 0.985))
                .accessibilityLabel("PIN, \(store.offload.pin)")
                .accessibilityValue(isCopied ? "Copied" : "")
                .accessibilityHint("Copies the 6-digit PIN")
                .accessibilityIdentifier("offload.copy_pin")
            }
        }
    }

    private var telemetrySection: some View {
        WitnessSection {
            HStack(spacing: 0) {
                telemetryCell(
                    title: "Connections",
                    value: "\(max(0, store.offload.activeConnections))",
                    id: "offload.stat.connections"
                )
                verticalDivider
                telemetryCell(
                    title: "Speed",
                    value: String(format: "%.1f MB/s", safeSpeedMBps),
                    id: "offload.stat.speed"
                )
                verticalDivider
                telemetryCell(
                    title: "Sent",
                    value: Formatters.bytes(store.offload.bytesSent),
                    id: "offload.stat.sent"
                )
            }
            .frame(minHeight: 62)
        }
    }

    private var verticalDivider: some View {
        Rectangle()
            .fill(WT.hairlineSoft)
            .frame(width: WT.hairlineWidth, height: 32)
            .accessibilityHidden(true)
    }

    private func telemetryCell(title: String, value: String, id: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 16, weight: .semibold).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .contentTransition(reduceMotion ? .identity : .numericText())
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityIdentifier(id)
    }

    private var terminalSection: some View {
        WitnessSection(title: "Terminal") {
            if let target = targetBundle {
                commandRow(
                    title: selectedBundle != nil ? "Download take" : "Download latest",
                    detail: target.name,
                    command: curlTakeCommand(for: target),
                    item: .curlTake,
                    accessibilityID: "offload.copy_curl_take"
                )
                WitnessDivider()
            }

            commandRow(
                title: "List all takes",
                detail: nil,
                command: curlListCommand,
                item: .curlList,
                accessibilityID: "offload.copy_curl_list"
            )
        }
    }

    private func commandRow(
        title: String,
        detail: String?,
        command: String,
        item: CopiedItem,
        accessibilityID: String
    ) -> some View {
        let isCopied = copiedItem == item
        return Button {
            copy(command, as: item)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(WT.inkTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    copyIndicator(isCopied: isCopied)
                }
                Text(command)
                    .font(WT.mono(11.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(WT.inkSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.985))
        .accessibilityLabel("\(title) command")
        .accessibilityValue(isCopied ? "Copied" : command)
        .accessibilityHint("Copies the curl command")
        .accessibilityIdentifier(accessibilityID)
    }

    private func copyIndicator(isCopied: Bool) -> some View {
        Group {
            if isCopied {
                HStack(spacing: 4) {
                    Text("Copied")
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(WT.ok)
                .transition(.opacity)
            } else {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                    .transition(.opacity)
            }
        }
        .fixedSize()
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isCopied)
        .accessibilityHidden(true)
    }

    private var idleNote: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(WT.inkTertiary)
                .accessibilityHidden(true)

            Text("Connect this iPhone and your computer to the same Wi-Fi network, then turn on the server to pull .witness bundles directly. The screen stays awake while running.")
                .font(.system(size: 14))
                .foregroundStyle(WT.inkSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340)

            if let target = selectedBundle {
                Text("\(target.name) · \(Formatters.bytes(target.sizeBytes))")
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(WT.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 340)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 32)
        .accessibilityIdentifier("offload.idle_note")
    }

    private func curlTakeCommand(for bundle: RecordingBundle) -> String {
        let folderName = bundle.url.lastPathComponent.hasSuffix(".witness") ? bundle.url.lastPathComponent : "\(bundle.name).witness"
        let percentEncodedName = folderName.addingPercentEncoding(withAllowedCharacters: Self.takeNameAllowedCharacters) ?? folderName
        let url = "\(normalizedBaseURL)/api/takes/\(percentEncodedName)/bundle.tar"
        return "curl -fsSL \(pinHeader)\(Self.shellSingleQuote(url)) | tar -xf -"
    }

    private func copy(_ text: String, as item: CopiedItem) {
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        WT.hapticLight()
        copyResetTask?.cancel()
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            copiedItem = item
        }
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                if copiedItem == item {
                    copiedItem = nil
                }
            }
        }
    }

    private func clearCopied() {
        copyResetTask?.cancel()
        copyResetTask = nil
        copiedItem = nil
    }
}
