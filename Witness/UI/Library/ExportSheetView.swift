import SwiftUI

struct ExportSheetView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let bundle: RecordingBundle
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var options = ExportOptions()
    @State private var showColmapOptions = false
    @State private var presentedModal: PresentedModal?
    @State private var pendingShareURL: URL?
    @State private var localToast: String?

    @State private var didAppear = false
    @State private var exportRunToken = 0
    @State private var handledSuccessToken = -1
    @State private var handledErrorToken = -1
    @State private var lastHandledURL: URL?
    @State private var lastHandledSavedToPhotos = false
    @State private var lastHandledError: String?
    @State private var lastHandledProgress: ExportProgress?
    @State private var copyRunToken: Int?

    /// Tracks which bundle (and whether it is an SSD copy) owns the global `store.exportProgress`
    /// across sheet close/reopen, since `ExportProgress` does not yet carry `bundleID`/`isStorageCopy`.
    private struct ActiveExportJob: Equatable {
        let bundleID: String
        let bundleName: String
        let isStorageCopy: Bool
    }

    @MainActor private static var activeJob: ActiveExportJob?

    private static let packageFormats: [ExportFormat] = [.witnessBundle, .vfxPackZip]
    private static let photosFormats: [ExportFormat] = [.photosRec709, .photosAgX, .photosHDR]
    private static let meshFormats: [ExportFormat] = [.meshUSDZ, .meshGLB, .meshPLY, .meshOBJ, .colmap3DGS]
    private static let lightingFormats: [ExportFormat] = [.hdriEXR, .hdriHDR]
    private static let audioFormats: [ExportFormat] = [.audioStems]

    private enum PresentedModal: Identifiable {
        case share(URL)
        case offload

        var id: String {
            switch self {
            case .share(let url): "share_\(url.absoluteString)"
            case .offload: "offload"
            }
        }
    }

    private struct FormatAvailability {
        let isAvailable: Bool
        let reason: String?

        static let available = FormatAvailability(isAvailable: true, reason: nil)
        static func unavailable(_ reason: String) -> FormatAvailability {
            FormatAvailability(isAvailable: false, reason: reason)
        }
    }

    private var bundleTitle: String {
        if let code = bundle.slateCode, !code.isEmpty {
            return code
        }
        return bundle.name
    }

    private var isExportRunning: Bool {
        guard let progress = store.exportProgress else { return false }
        return !progress.isDone && progress.errorMessage == nil
    }

    private var isProgressForThisBundle: Bool {
        guard store.exportProgress != nil else { return false }
        return Self.activeJob?.bundleID == bundle.id
    }

    private var isCurrentJobStorageCopy: Bool {
        if let job = Self.activeJob {
            return job.isStorageCopy
        }
        return copyRunToken != nil && copyRunToken == exportRunToken
    }

    private var visibleProgress: ExportProgress? {
        guard let progress = store.exportProgress else { return nil }
        if isProgressForThisBundle { return progress }
        // Show another bundle's job only while it is still running so the user knows why rows are busy.
        return (!progress.isDone && progress.errorMessage == nil) ? progress : nil
    }

    private var externalTargets: [StorageTarget] {
        store.storageTargets.filter {
            $0.kind != .internalDisk && $0.isConnected && ($0.kind != .avExternal || $0.url != nil)
        }
    }

    private var maxFramesBinding: Binding<Double> {
        Binding(
            get: { Double(options.colmapMaxFrames) },
            set: { options.colmapMaxFrames = min(max(Int($0.rounded()), 20), 400) }
        )
    }

    private var offloadSubtitle: String {
        if store.offload.isRunning, !store.offload.urlString.isEmpty {
            return store.offload.urlString
        }
        return "Browser download over local Wi-Fi"
    }

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Export",
                subtitle: "\(bundleTitle) · \(Formatters.bytes(bundle.sizeBytes))",
                onClose: {
                    clearFinishedExportProgress()
                    onClose()
                },
                closeID: "export.close"
            )

            GeometryReader { geo in
                let twoColumn = geo.size.width >= 680
                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical) {
                        VStack(spacing: 18) {
                            Color.clear
                                .frame(height: 0)
                                .id("export.top")

                            if let progress = visibleProgress {
                                progressSection(progress)
                                    .transition(.opacity)
                            }

                            if twoColumn {
                                HStack(alignment: .top, spacing: 16) {
                                    VStack(spacing: 18) {
                                        formatSection(title: "Package", formats: Self.packageFormats)
                                        formatSection(title: "Video to Photos", formats: Self.photosFormats)
                                        formatSection(title: "Lighting", formats: Self.lightingFormats)
                                        formatSection(title: "Audio", formats: Self.audioFormats)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .top)

                                    VStack(spacing: 18) {
                                        formatSection(title: "3D & Photogrammetry", formats: Self.meshFormats)
                                        optionsSection
                                        if !externalTargets.isEmpty {
                                            externalStorageSection
                                        }
                                        offloadSection
                                    }
                                    .frame(maxWidth: .infinity, alignment: .top)
                                }
                            } else {
                                formatSection(title: "Package", formats: Self.packageFormats)
                                formatSection(title: "Video to Photos", formats: Self.photosFormats)
                                formatSection(title: "3D & Photogrammetry", formats: Self.meshFormats)
                                formatSection(title: "Lighting", formats: Self.lightingFormats)
                                formatSection(title: "Audio", formats: Self.audioFormats)
                                optionsSection
                                if !externalTargets.isEmpty {
                                    externalStorageSection
                                }
                                offloadSection
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .padding(.bottom, 28)
                        .animation(WT.motion(WT.spring, reduce: reduceMotion), value: visibleProgress != nil)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                    .scrollEdgeEffectStyle(.soft, for: .vertical)
                    .onChange(of: store.exportProgress) { old, new in
                        handleProgressChange(old: old, new: new, scrollProxy: scrollProxy)
                    }
                }
            }
        }
        .background(WT.sheet.ignoresSafeArea())
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .overlay(alignment: .bottom) {
            if let message = localToast {
                TimedToastView(message: message) {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        localToast = nil
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: $presentedModal, onDismiss: { handleModalDismissed() }) { modal in
            switch modal {
            case .share(let url):
                ShareSheet(items: [url]) {
                    if case .share = presentedModal {
                        presentedModal = nil
                    }
                }
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
            case .offload:
                OffloadSheetView(store: store, selectedBundle: bundle) {
                    presentedModal = nil
                }
                .presentationBackground(WT.sheet)
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
            }
        }
        .onAppear {
            if store.exportProgress == nil {
                Self.activeJob = nil
            }
            if !didAppear {
                didAppear = true
                if let existing = store.exportProgress {
                    if let err = existing.errorMessage {
                        handledErrorToken = exportRunToken
                        lastHandledError = err
                        lastHandledProgress = existing
                    } else if existing.isDone {
                        handledSuccessToken = exportRunToken
                        lastHandledURL = existing.outputURL
                        lastHandledSavedToPhotos = existing.savedToPhotos
                        lastHandledProgress = existing
                    }
                }
            }
            store.backend?.refreshStorageTargets()
        }
        .onDisappear {
            clearFinishedExportProgress()
        }
    }

    private func clearFinishedExportProgress() {
        if let progress = store.exportProgress, progress.isDone || progress.errorMessage != nil {
            store.exportProgress = nil
            Self.activeJob = nil
        } else if store.exportProgress == nil {
            Self.activeJob = nil
        }
    }

    // MARK: - Live Progress Section

    private func progressSection(_ p: ExportProgress) -> some View {
        let clamped = p.fraction.isFinite ? min(max(p.fraction, 0), 1) : 0
        let errorText = p.errorMessage.map { $0.isEmpty ? "Export failed." : $0 }
        let belongsHere = isProgressForThisBundle
        let isStorageCopy = isCurrentJobStorageCopy
        let heading: String = {
            if belongsHere {
                return isStorageCopy ? "Copy to External Drive" : p.format.label
            }
            let otherName = Self.activeJob?.bundleName ?? "Another bundle"
            return "\(isStorageCopy ? "Copying" : p.format.label) · \(otherName)"
        }()

        return WitnessSection {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(heading)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WT.ink)
                            .lineLimit(1)
                        if !p.label.isEmpty, p.label != errorText {
                            Text(p.label)
                                .font(.system(size: 12.5).monospacedDigit())
                                .foregroundStyle(WT.inkSecondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(WT.percentString(p.fraction))
                        .font(WT.mono(14, weight: .semibold))
                        .foregroundStyle(errorText != nil ? WT.inkTertiary : WT.ink)
                        .accessibilityIdentifier("export.progress.percent")
                }

                ProgressView(value: clamped)
                    .progressViewStyle(.linear)
                    .tint(WT.ink)
                    .accessibilityLabel("\(p.format.label) progress")
                    .accessibilityValue(WT.percentString(p.fraction))
                    .accessibilityIdentifier("export.progress.bar")

                if let err = errorText {
                    HStack(alignment: .center, spacing: 10) {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(WT.tally)
                                .padding(.top, 1.5)
                            Text(err)
                                .font(.system(size: 13))
                                .foregroundStyle(WT.tally)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("export.progress.error")

                        dismissProgressButton
                    }
                } else if !p.isDone {
                    Button {
                        WT.hapticLight()
                        Self.activeJob = nil
                        store.backend?.cancelExport()
                    } label: {
                        Text("Cancel")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(WT.ink)
                            .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                            .background(WT.elevated, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle(pressedScale: 0.98))
                    .accessibilityLabel("Cancel export")
                    .accessibilityIdentifier("export.cancel")
                } else if belongsHere && p.savedToPhotos {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            statusCheckLabel("Saved to Photos")
                            Spacer(minLength: 8)
                            dismissProgressButton
                        }
                        if let url = p.outputURL, !isStorageCopy {
                            HStack {
                                Spacer()
                                shareAgainButton(url: url)
                            }
                        }
                    }
                } else if belongsHere && isStorageCopy {
                    HStack(spacing: 10) {
                        statusCheckLabel("Copied to drive")
                        Spacer(minLength: 8)
                        dismissProgressButton
                    }
                } else if belongsHere, let url = p.outputURL {
                    HStack(spacing: 10) {
                        statusCheckLabel("Ready to share")
                        Spacer(minLength: 8)
                        shareAgainButton(url: url)
                    }
                } else {
                    HStack(spacing: 10) {
                        statusCheckLabel("Complete")
                        Spacer(minLength: 8)
                        dismissProgressButton
                    }
                }
            }
            .padding(14)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.progress")
    }

    private func statusCheckLabel(_ text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(WT.ok)
            Text(text)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WT.ink)
                .lineLimit(1)
        }
    }

    private var dismissProgressButton: some View {
        Button {
            WT.hapticLight()
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                store.exportProgress = nil
                Self.activeJob = nil
            }
        } label: {
            Text("Dismiss")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WT.ink)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(WT.elevated, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel("Dismiss export status")
        .accessibilityIdentifier("export.dismiss")
    }

    private func shareAgainButton(url: URL) -> some View {
        Button {
            WT.hapticLight()
            presentShare(url)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("Share Again")
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(WT.base)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(WT.ink, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel("Share Again")
        .accessibilityIdentifier("export.share_again")
    }

    // MARK: - Format Sections

    private func formatSection(title: String, formats: [ExportFormat]) -> some View {
        WitnessSection(title: title) {
            VStack(spacing: 0) {
                ForEach(Array(formats.enumerated()), id: \.element.id) { index, format in
                    if index > 0 {
                        WitnessDivider()
                    }
                    formatRow(format)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        }
    }

    private func formatRow(_ format: ExportFormat) -> some View {
        let state = availability(for: format)
        let isThisRunning = isExportRunning && isProgressForThisBundle && !isCurrentJobStorageCopy && store.exportProgress?.format == format
        let isBlockedByOther = isExportRunning && !isThisRunning
        let isDisabled = !state.isAvailable || isExportRunning
        let detail = state.isAvailable ? subtitle(for: format) : (state.reason ?? "Unavailable")

        let titleColor: Color = {
            if !state.isAvailable { return WT.inkTertiary }
            if isBlockedByOther { return WT.ink.opacity(0.45) }
            return WT.ink
        }()

        let detailColor: Color = {
            if !state.isAvailable { return WT.inkTertiary }
            if isBlockedByOther { return WT.inkTertiary.opacity(0.75) }
            return WT.inkSecondary
        }()

        return Button {
            beginExport(format)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(format.label)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.92)
                    Text(detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(detailColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isThisRunning {
                    ProgressView()
                        .controlSize(.small)
                        .tint(WT.ink)
                        .frame(width: 20, height: 20)
                } else if state.isAvailable {
                    Image(systemName: isPhotosFormat(format) ? "arrow.down.to.line" : "arrow.up.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isBlockedByOther ? WT.inkTertiary.opacity(0.35) : WT.inkTertiary)
                        .frame(width: 20, height: 20)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(ExportRowPressStyle())
        .disabled(isDisabled)
        .accessibilityIdentifier("export.format.\(format.rawValue)")
        .accessibilityLabel(format.label)
        .accessibilityValue(
            state.isAvailable
                ? (isThisRunning ? "Exporting" : detail)
                : "Unavailable, \(detail)"
        )
        .accessibilityHint(
            isDisabled
                ? ""
                : (isPhotosFormat(format) ? "Exports and saves to Photos" : "Exports and opens the share sheet")
        )
    }

    // MARK: - Export Options

    private var optionsSection: some View {
        WitnessSection(title: "Export Options") {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("PLY Encoding")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    WitnessSegmentedBar(
                        items: [false, true],
                        selection: $options.plyASCII,
                        label: { $0 ? "ASCII" : "Binary" },
                        idPrefix: "export.ply",
                        compact: true
                    )
                    .frame(width: 148)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(minHeight: 50)

                WitnessDivider()

                Button {
                    WT.hapticSelect()
                    withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                        showColmapOptions.toggle()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("COLMAP / 3DGS Options")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                        Spacer(minLength: 6)
                        if !showColmapOptions {
                            Text("\(options.colmapMaxFrames) max")
                                .font(.system(size: 13).monospacedDigit())
                                .foregroundStyle(WT.inkTertiary)
                                .lineLimit(1)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                            .rotationEffect(.degrees(showColmapOptions ? 90 : 0))
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ExportRowPressStyle())
                .accessibilityLabel("COLMAP / 3DGS Options")
                .accessibilityValue(showColmapOptions ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("export.colmap.disclosure")

                if showColmapOptions {
                    VStack(spacing: 0) {
                        WitnessDivider()
                        WitnessSliderRow(
                            title: "Min Spacing",
                            valueText: String(format: "%.2f m", options.colmapMinSpacingM),
                            value: $options.colmapMinSpacingM,
                            range: 0.05...1.0,
                            step: 0.05,
                            accessibilityID: "export.colmap.min_spacing"
                        )

                        WitnessDivider()
                        WitnessSliderRow(
                            title: "Min Angle",
                            valueText: "\(Int(options.colmapMinAngleDeg.rounded()))°",
                            value: $options.colmapMinAngleDeg,
                            range: 5...45,
                            step: 1,
                            accessibilityID: "export.colmap.min_angle"
                        )

                        WitnessDivider()
                        WitnessSliderRow(
                            title: "Max Frames",
                            valueText: "\(options.colmapMaxFrames)",
                            value: maxFramesBinding,
                            range: 20...400,
                            step: 10,
                            accessibilityID: "export.colmap.max_frames"
                        )

                        WitnessDivider()
                        WitnessSliderRow(
                            title: "Sharpness Cutoff",
                            valueText: WT.percentString(options.colmapSharpnessPercentile),
                            value: $options.colmapSharpnessPercentile,
                            range: 0.1...0.9,
                            step: 0.05,
                            accessibilityID: "export.colmap.sharpness"
                        )

                        WitnessDivider()
                        Toggle(isOn: $options.includeDepthInColmap) {
                            Text("Include Depth")
                                .font(.system(size: 15))
                        }
                        .toggleStyle(.witness)
                        .padding(.horizontal, 14)
                        .accessibilityIdentifier("export.colmap.include_depth")
                    }
                    .transition(.opacity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        }
    }

    // MARK: - Copy to USB-C SSD

    private var externalStorageSection: some View {
        WitnessSection(title: "Copy to USB-C SSD") {
            VStack(spacing: 0) {
                ForEach(Array(externalTargets.enumerated()), id: \.element.id) { index, target in
                    if index > 0 {
                        WitnessDivider()
                    }
                    externalStorageRow(target)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        }
    }

    private func externalStorageRow(_ target: StorageTarget) -> some View {
        let insufficient = target.totalBytes > 0 && target.freeBytes < bundle.sizeBytes
        let canCopy = !isExportRunning && !insufficient
        let detail = storageSubtitle(for: target, insufficient: insufficient)
        let hasWarning = insufficient || !target.warnings.isEmpty

        return HStack(spacing: 12) {
            Image(systemName: "externaldrive")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(target.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(hasWarning ? WT.caution : WT.inkSecondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                copyToStorage(target)
            } label: {
                Text("Copy")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(canCopy ? WT.base : WT.inkTertiary)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(
                        canCopy ? WT.ink : WT.elevated,
                        in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                    )
                    .frame(minWidth: 64, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.96))
            .disabled(!canCopy)
            .accessibilityLabel("Copy to \(target.name)")
            .accessibilityValue(detail)
            .accessibilityIdentifier("export.copy.\(target.id)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 54)
    }

    private func storageSubtitle(for target: StorageTarget, insufficient: Bool) -> String {
        let free = "\(Formatters.bytes(target.freeBytes)) free"
        if insufficient {
            return "\(free) · Not enough space"
        }
        var parts = [free]
        if let mbps = target.measuredWriteMBps, mbps.isFinite, mbps > 0 {
            parts.append("\(Int(mbps.rounded())) MB/s")
        }
        if let warning = target.warnings.first, !warning.isEmpty {
            parts.append(warning)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Wi-Fi Offload

    private var offloadSection: some View {
        WitnessSection(title: "Network") {
            Button {
                WT.hapticLight()
                presentedModal = .offload
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "wifi")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wi-Fi Offload")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WT.ink)
                            .lineLimit(1)
                        Text(offloadSubtitle)
                            .font(.system(size: 12.5).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if store.offload.isRunning {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(WT.ok)
                                .frame(width: 6, height: 6)
                            Text("Live")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(WT.inkSecondary)
                        }
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WT.inkTertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(ExportRowPressStyle())
            .clipShape(RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
            .accessibilityIdentifier("export.offload")
            .accessibilityLabel("Wi-Fi Offload")
            .accessibilityValue(store.offload.isRunning ? "Server running" : "Browser download over local Wi-Fi")
        }
    }

    // MARK: - Availability & Actions

    private func availability(for format: ExportFormat) -> FormatAvailability {
        switch format {
        case .witnessBundle:
            return .available
        case .vfxPackZip:
            return (bundle.hasVideo && bundle.primaryVideoURL != nil)
                ? .available
                : .unavailable("Requires video in bundle")
        case .photosRec709, .photosAgX:
            return bundle.hasVideo
                ? .available
                : .unavailable("No video")
        case .photosHDR:
            guard bundle.hasVideo else { return .unavailable("No video") }
            return bundle.primaryColorSpace == .hlgBT2020
                ? .available
                : .unavailable("Requires HDR/HLG take")
        case .meshUSDZ:
            return (bundle.hasMesh || bundle.hasObjectScan || bundle.hasRoomPlan)
                ? .available
                : .unavailable("No 3D scan in bundle")
        case .meshGLB, .meshPLY, .meshOBJ:
            return bundle.hasMesh
                ? .available
                : .unavailable("No 3D mesh in bundle")
        case .colmap3DGS:
            return (bundle.hasMesh || bundle.hasVideo)
                ? .available
                : .unavailable("No video or 3D mesh in bundle")
        case .hdriEXR:
            return hasNonEmptyBundleFile(["hdri/env.exr", "hdri/probe.exr"])
                ? .available
                : .unavailable(bundle.hasHDRI ? "No .exr HDRI in bundle" : "No HDRI in bundle")
        case .hdriHDR:
            return hasNonEmptyBundleFile(["hdri/env.hdr", "hdri/probe.hdr"])
                ? .available
                : .unavailable(bundle.hasHDRI ? "No .hdr HDRI in bundle" : "No HDRI in bundle")
        case .audioStems:
            return (bundle.hasVideo || bundle.hasRoomTone || bundle.hasIR || LibraryView.hasAudioStems(in: bundle))
                ? .available
                : .unavailable("No audio in bundle")
        }
    }

    private func hasNonEmptyBundleFile(_ relPaths: [String]) -> Bool {
        let fm = FileManager.default
        for rel in relPaths {
            let url = bundle.url.appending(path: rel)
            if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
               size > 0 {
                return true
            }
        }
        return false
    }

    private func subtitle(for format: ExportFormat) -> String {
        if format == .meshPLY && options.plyASCII {
            return "ASCII with normals, RGB, confidence"
        }
        return format.subtitle
    }

    private func isPhotosFormat(_ format: ExportFormat) -> Bool {
        switch format {
        case .photosRec709, .photosAgX, .photosHDR:
            return true
        case .witnessBundle, .vfxPackZip, .meshUSDZ, .meshGLB, .meshPLY, .meshOBJ, .colmap3DGS, .hdriEXR, .hdriHDR, .audioStems:
            return false
        }
    }

    private func beginExport(_ format: ExportFormat) {
        guard !isExportRunning, availability(for: format).isAvailable else { return }
        WT.hapticLight()
        let token = exportRunToken &+ 1
        exportRunToken = token
        copyRunToken = nil
        lastHandledProgress = nil
        pendingShareURL = nil
        localToast = nil
        if store.exportProgress?.isDone == true || store.exportProgress?.errorMessage != nil {
            store.exportProgress = nil
        }
        Self.activeJob = ActiveExportJob(bundleID: bundle.id, bundleName: bundleTitle, isStorageCopy: false)
        store.backend?.startExport(bundle: bundle, format: format, options: options)
        if let immediate = store.exportProgress, immediate.isDone || immediate.errorMessage != nil {
            handleProgressOutcome(immediate, token: token)
        }
    }

    private func copyToStorage(_ target: StorageTarget) {
        guard !isExportRunning, target.kind != .avExternal || target.url != nil else { return }
        WT.hapticLight()
        let token = exportRunToken &+ 1
        exportRunToken = token
        copyRunToken = token
        lastHandledProgress = nil
        pendingShareURL = nil
        localToast = nil
        if store.exportProgress?.isDone == true || store.exportProgress?.errorMessage != nil {
            store.exportProgress = nil
        }
        Self.activeJob = ActiveExportJob(bundleID: bundle.id, bundleName: bundleTitle, isStorageCopy: true)
        let before = store.exportProgress
        store.backend?.copyBundleToStorage(bundle: bundle, targetID: target.id)
        let message = "Copying to \(target.name)"
        store.showToast(message)
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            localToast = message
        }
        if let immediate = store.exportProgress, immediate != before, (immediate.isDone || immediate.errorMessage != nil) {
            handleProgressOutcome(immediate, token: token)
        }
    }

    private func handleProgressChange(old: ExportProgress?, new: ExportProgress?, scrollProxy: ScrollViewProxy) {
        guard let new else {
            pendingShareURL = nil
            lastHandledProgress = nil
            Self.activeJob = nil
            return
        }

        let isNewAppearance = old == nil
            || (old?.isDone == true && !new.isDone)
            || (old?.errorMessage != nil && new.errorMessage == nil && !new.isDone)
            || old?.format != new.format

        if isNewAppearance {
            withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                scrollProxy.scrollTo("export.top", anchor: .top)
            }
        }

        if new == lastHandledProgress {
            return
        }

        var token = exportRunToken
        let transitionedFromIdleOrRunning = old == nil || old?.isDone != true || old?.format != new.format
        if transitionedFromIdleOrRunning && (handledSuccessToken == token || handledErrorToken == token) {
            token &+= 1
            exportRunToken = token
        }

        if new.isDone || new.errorMessage != nil {
            handleProgressOutcome(new, token: token)
        }
    }

    private func handleProgressOutcome(_ progress: ExportProgress, token: Int) {
        guard isProgressForThisBundle else {
            lastHandledProgress = progress
            return
        }
        if let err = progress.errorMessage {
            guard handledErrorToken != token || lastHandledError != err else { return }
            handledErrorToken = token
            lastHandledError = err
            lastHandledProgress = progress
            if copyRunToken == token { copyRunToken = nil }
            WT.hapticNotify(.error)
            return
        }

        guard progress.isDone else { return }
        let succeeded = progress.savedToPhotos || progress.outputURL != nil
        guard succeeded else {
            lastHandledProgress = progress
            return
        }

        let alreadyHandled = handledSuccessToken == token
            && lastHandledURL == progress.outputURL
            && lastHandledSavedToPhotos == progress.savedToPhotos
        guard !alreadyHandled else { return }

        handledSuccessToken = token
        lastHandledURL = progress.outputURL
        lastHandledSavedToPhotos = progress.savedToPhotos
        lastHandledProgress = progress

        let isStorageCopy = (copyRunToken == token) || (Self.activeJob?.isStorageCopy == true)
        if copyRunToken == token { copyRunToken = nil }
        WT.hapticNotify(.success)
        if let url = progress.outputURL, !progress.savedToPhotos, !isStorageCopy {
            presentShare(url)
        }
    }

    private func presentShare(_ url: URL) {
        switch presentedModal {
        case .none:
            presentedModal = .share(url)
        case .offload:
            pendingShareURL = url
        case .share(let current):
            if current != url {
                pendingShareURL = url
                presentedModal = nil
            }
        }
    }

    private func handleModalDismissed() {
        guard let next = pendingShareURL else { return }
        pendingShareURL = nil
        if let progress = store.exportProgress,
           isProgressForThisBundle,
           !isCurrentJobStorageCopy,
           progress.isDone,
           progress.errorMessage == nil,
           !progress.savedToPhotos,
           progress.outputURL == next {
            presentedModal = .share(next)
        }
    }
}

private struct ExportRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? WT.elevated.opacity(0.85) : Color.clear)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
