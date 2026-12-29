import SwiftUI
import UIKit

// MARK: - What gets sent

enum FeedbackCategory: String, CaseIterable, Identifiable, Encodable, Sendable {
    case bug, idea, other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bug: "Bug"
        case .idea: "Idea"
        case .other: "Other"
        }
    }

    var prompt: String {
        switch self {
        case .bug: "What happened?"
        case .idea: "What would you like to see?"
        case .other: "Write a message"
        }
    }
}

/// The app and device facts a person can choose to include. The sheet shows exactly these four values.
struct FeedbackDiagnostics: Equatable, Sendable {
    let appVersion: String
    let build: String
    let iosVersion: String
    let deviceModel: String

    var summary: String { "Witness \(appVersion) (\(build)) · iOS \(iosVersion) · \(deviceModel)" }

    @MainActor
    static var current: FeedbackDiagnostics {
        FeedbackDiagnostics(
            appVersion: bundleValue("CFBundleShortVersionString", fallback: "2.0"),
            build: bundleValue("CFBundleVersion", fallback: "-"),
            iosVersion: UIDevice.current.systemVersion,
            deviceModel: hardwareModel
        )
    }

    private static func bundleValue(_ key: String, fallback: String) -> String {
        let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String
        return raw.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }

    private static var hardwareModel: String {
        #if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !model.isEmpty {
            return model
        }
        #endif
        return GearDiscovery.deviceModel
    }
}

/// The JSON body. Keys with no value are left out, never sent as null.
struct FeedbackPayload: Encodable, Equatable, Sendable {
    static let maxMessageLength = 4_000
    static let maxContactLength = 200

    let category: FeedbackCategory
    let message: String
    let contact: String?
    let includeDiagnostics: Bool
    let appVersion: String?
    let build: String?
    let iosVersion: String?
    let deviceModel: String?

    /// Pass nil diagnostics when the person turned them off.
    init(category: FeedbackCategory, message: String, contact: String, diagnostics: FeedbackDiagnostics?) {
        let contact = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = category
        self.message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        self.contact = contact.isEmpty ? nil : contact
        includeDiagnostics = diagnostics != nil
        appVersion = diagnostics?.appVersion
        build = diagnostics?.build
        iosVersion = diagnostics?.iosVersion
        deviceModel = diagnostics?.deviceModel
    }

    private enum CodingKeys: String, CodingKey {
        case category, message, contact, build
        case includeDiagnostics = "include_diagnostics"
        case appVersion = "app_version"
        case iosVersion = "ios_version"
        case deviceModel = "device_model"
    }
}

// MARK: - Sending

/// Carries text that is ready to show.
struct FeedbackError: LocalizedError, Equatable, Sendable {
    let message: String
    var errorDescription: String? { message }

    static let generic = FeedbackError(message: "Couldn’t send feedback. Try again in a moment.")
    static let tooLong = FeedbackError(message: "Message is too long. Shorten it and try again.")
}

struct FeedbackClient: Sendable {
    static let defaultEndpoint = URL(string: "https://witness.vogel.dev/api/feedback")!
    static let maxBodyBytes = 16_384

    /// No cookies, cache or saved credentials, and offline fails right away instead of waiting.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        // The defaults name the app build, the iOS kernel and the phone's languages, even with app and device info off.
        config.httpAdditionalHeaders = ["User-Agent": "Witness", "Accept-Language": "en"]
        return URLSession(configuration: config)
    }()

    private struct Response: Decodable {
        let ok: Bool
        let id: String?
        let error: String?
    }

    private static var endpoint: URL {
        #if DEBUG || targetEnvironment(simulator)
        if let raw = ProcessInfo.processInfo.environment["WITNESS_FEEDBACK_URL"],
           let url = URL(string: raw), url.host() != nil,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return url
        }
        #endif
        return defaultEndpoint
    }

    /// Throws `FeedbackError`, or `CancellationError` when the person closed the sheet.
    func send(_ payload: FeedbackPayload) async throws {
        let body = try JSONEncoder().encode(payload)
        guard body.count <= Self.maxBodyBytes else { throw FeedbackError.tooLong }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw Self.failure(for: error.code)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = try? JSONDecoder().decode(Response.self, from: data)
        guard status == 201, let reply, reply.ok else {
            throw Self.failure(status: status, serverText: reply?.error)
        }
        // The id only. What someone wrote never goes in the log.
        let id = (reply.id ?? "").filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }.prefix(64)
        AppLogger.info("feedback", "sent \(id)")
    }

    private static func failure(for code: URLError.Code) -> FeedbackError {
        switch code {
        case .notConnectedToInternet, .dataNotAllowed:
            FeedbackError(message: "You’re offline. Check your connection and try again.")
        case .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            FeedbackError(message: "Couldn’t reach the server. Check your connection and try again.")
        case .timedOut:
            FeedbackError(message: "Request timed out. Try again.")
        default:
            .generic
        }
    }

    private static func failure(status: Int, serverText: String?) -> FeedbackError {
        switch status {
        case 400:
            FeedbackError(message: readable(serverText) ?? "Couldn’t send that message. Check it and try again.")
        case 413:
            .tooLong
        case 429:
            FeedbackError(message: "Too many messages right now. Try again in a moment.")
        default:
            .generic
        }
    }

    /// Server text is shown only when it is one short, plain line.
    private static func readable(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 120,
              !text.contains("<"), !text.contains(where: \.isNewline) else { return nil }
        return text
    }
}

// MARK: - Sheet

/// Send Feedback: one message, an optional way to reply, and a clear look at what else goes with it.
struct FeedbackSheetView: View {
    let onClose: () -> Void

    private enum Phase { case editing, sending, sent }
    private enum Field: Hashable { case message, contact }

    private static let errorRow = "feedback.error.row"
    /// The counter stays away until the limit is close.
    private static let counterStart = 3_500

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var category: FeedbackCategory = .bug
    @State private var message = ""
    @State private var contact = ""
    @State private var includeDiagnostics = true
    @State private var phase: Phase = .editing
    @State private var errorMessage: String?
    @State private var confirmsDiscard = false
    @State private var sendTask: Task<Void, Never>?
    @FocusState private var focus: Field?

    private let diagnostics: FeedbackDiagnostics

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        diagnostics = .current
    }

    private var hasMessage: Bool { !Self.isBlank(message) }
    private var hasDraft: Bool { hasMessage || !Self.isBlank(contact) }
    private var canSend: Bool { hasMessage && phase == .editing }

    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy(\.isWhitespace)
    }

    var body: some View {
        NavigationStack {
            Group {
                if phase == .sent {
                    sentView.transition(.opacity)
                } else {
                    form.transition(.opacity)
                }
            }
            .navigationTitle("Send Feedback")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar { toolbarContent }
        }
        .tint(WT.ink)
        .interactiveDismissDisabled(phase == .sending || (phase == .editing && hasDraft))
        .onDisappear { sendTask?.cancel() }
    }

    // MARK: Form

    private var form: some View {
        ScrollViewReader { proxy in
            Form {
                if let errorMessage {
                    errorSection(errorMessage)
                }
                Group {
                    categorySection
                    messageSection
                    contactSection
                    diagnosticsSection
                }
                .disabled(phase == .sending)
            }
            .witnessSheetForm()
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: errorMessage) { _, shown in
                guard shown != nil else { return }
                // The row has to exist before the form can scroll to it.
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        proxy.scrollTo(Self.errorRow, anchor: .top)
                    }
                }
            }
        }
    }

    private func errorSection(_ text: String) -> some View {
        Section {
            Label {
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("feedback.error")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(WT.tally)
                    .accessibilityHidden(true)
            }
            .id(Self.errorRow)

            Button("Try Again", action: send)
                .fontWeight(.medium)
                .disabled(!canSend)
                .accessibilityIdentifier("feedback.retry")
        }
        .listRowBackground(WT.tally.opacity(0.10))
    }

    private var categorySection: some View {
        Section {
            Picker("Category", selection: $category) {
                ForEach(FeedbackCategory.allCases) { category in
                    Text(category.label).tag(category)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(minHeight: WT.hitMin)
            .accessibilityIdentifier("feedback.category")
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
    }

    private var messageSection: some View {
        Section {
            TextEditor(text: $message)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, -5)
                .frame(minHeight: 140, maxHeight: 280)
                .focused($focus, equals: .message)
                .accessibilityLabel("Message")
                .accessibilityHint(category.prompt)
                .accessibilityIdentifier("feedback.message")
                .overlay(alignment: .topLeading) {
                    if message.isEmpty {
                        Text(category.prompt)
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .onChange(of: message) { _, text in
                    let limit = FeedbackPayload.maxMessageLength
                    if text.count > limit { message = String(text.prefix(limit)) }
                }
        } footer: {
            if message.count >= Self.counterStart {
                let count = message.count.formatted()
                let limit = FeedbackPayload.maxMessageLength.formatted()
                Text("\(count) / \(limit)")
                    .monospacedDigit()
                    .accessibilityLabel("\(count) of \(limit) characters")
                    .accessibilityIdentifier("feedback.counter")
            }
        }
    }

    private var contactSection: some View {
        Section {
            TextField("Email or handle (optional)", text: $contact)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .submitLabel(.done)
                .focused($focus, equals: .contact)
                .onChange(of: contact) { _, text in
                    let limit = FeedbackPayload.maxContactLength
                    if text.count > limit { contact = String(text.prefix(limit)) }
                }
                .accessibilityIdentifier("feedback.contact")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Toggle("Include app & device info", isOn: $includeDiagnostics)
                .witnessSwitch()
                .accessibilityIdentifier("feedback.diagnostics")
        } footer: {
            if includeDiagnostics {
                Text(diagnostics.summary)
                    .monospacedDigit()
                    .accessibilityIdentifier("feedback.diagnostics_preview")
            }
        }
    }

    // MARK: Sent

    private var sentView: some View {
        ContentUnavailableView {
            Label {
                Text("Thanks — sent")
                    .accessibilityIdentifier("feedback.sent")
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(WT.ok)
                    .accessibilityHidden(true)
            }
        } actions: {
            Button(action: onClose) {
                Text("Done")
                    .frame(minWidth: 72)
            }
            .witnessProminent()
            .padding(.top, 12)
            .accessibilityIdentifier("feedback.done")
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if phase != .sent {
            ToolbarItem(placement: .topBarLeading) {
                Button("Cancel", action: cancel)
                    .accessibilityIdentifier("feedback.cancel")
                    .confirmationDialog(
                        "Discard feedback?",
                        isPresented: $confirmsDiscard,
                        titleVisibility: .visible
                    ) {
                        Button("Discard", role: .destructive, action: onClose)
                        Button("Keep Editing", role: .cancel) {}
                    }
            }
            // Not .confirmationAction, which fills with the near-white tint behind near-white text.
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: send) {
                    if phase == .sending {
                        ProgressView()
                    } else {
                        Text("Send").fontWeight(.semibold)
                    }
                }
                .disabled(!canSend)
                .accessibilityLabel(phase == .sending ? "Sending" : "Send")
                .accessibilityIdentifier("feedback.send")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focus = nil }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("feedback.keyboard_done")
            }
        }
    }

    // MARK: Actions

    private func cancel() {
        if phase == .sending {
            sendTask?.cancel()
            onClose()
        } else if hasDraft {
            confirmsDiscard = true
        } else {
            onClose()
        }
    }

    /// The draft stays in place until the server confirms it, so a failed send loses nothing.
    private func send() {
        guard canSend else { return }
        focus = nil
        let payload = FeedbackPayload(
            category: category,
            message: message,
            contact: contact,
            diagnostics: includeDiagnostics ? diagnostics : nil
        )
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            errorMessage = nil
            phase = .sending
        }
        sendTask = Task { @MainActor in
            do {
                try await FeedbackClient().send(payload)
                guard !Task.isCancelled else { return }
                finish(.sent, error: nil)
            } catch is CancellationError {
                phase = .editing
            } catch {
                guard !Task.isCancelled else { return }
                finish(.editing, error: (error as? FeedbackError ?? .generic).message)
            }
        }
    }

    private func finish(_ next: Phase, error: String?) {
        WT.hapticNotify(error == nil ? .success : .error)
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            errorMessage = error
            phase = next
        }
        AccessibilityNotification.Announcement(error ?? "Thanks — sent").post()
    }
}
