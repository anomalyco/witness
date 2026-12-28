import SwiftUI

/// Export, organised by where the recording is going. Every row works for this recording: anything
/// it cannot make is left out instead of greyed out.
struct ExportSheetView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let bundle: RecordingBundle
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var availability: ExportAvailability?
    /// Off every time the sheet opens, so a location is only ever shared on purpose.
    @State private var includeLocation = false
    @State private var shareItem: ShareItem?
    @State private var runToken = 0

    /// Which recording owns the app-wide `store.exportProgress`, kept while the sheet is closed.
    private struct ActiveJob: Equatable {
        let bundleID: String
        let title: String
        let driveName: String?
    }

    @MainActor private static var activeJob: ActiveJob?

    private struct ShareItem: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    /// The token makes two identical results in a row count as two events.
    private struct ProgressEvent: Equatable {
        let token: Int
        let progress: ExportProgress?
    }

    private struct FormatGroup: Identifiable {
        let title: String
        let formats: [ExportFormat]
        var id: String { title }
    }

    private enum Anchor: Hashable { case progress, more }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if let progress = visibleProgress {
                        progressSection(progress)
                    }
                    if let availability {
                        topSection(availability)
                        quickSection(availability)
                        if availability.hasLocationData {
                            locationSection
                        }
                        moreSection(availability)
                    } else {
                        loadingSection
                    }
                }
                .listStyle(.insetGrouped)
                .witnessSheetForm()
                .animation(WT.motion(WT.spring, reduce: reduceMotion), value: visibleProgress != nil)
                .animation(WT.motion(WT.spring, reduce: reduceMotion), value: router.exportExpanded)
                .onChange(of: runToken) { _, _ in
                    withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                        proxy.scrollTo(Anchor.progress, anchor: .top)
                    }
                }
                .task(id: bundle) {
                    let isFirstLoad = availability == nil
                    let loaded = await store.backend?.exportAvailability(for: bundle) ?? ExportAvailability()
                    guard !Task.isCancelled else { return }
                    availability = loaded
                    guard isFirstLoad, router.exportExpanded else { return }
                    // Opened straight to More: wait one layout pass, then bring it into view.
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(Anchor.more, anchor: .top)
                }
            }
            .navigationTitle("Export")
            .navigationSubtitle(subtitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark", action: onClose)
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("export.close")
                }
            }
        }
        .overlay(alignment: .bottom) { toast }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url]) { shareItem = nil }
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
        }
        .onAppear {
            if store.exportProgress == nil { Self.activeJob = nil }
            store.backend?.refreshStorageTargets()
        }
        .onDisappear {
            if let progress = store.exportProgress, isFinished(progress) { clearProgress() }
        }
        .onChange(of: ProgressEvent(token: runToken, progress: store.exportProgress)) { _, event in
            handle(event.progress)
        }
    }

    private var displayTitle: String { bundle.displayTitle(for: store.setupMode) }
    private var subtitle: String { "\(displayTitle) · \(Formatters.bytes(bundle.sizeBytes))" }

    @ViewBuilder
    private var toast: some View {
        if let message = store.statusToast, !message.isEmpty {
            TimedToastView(message: message) {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    if store.statusToast == message { store.statusToast = nil }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .transition(.opacity)
        }
    }

    // MARK: - Sections

    private var loadingSection: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                Text("Checking this recording…")
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: WT.hitMin)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("export.loading")
        }
    }

    private func topSection(_ availability: ExportAvailability) -> some View {
        Section("Export for") {
            ForEach(availability.topPicks(for: store.setupMode, isScan: bundle.isScan)) { format in
                formatRow(format, availability)
            }
        }
    }

    private func quickSection(_ availability: ExportAvailability) -> some View {
        Section {
            if availability.allows(.photosRec709) {
                formatRow(.photosRec709, availability)
            }

            Button {
                WT.hapticLight()
                router.openOffload(bundle)
            } label: {
                ExportRowLabel(
                    badge: .symbol("laptopcomputer.and.iphone"),
                    title: "Send to Mac",
                    subtitle: "Over the same Wi-Fi",
                    trailing: .symbol("chevron.right")
                )
            }
            .accessibilityIdentifier("export.offload")

            ForEach(drives) { drive in
                driveRow(drive, isOnly: drives.count == 1)
            }
        }
    }

    private var locationSection: some View {
        Section {
            Toggle("Include Location", isOn: $includeLocation)
                .witnessSwitch()
                .disabled(isRunning)
                .accessibilityIdentifier("export.include_location")
        } footer: {
            Text("Adds where this was filmed. Send to Mac and Copy to Drive always keep it.")
        }
    }

    @ViewBuilder
    private func moreSection(_ availability: ExportAvailability) -> some View {
        Section {
            Button {
                WT.hapticSelect()
                router.exportExpanded.toggle()
            } label: {
                HStack(spacing: 12) {
                    Text("More Apps & Formats")
                        .foregroundStyle(Color.primary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                        .rotationEffect(.degrees(router.exportExpanded ? 90 : 0))
                }
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
            }
            .id(Anchor.more)
            .accessibilityValue(router.exportExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("export.more")
        }

        if router.exportExpanded {
            ForEach(moreGroups(availability)) { group in
                Section(group.title) {
                    ForEach(group.formats) { format in
                        formatRow(format, availability)
                    }
                }
            }

            Section("Original") {
                formatRow(.witnessBundle, availability)
                Button {
                    WT.hapticLight()
                    router.openFiles(bundle)
                } label: {
                    ExportRowLabel(
                        badge: .symbol("folder"),
                        title: "Browse Files",
                        subtitle: "Open or share a single file",
                        trailing: .symbol("chevron.right")
                    )
                }
                .accessibilityIdentifier("export.browse_files")
            }
        }
    }

    /// Everything else this recording can make, without repeating a row from the top.
    private func moreGroups(_ availability: ExportAvailability) -> [FormatGroup] {
        let shown = Set(availability.topPicks(for: store.setupMode, isScan: bundle.isScan))
        let all: [FormatGroup] = [
            FormatGroup(title: "Edit and grade", formats: [.resolveZip, .finalCutZip, .photosAgX, .photosHDR]),
            FormatGroup(title: "3D", formats: [.openUSDZip, .nukeZip, .meshUSDZ, .meshGLB, .meshOBJ, .meshPLY, .colmap3DGS]),
            FormatGroup(title: "On set", formats: [.setReportPDF, .setReportCSV, .floorPlanPDF, .floorPlanSVG, .liveLinkFaceCSV]),
            FormatGroup(title: "Light and sound", formats: [.hdriEXR, .hdriHDR, .audioStems]),
        ]
        return all.compactMap { group in
            let formats = group.formats.filter { availability.allows($0) && !shown.contains($0) }
            return formats.isEmpty ? nil : FormatGroup(title: group.title, formats: formats)
        }
    }

    // MARK: - Rows

    private func formatRow(_ format: ExportFormat, _ availability: ExportAvailability) -> some View {
        let isActive = isRunning && isThisRecording && Self.activeJob?.driveName == nil
            && store.exportProgress?.format == format
        return Button {
            begin(format)
        } label: {
            ExportRowLabel(
                badge: format.exportBadge,
                title: availability.title(for: format),
                subtitle: contents(of: format, availability),
                trailing: isActive ? .spinner : .symbol(format.savesToPhotos ? "arrow.down.to.line" : "arrow.up.right")
            )
        }
        .disabled(isRunning)
        .accessibilityHint(format.savesToPhotos ? "Saves to Photos" : "Opens the share sheet when it is ready")
        .accessibilityIdentifier("export.format.\(format.rawValue)")
    }

    private func driveRow(_ drive: StorageTarget, isOnly: Bool) -> some View {
        // A drive that does not report its size is still worth trying.
        let isTooSmall = drive.totalBytes > 0 && drive.freeBytes < bundle.sizeBytes
        let free = Formatters.bytes(drive.freeBytes)
        let space = isTooSmall
            ? "Needs \(Formatters.bytes(bundle.sizeBytes)) free. \(free) available."
            : "\(free) free"
        return Button {
            copy(to: drive)
        } label: {
            ExportRowLabel(
                badge: .symbol("externaldrive"),
                title: isOnly ? "Copy to Drive" : "Copy to \(drive.name)",
                subtitle: isOnly && !isTooSmall ? "\(drive.name) · \(space)" : space,
                trailing: .symbol("arrow.down.to.line")
            )
        }
        .disabled(isRunning || isTooSmall)
        .accessibilityIdentifier("export.copy.\(drive.id)")
    }

    /// Connected drives with a folder to write to, except the one this recording is already on.
    private var drives: [StorageTarget] {
        store.storageTargets.filter { target in
            guard target.kind != .internalDisk, target.isConnected, let root = target.url else { return false }
            let rootPath = root.standardizedFileURL.path
            return !bundle.url.standardizedFileURL.path.hasPrefix(rootPath + "/")
        }
    }

    /// What is really inside. App packs name only the parts this recording has, then the camera data.
    private func contents(of format: ExportFormat, _ availability: ExportAvailability) -> String {
        if availability.floorPlan == .slice {
            switch format {
            case .floorPlanPDF: return "Outline cut from the 3D scan, with overall size"
            case .floorPlanSVG: return "Editable outline for design apps"
            default: break
            }
        }

        let video = availability.hasVideo ? "video" : nil
        let scan = availability.hasMesh ? "3D scan" : nil
        let light = availability.hasEXR || availability.hasRadiance ? "lighting" : nil
        let sound = availability.hasAudio ? "sound" : nil

        let parts: [String?]
        var ending = ""
        switch format {
        case .blenderZip:
            parts = [video, scan, light, sound]
        case .afterEffectsZip:
            parts = [video, sound]
            ending = ", with a setup script"
        case .houdiniZip, .openUSDZip:
            parts = [video, scan, light]
        case .nukeZip:
            parts = [video, light]
        case .resolveZip:
            return [format.subtitle, availability.cameraLine].compactMap(\.self).joined(separator: "\n")
        default:
            return format.subtitle
        }

        let list = parts.compactMap(\.self).formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
        guard let first = list.first else { return format.subtitle }
        let sentence = first.uppercased() + list.dropFirst() + ending
        return [sentence, availability.cameraLine].compactMap(\.self).joined(separator: "\n")
    }

    // MARK: - Progress

    private var isRunning: Bool {
        guard let progress = store.exportProgress else { return false }
        return !isFinished(progress)
    }

    private var isThisRecording: Bool { Self.activeJob?.bundleID == bundle.id }

    private func isFinished(_ progress: ExportProgress) -> Bool {
        progress.isDone || progress.errorMessage != nil
    }

    /// Another recording's export shows only while it runs, to explain why the rows are waiting.
    private var visibleProgress: ExportProgress? {
        guard let progress = store.exportProgress else { return nil }
        return isThisRecording || !isFinished(progress) ? progress : nil
    }

    private func progressSection(_ progress: ExportProgress) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                if let error = progress.errorMessage {
                    status(
                        error.isEmpty ? "Couldn’t export. Try again." : error,
                        symbol: "exclamationmark.triangle.fill",
                        color: WT.caution
                    )
                    .accessibilityIdentifier("export.progress.error")
                    HStack {
                        Spacer()
                        Button("Dismiss", action: clearProgress)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .accessibilityIdentifier("export.dismiss")
                    }
                } else if progress.isDone {
                    finishedContent(progress)
                } else {
                    runningContent(progress)
                }
            }
            .padding(.vertical, 6)
            .id(Anchor.progress)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("export.progress")
        }
    }

    @ViewBuilder
    private func runningContent(_ progress: ExportProgress) -> some View {
        let fraction = progress.fraction.isFinite ? min(max(progress.fraction, 0), 1) : 0
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(jobTitle(progress))
                    .font(.headline)
                if !progress.label.isEmpty {
                    Text(progress.label)
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Text(WT.percentString(fraction))
                .font(.headline)
                .monospacedDigit()
                .accessibilityIdentifier("export.progress.percent")
        }
        ProgressView(value: fraction)
            .accessibilityLabel(jobTitle(progress))
            .accessibilityIdentifier("export.progress.bar")
        HStack {
            Spacer()
            Button("Cancel") {
                WT.hapticLight()
                Self.activeJob = nil
                store.backend?.cancelExport()
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .accessibilityIdentifier("export.cancel")
        }
    }

    @ViewBuilder
    private func finishedContent(_ progress: ExportProgress) -> some View {
        let driveName = Self.activeJob?.driveName
        let message = progress.savedToPhotos
            ? "Saved to Photos"
            : driveName.map { "Copied to \($0)" } ?? "\(jobTitle(progress)) is ready"
        status(message, symbol: "checkmark.circle.fill", color: WT.ok)
        HStack(spacing: 10) {
            Spacer()
            if let url = progress.outputURL, !progress.savedToPhotos, driveName == nil {
                Button("Share Again") {
                    WT.hapticLight()
                    shareItem = ShareItem(url: url)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("export.share_again")
            }
            Button("Done", action: clearProgress)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("export.done")
        }
    }

    private func status(_ message: String, symbol: String, color: Color) -> some View {
        Label {
            Text(message)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }

    private func jobTitle(_ progress: ExportProgress) -> String {
        let job = Self.activeJob
        let action = job?.driveName.map { "Copy to \($0)" }
            ?? availability?.title(for: progress.format) ?? progress.format.label
        guard let job, job.bundleID != bundle.id else { return action }
        return "\(action) · \(job.title)"
    }

    // MARK: - Actions

    private func begin(_ format: ExportFormat) {
        guard !isRunning, availability?.allows(format) == true else { return }
        start(driveName: nil) {
            var options = ExportOptions()
            options.includeLocation = includeLocation && availability?.hasLocationData == true
            store.backend?.startExport(bundle: bundle, format: format, options: options)
        }
    }

    private func copy(to drive: StorageTarget) {
        guard !isRunning else { return }
        start(driveName: drive.name) {
            store.backend?.copyBundleToStorage(bundle: bundle, targetID: drive.id)
        }
    }

    private func start(driveName: String?, _ work: () -> Void) {
        WT.hapticLight()
        store.exportProgress = nil
        Self.activeJob = ActiveJob(bundleID: bundle.id, title: displayTitle, driveName: driveName)
        work()
        runToken += 1
    }

    private func handle(_ progress: ExportProgress?) {
        guard let progress else {
            Self.activeJob = nil
            return
        }
        guard isThisRecording, isFinished(progress) else { return }
        if progress.errorMessage != nil {
            WT.hapticNotify(.error)
            return
        }
        WT.hapticNotify(.success)
        if let url = progress.outputURL, !progress.savedToPhotos, Self.activeJob?.driveName == nil {
            shareItem = ShareItem(url: url)
        }
    }

    private func clearProgress() {
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            store.exportProgress = nil
            Self.activeJob = nil
        }
    }
}

// MARK: - Row

/// Letters for apps, symbols for files. Never a logo.
private enum ExportBadge {
    case letters(String)
    case symbol(String)
}

private struct ExportRowLabel: View {
    enum Trailing: Equatable {
        case symbol(String)
        case spinner
    }

    let badge: ExportBadge
    let title: String
    let subtitle: String
    let trailing: Trailing

    @Environment(\.isEnabled) private var isEnabled
    @ScaledMetric(relativeTo: .body) private var badgeSize: CGFloat = 34

    var body: some View {
        HStack(spacing: 12) {
            badgeView
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(Color.primary)
                Text(subtitle)
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)

            switch trailing {
            case .symbol(let name):
                Image(systemName: name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                    .accessibilityHidden(true)
            case .spinner:
                ProgressView()
            }
        }
        .frame(minHeight: WT.hitMin)
        .contentShape(Rectangle())
        // Waiting rows fade; the one being made stays bright beside its spinner.
        .opacity(isEnabled || trailing == .spinner ? 1 : 0.4)
    }

    private var badgeView: some View {
        RoundedRectangle(cornerRadius: badgeSize * 0.26, style: .continuous)
            .fill(Color.white.opacity(0.10))
            .frame(width: badgeSize, height: badgeSize)
            .overlay {
                switch badge {
                case .letters(let letters):
                    Text(letters)
                        .font(.system(size: badgeSize * 0.44, weight: .semibold))
                case .symbol(let name):
                    Image(systemName: name)
                        .font(.system(size: badgeSize * 0.44, weight: .medium))
                }
            }
            .foregroundStyle(Color.primary)
            .accessibilityHidden(true)
    }
}

private extension ExportFormat {
    var savesToPhotos: Bool {
        switch self {
        case .photosRec709, .photosAgX, .photosHDR: true
        default: false
        }
    }

    var exportBadge: ExportBadge {
        switch self {
        case .blenderZip: .letters("Bl")
        case .afterEffectsZip: .letters("Ae")
        case .premiereZip: .letters("Pr")
        case .houdiniZip: .letters("H")
        case .resolveZip: .letters("DR")
        case .finalCutZip: .letters("FC")
        case .openUSDZip: .letters("3D")
        case .nukeZip: .letters("Nk")
        case .witnessBundle: .symbol("film")
        case .rawZip, .vfxPackZip: .symbol("doc.zipper")
        case .photosRec709, .photosAgX, .photosHDR: .symbol("photo")
        case .meshUSDZ, .meshGLB, .meshPLY, .meshOBJ: .symbol("cube")
        case .colmap3DGS: .symbol("circle.hexagongrid")
        case .hdriEXR, .hdriHDR: .symbol("sun.max")
        case .audioStems: .symbol("waveform")
        case .floorPlanPDF, .floorPlanSVG: .symbol("square.split.bottomrightquarter")
        case .setReportPDF: .symbol("doc.text")
        case .setReportCSV: .symbol("tablecells")
        case .liveLinkFaceCSV: .symbol("face.smiling")
        }
    }
}
