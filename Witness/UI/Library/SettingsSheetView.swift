import AVFoundation
import SwiftUI
import UIKit

struct SettingsSheetView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showFolderPicker = false
    @State private var isAddingFolder = false
    @State private var storageError: String?
    @State private var benchmarkingID: String?
    @State private var benchmarkResults: [String: Double] = [:]
    @State private var requestingPermissionIDs: Set<String> = []
    @State private var externalStoragePermission: PermissionState = .undetermined

    #if DEBUG || targetEnvironment(simulator)
    @State private var isSeedingDemo = false
    @State private var didSeedDemo = false
    #endif

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Settings",
                subtitle: store.gear.deviceModel,
                onClose: onClose,
                closeID: "settings.close"
            )

            ScrollView {
                VStack(spacing: 20) {
                    storageSection
                    permissionsSection
                    diagnosticsSection
                    hardwareSection
                    appSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .background(WT.sheet.ignoresSafeArea())
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showFolderPicker) {
            FolderPicker(
                onPick: { url in
                    showFolderPicker = false
                    addExternalFolder(url)
                },
                onCancel: {
                    showFolderPicker = false
                }
            )
            .preferredColorScheme(.dark)
        }
        .onAppear {
            refreshExternalStoragePermission()
            store.backend?.refreshStorageTargets()
            store.backend?.refreshPermissions()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                refreshExternalStoragePermission()
                store.backend?.refreshPermissions()
                store.backend?.refreshStorageTargets()
            }
        }
    }

    // MARK: - 1. Storage & USB-C SSD

    private var storageSection: some View {
        WitnessSection(title: "Storage & USB-C SSD") {
            if store.storageTargets.isEmpty {
                fallbackInternalStorageRow
            } else {
                ForEach(Array(store.storageTargets.enumerated()), id: \.element.id) { index, target in
                    if index > 0 {
                        WitnessDivider()
                    }
                    storageTargetRow(target)
                }
            }

            WitnessDivider()

            Button {
                WT.hapticLight()
                if store.gear.supportsExternalStorage,
                   externalStoragePermission == .undetermined,
                   let backend = store.backend {
                    Task { @MainActor in
                        await backend.requestOptionalPermission(.externalStorage)
                        refreshExternalStoragePermission()
                        backend.refreshStorageTargets()
                        showFolderPicker = true
                    }
                } else {
                    showFolderPicker = true
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .frame(width: 22, alignment: .center)
                    Text("Add SSD Folder")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WT.ink)
                    Spacer(minLength: 8)
                    if isAddingFolder {
                        ProgressView()
                            .controlSize(.small)
                            .tint(WT.ink)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: WT.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
            .disabled(isAddingFolder)
            .accessibilityLabel("Add SSD Folder")
            .accessibilityIdentifier("settings.add_ssd")

            if let storageError, !storageError.isEmpty {
                WitnessDivider()
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(WT.caution)
                    Text(storageError)
                        .font(.system(size: 13))
                        .foregroundStyle(WT.caution)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("settings.storage_error")
                    Button {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            self.storageError = nil
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                            .frame(width: WT.hitMin, height: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss storage error")
                    .accessibilityIdentifier("settings.storage_error.dismiss")
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .padding(.vertical, 2)
                .frame(minHeight: WT.rowHeight)
            }
        }
    }

    private var fallbackInternalStorageRow: some View {
        let free = store.telemetry.freeBytes
        let total = store.telemetry.totalBytes
        let capacity = storageCapacityLabel(freeBytes: free, totalBytes: total, isConnected: true)
        return HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(WT.ok)
                .frame(width: 7, height: 7)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("iPhone")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WT.ink)
                    Text("Internal")
                        .font(.system(size: 12))
                        .foregroundStyle(WT.inkTertiary)
                }

                Text(capacity)
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)

                if total > 0 {
                    storageUsageBar(freeBytes: free, totalBytes: total)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WT.ink)
                .frame(width: 20, height: 20)
                .padding(.top, 1)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: WT.rowHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("iPhone, Internal, \(capacity)")
        .accessibilityAddTraits(.isSelected)
        .accessibilityIdentifier("settings.storage.fallback_internal")
    }

    private func storageTargetRow(_ target: StorageTarget) -> some View {
        let isSelected = store.activeStorageTarget?.id == target.id
        let isUsable = target.kind != .avExternal || target.url != nil
        let isBenchmarking = benchmarkingID == target.id
        let isRecording = store.phase.isActivelyRecording
        let canBenchmark = target.isConnected && isUsable && benchmarkingID == nil && !isRecording
        let measuredMBps = benchmarkResults[target.id] ?? target.measuredWriteMBps

        return VStack(spacing: 0) {
            Button {
                selectStorage(target)
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(target.isConnected ? WT.ok : WT.inkTertiary)
                        .frame(width: 7, height: 7)
                        .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(target.name)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(target.isConnected ? WT.ink : WT.inkSecondary)
                                .lineLimit(1)
                            Text(storageKindLabel(target.kind))
                                .font(.system(size: 12))
                                .foregroundStyle(WT.inkTertiary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        Text(storageCapacityLabel(
                            freeBytes: target.freeBytes,
                            totalBytes: target.totalBytes,
                            isConnected: target.isConnected
                        ))
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)

                        if !isUsable {
                            Text("Choose folder via Add SSD Folder")
                                .font(.system(size: 12))
                                .foregroundStyle(WT.inkTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if target.isConnected, target.totalBytes > 0 {
                            storageUsageBar(freeBytes: target.freeBytes, totalBytes: target.totalBytes)
                                .padding(.top, 2)
                        }

                        if !target.warnings.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(target.warnings.enumerated()), id: \.offset) { _, warning in
                                    HStack(spacing: 5) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 11))
                                        Text(warning)
                                            .font(.system(size: 12))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .foregroundStyle(WT.warn)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WT.ink)
                        .opacity((isSelected && isUsable) ? 1 : 0)
                        .frame(width: 20, height: 20)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 4)
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
            .disabled(!target.isConnected || !isUsable || isRecording)
            .accessibilityLabel(storageAccessibilityLabel(target, measuredMBps: measuredMBps))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("settings.storage.\(target.id)")

            HStack(spacing: 10) {
                Button {
                    runBenchmark(for: target)
                } label: {
                    HStack(spacing: 6) {
                        if isBenchmarking {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WT.ink)
                            Text("Testing…")
                                .font(.system(size: 12.5, weight: .medium))
                        } else {
                            Image(systemName: "speedometer")
                                .font(.system(size: 12, weight: .medium))
                            Text("Speed Test")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                    }
                    .foregroundStyle((canBenchmark || isBenchmarking) ? WT.ink : WT.inkTertiary)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(WT.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(!canBenchmark)
                .accessibilityLabel(isBenchmarking ? "Running speed test for \(target.name)" : "Speed Test \(target.name)")
                .accessibilityIdentifier("settings.bench.\(target.id)")

                if let measuredMBps, measuredMBps.isFinite, measuredMBps >= 0 {
                    let belowEstimate = store.telemetry.estimatedMBps > 0 && measuredMBps < store.telemetry.estimatedMBps
                    Text(String(format: "%.0f MB/s", measuredMBps))
                        .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(belowEstimate ? WT.warn : WT.inkSecondary)
                        .lineLimit(1)
                        .accessibilityLabel("Measured write speed \(String(format: "%.0f", measuredMBps)) megabytes per second")
                        .accessibilityIdentifier("settings.bench_result.\(target.id)")
                }

                Spacer(minLength: 4)

                if target.kind == .externalFolder {
                    let isIOBusy = store.vfIsSessionBusy
                        || (store.exportProgress.map { !$0.isDone } ?? false)
                        || store.autoSaveProgress != nil
                    let removeDisabled = isBenchmarking || isRecording || isIOBusy
                    Button {
                        guard !removeDisabled else { return }
                        WT.hapticLight()
                        benchmarkResults.removeValue(forKey: target.id)
                        store.backend?.removeExternalStorageFolder(id: target.id)
                    } label: {
                        Text("Remove")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(WT.tally)
                            .padding(.horizontal, 8)
                            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .disabled(removeDisabled)
                    .opacity(removeDisabled ? 0.45 : 1.0)
                    .accessibilityLabel("Remove \(target.name)")
                    .accessibilityIdentifier("settings.remove.\(target.id)")
                }
            }
            .padding(.leading, 31)
            .padding(.trailing, 10)
            .padding(.bottom, 4)
        }
    }

    private func storageUsageBar(freeBytes: Int64, totalBytes: Int64) -> some View {
        let total = max(Double(totalBytes), 1)
        let used = min(max(Double(totalBytes - max(0, freeBytes)) / total, 0), 1)
        let fillColor: Color = used >= 0.95 ? WT.caution : (used >= 0.88 ? WT.warn : WT.ink.opacity(0.65))
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(WT.base)
                Capsule()
                    .fill(fillColor)
                    .frame(width: used > 0 ? max(3, geo.size.width * used) : 0)
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }

    private func storageKindLabel(_ kind: StorageTarget.Kind) -> String {
        switch kind {
        case .internalDisk: "Internal"
        case .externalFolder, .avExternal: "USB-C SSD"
        }
    }

    private func storageCapacityLabel(freeBytes: Int64, totalBytes: Int64, isConnected: Bool) -> String {
        if !isConnected && totalBytes <= 0 {
            return "Disconnected"
        }
        if totalBytes > 0 {
            let summary = "\(Formatters.bytes(freeBytes)) free of \(Formatters.bytes(totalBytes))"
            return isConnected ? summary : "Disconnected · \(summary)"
        }
        return "\(Formatters.bytes(freeBytes)) free"
    }

    private func storageAccessibilityLabel(_ target: StorageTarget, measuredMBps: Double?) -> String {
        var parts = [
            target.name,
            storageKindLabel(target.kind),
            storageCapacityLabel(
                freeBytes: target.freeBytes,
                totalBytes: target.totalBytes,
                isConnected: target.isConnected
            ),
        ]
        if let measuredMBps, measuredMBps.isFinite, measuredMBps >= 0 {
            parts.append(String(format: "%.0f MB/s write", measuredMBps))
        }
        if !target.warnings.isEmpty {
            parts.append(target.warnings.joined(separator: ", "))
        }
        return parts.joined(separator: ", ")
    }

    @MainActor
    private func selectStorage(_ target: StorageTarget) {
        guard !store.phase.isActivelyRecording, target.isConnected, target.kind != .avExternal || target.url != nil else { return }
        WT.hapticSelect()
        if storageError != nil {
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                storageError = nil
            }
        }
        store.backend?.selectStorageTarget(id: target.id)
    }

    @MainActor
    private func runBenchmark(for target: StorageTarget) {
        guard benchmarkingID == nil, target.isConnected, target.kind != .avExternal || target.url != nil, !store.phase.isActivelyRecording else { return }
        WT.hapticLight()
        if storageError != nil {
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                storageError = nil
            }
        }
        benchmarkingID = target.id
        Task { @MainActor in
            defer {
                if benchmarkingID == target.id {
                    benchmarkingID = nil
                }
            }
            if let mbps = await store.backend?.benchmarkStorageTarget(id: target.id),
               mbps.isFinite, mbps > 0 {
                benchmarkResults[target.id] = mbps
                store.showToast("\(target.name): \(String(format: "%.0f MB/s", mbps))")
                WT.hapticNotify(.success)
            } else {
                store.showToast("Speed test unavailable for \(target.name)")
            }
        }
    }

    @MainActor
    private func addExternalFolder(_ url: URL) {
        if storageError != nil {
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                storageError = nil
            }
        }
        isAddingFolder = true
        let accessed = url.startAccessingSecurityScopedResource()
        Task { @MainActor in
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
                isAddingFolder = false
            }
            guard let backend = store.backend else { return }
            do {
                try await backend.addExternalStorageFolder(url)
                backend.refreshStorageTargets()
                store.showToast("SSD folder added")
                WT.hapticNotify(.success)
            } catch {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    storageError = error.localizedDescription
                }
                WT.hapticNotify(.error)
            }
        }
    }

    // MARK: - 2. Permissions

    private var permissionItems: [SettingsPermissionItem] {
        let p = store.permissions
        var items: [SettingsPermissionItem] = [
            .init(id: "camera", title: "Camera", symbol: "camera", state: p.camera, kind: .core),
            .init(id: "microphone", title: "Microphone", symbol: "mic", state: p.microphone, kind: .core),
            .init(id: "location", title: "Location", symbol: "location", state: p.location, kind: .optional(.location)),
            .init(id: "motion", title: "Motion", symbol: "gyroscope", state: p.motion, kind: .optional(.motion)),
            .init(id: "speech", title: "Speech", symbol: "waveform", state: p.speech, kind: .optional(.speech)),
            .init(id: "photos", title: "Photos", symbol: "photo.on.rectangle", state: p.photos, kind: .optional(.photos)),
        ]
        if store.gear.supportsExternalStorage {
            items.append(
                .init(
                    id: "external_storage",
                    title: "External Storage",
                    symbol: "externaldrive",
                    state: externalStoragePermission,
                    kind: .optional(.externalStorage)
                )
            )
        }
        return items
    }

    private func refreshExternalStoragePermission() {
        #if targetEnvironment(simulator)
        externalStoragePermission = .granted
        #else
        guard store.gear.supportsExternalStorage else {
            externalStoragePermission = .undetermined
            return
        }
        switch AVExternalStorageDevice.authorizationStatus {
        case .authorized:
            externalStoragePermission = .granted
        case .notDetermined:
            externalStoragePermission = .undetermined
        case .denied, .restricted:
            externalStoragePermission = .denied
        @unknown default:
            externalStoragePermission = .undetermined
        }
        #endif
    }

    private var permissionsSection: some View {
        let items = permissionItems
        return WitnessSection(title: "Permissions") {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    WitnessDivider(leading: 48)
                }
                permissionRow(item)
            }
        }
    }

    private func permissionRow(_ item: SettingsPermissionItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .frame(width: 24, alignment: .center)
                .accessibilityHidden(true)

            Text(item.title)
                .font(.system(size: 15))
                .foregroundStyle(WT.ink)
                .lineLimit(1)

            Spacer(minLength: 8)

            switch item.state {
            case .granted:
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(WT.ok)
                    Text("Allowed")
                        .font(.system(size: 14))
                        .foregroundStyle(WT.inkSecondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(item.title), Allowed")
                .accessibilityIdentifier("settings.permission.\(item.id).allowed")

            case .undetermined:
                let isRequesting = requestingPermissionIDs.contains(item.id)
                Button {
                    requestPermission(item)
                } label: {
                    Group {
                        if isRequesting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WT.base)
                        } else {
                            Text("Allow")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(WT.base)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minWidth: 62, minHeight: 30, maxHeight: 30)
                    .background(WT.ink, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(isRequesting)
                .accessibilityLabel("Allow \(item.title)")
                .accessibilityIdentifier("settings.permission.\(item.id).allow")

            case .denied:
                HStack(spacing: 8) {
                    Text("Denied")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WT.inkTertiary)
                        .accessibilityHidden(true)

                    Button {
                        WT.hapticLight()
                        WT.openAppSettings()
                    } label: {
                        HStack(spacing: 4) {
                            Text("Settings")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(WT.ink)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(WT.inkSecondary)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .background(WT.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityLabel("\(item.title) denied, open Settings")
                    .accessibilityIdentifier("settings.permission.\(item.id).settings")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 2)
        .frame(minHeight: WT.rowHeight)
    }

    @MainActor
    private func requestPermission(_ item: SettingsPermissionItem) {
        guard !requestingPermissionIDs.contains(item.id) else { return }
        if case .core = item.kind,
           requestingPermissionIDs.contains("camera") || requestingPermissionIDs.contains("microphone") {
            return
        }
        WT.hapticLight()
        requestingPermissionIDs.insert(item.id)
        Task { @MainActor in
            defer { requestingPermissionIDs.remove(item.id) }
            switch item.kind {
            case .core:
                await store.backend?.requestCorePermissions()
            case .optional(let optional):
                await store.backend?.requestOptionalPermission(optional)
                if optional == .externalStorage {
                    refreshExternalStoragePermission()
                    store.backend?.refreshStorageTargets()
                }
            }
            store.backend?.refreshPermissions()
        }
    }

    // MARK: - 3. Live Diagnostics

    private var diagnosticsSection: some View {
        let t = store.telemetry
        let factors = t.pressureFactors.filter { !$0.isEmpty }.joined(separator: ", ")
        return WitnessSection(title: "Live Diagnostics") {
            WitnessValueRow(
                title: "Session Owner",
                value: store.sessionOwner.label,
                monospaced: false
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Thermal",
                value: WT.thermalLabel(t.thermalLevel),
                valueColor: thermalColor(t.thermalLevel),
                monospaced: false
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Pressure",
                value: pressureLabel(t.pressureLevel),
                valueColor: pressureColor(t.pressureLevel),
                monospaced: false,
                subtitle: factors.isEmpty ? nil : factors
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Battery",
                value: batteryText,
                valueColor: batteryColor
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Write / Est. Rate",
                value: writeRateText
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Buffer Pressure",
                value: WT.percentString(t.bufferPressure),
                valueColor: bufferPressureColor(t.bufferPressure)
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Multi-Cam Cost",
                value: multiCamCostText,
                valueColor: multiCamCostColor,
                subtitle: "Hardware / pressure"
            )
            WitnessDivider()
            WitnessValueRow(
                title: "Timecode",
                value: timecodeText,
                subtitle: timecodeSubtitle
            )
        }
    }

    private func thermalColor(_ level: Int) -> Color {
        if level >= 3 { return WT.caution }
        if level == 2 { return WT.warn }
        return WT.inkSecondary
    }

    private func pressureLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Nominal" }
        return trimmed.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func pressureColor(_ raw: String) -> Color {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "serious": WT.warn
        case "critical", "shutdown": WT.caution
        default: WT.inkSecondary
        }
    }

    private var batteryText: String {
        let t = store.telemetry
        guard t.batteryLevel.isFinite, t.batteryLevel >= 0 else {
            return t.batteryCharging ? "Charging" : "—"
        }
        let percent = WT.percentString(Double(t.batteryLevel))
        return t.batteryCharging ? "\(percent) · Charging" : percent
    }

    private var batteryColor: Color {
        let t = store.telemetry
        guard !t.batteryCharging, t.batteryLevel.isFinite, t.batteryLevel >= 0 else {
            return WT.inkSecondary
        }
        if t.batteryLevel <= 0.10 { return WT.caution }
        if t.batteryLevel <= 0.20 { return WT.warn }
        return WT.inkSecondary
    }

    private var writeRateText: String {
        let t = store.telemetry
        let write = t.writeSpeedMBps.isFinite ? max(0, t.writeSpeedMBps) : 0
        let estimated = t.estimatedMBps.isFinite ? max(0, t.estimatedMBps) : 0
        return String(format: "%.1f / %.1f MB/s", write, estimated)
    }

    private func bufferPressureColor(_ value: Double) -> Color {
        guard value.isFinite else { return WT.inkSecondary }
        if value >= 0.85 { return WT.caution }
        if value >= 0.60 { return WT.warn }
        return WT.inkSecondary
    }

    private var multiCamCostText: String {
        let t = store.telemetry
        let hw = t.hardwareCost.isFinite ? max(0, t.hardwareCost) : 0
        let sys = t.systemPressureCost.isFinite ? max(0, t.systemPressureCost) : 0
        return String(format: "%.2f / %.2f", hw, sys)
    }

    private var multiCamCostColor: Color {
        let t = store.telemetry
        let hw = t.hardwareCost.isFinite ? t.hardwareCost : 0
        let sys = t.systemPressureCost.isFinite ? t.systemPressureCost : 0
        let peak = max(hw, sys)
        if peak > 1.0 { return WT.caution }
        if peak > 0.85 { return WT.warn }
        return WT.inkSecondary
    }

    private var timecodeText: String {
        let t = store.telemetry
        let tc = t.timecode.isEmpty ? "00:00:00:00" : t.timecode
        let source = t.timecodeSourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return source.isEmpty ? tc : "\(tc) · \(source)"
    }

    private var timecodeSubtitle: String? {
        let t = store.telemetry
        if t.externalSyncActive { return "External sync active" }
        if t.timecodeLocked { return "Locked" }
        return nil
    }

    // MARK: - 4. Hardware Capabilities

    private var hardwareSection: some View {
        let model = store.gear.deviceModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return WitnessSection(
            title: "Hardware Capabilities",
            footer: store.gear.isSimulated ? "Showing simulated hardware profile." : nil
        ) {
            WitnessValueRow(
                title: "Model",
                value: model.isEmpty ? "iPhone" : model,
                monospaced: false
            )
            WitnessDivider()
            WitnessValueRow(
                title: "OS",
                value: osVersionText
            )
            WitnessDivider()
            lensesRow
            WitnessDivider(leading: 0)
            capabilityMatrix
        }
    }

    private var osVersionText: String {
        let raw = store.gear.osVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            return "iOS \(UIDevice.current.systemVersion)"
        }
        if let first = raw.first, first.isNumber {
            return "iOS \(raw)"
        }
        return raw
    }

    private var displayedLenses: [Gear.Lens] {
        let hasTrueDepth = store.gear.trueDepth
        let filtered = store.gear.lenses.filter { lens in
            let lowered = lens.name.lowercased()
            if lowered == "lidar" { return false }
            if lens.front && lowered == "wide" && hasTrueDepth { return false }
            return true
        }
        return filtered.sorted { a, b in
            if a.front != b.front { return !a.front }
            if a.focalLength35mm != b.focalLength35mm {
                return a.focalLength35mm < b.focalLength35mm
            }
            return a.name < b.name
        }
    }

    private var lensesRow: some View {
        let lenses = displayedLenses
        return HStack(alignment: .top, spacing: 12) {
            Text("Lenses")
                .font(.system(size: 15))
                .foregroundStyle(WT.ink)
            Spacer(minLength: 8)
            if lenses.isEmpty {
                Text("None detected")
                    .font(.system(size: 14))
                    .foregroundStyle(WT.inkTertiary)
            } else {
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(Array(lenses.enumerated()), id: \.offset) { _, lens in
                        Text(lensSummary(lens))
                            .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: WT.rowHeight)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.hardware.lenses")
    }

    private func lensSummary(_ lens: Gear.Lens) -> String {
        var parts: [String] = []
        let baseName = WT.lensDisplayName(lens.name)
        if lens.front && lens.name.lowercased() != "truedepth" {
            parts.append("Front \(baseName)")
        } else {
            parts.append(baseName)
        }
        if lens.focalLength35mm.isFinite, lens.focalLength35mm > 0 {
            parts.append("\(Int(lens.focalLength35mm.rounded())) mm")
        }
        let aperture = lens.defaultAperture > 0 ? lens.defaultAperture : (lens.apertures.first ?? 0)
        if aperture.isFinite, aperture > 0 {
            parts.append(String(format: "ƒ/%.1f", aperture))
        }
        return parts.joined(separator: " ")
    }

    private var capabilityItems: [SettingsCapabilityItem] {
        let g = store.gear
        return [
            .init(id: "apple_log_2", title: "Apple Log 2", supported: g.supportsAppleLog2),
            .init(id: "prores", title: "ProRes", supported: g.proRes),
            .init(id: "prores_raw", title: "ProRes RAW", supported: g.supportsProResRAW),
            .init(id: "multi_cam", title: "Multi-Cam", supported: g.supportsMultiCam),
            .init(id: "lidar", title: "LiDAR", supported: g.laser),
            .init(id: "truedepth", title: "TrueDepth", supported: g.trueDepth),
            .init(id: "foa", title: "First-Order Ambisonics", supported: g.supportsFOA),
            .init(id: "stereo_audio", title: "Stereo Audio", supported: g.supportsStereoAudio),
            .init(id: "wind_nr", title: "Wind Noise Removal", supported: g.supportsWindNoiseRemoval),
            .init(id: "object_capture", title: "Object Capture", supported: g.supportsObjectCapture),
            .init(id: "photogrammetry", title: "On-Device Photogrammetry", supported: g.supportsPhotogrammetry),
            .init(id: "room_plan", title: "RoomPlan", supported: g.supportsRoomPlan),
            .init(id: "face_tracking", title: "Face Tracking", supported: g.supportsFaceTracking),
            .init(id: "scene_recon", title: "Scene Reconstruction", supported: g.supportsSceneReconstruction),
            .init(id: "constant_color", title: "Constant Color", supported: g.supportsConstantColor),
            .init(id: "proraw", title: "ProRAW", supported: g.supportsProRAW),
            .init(id: "external_storage", title: "External Storage", supported: g.supportsExternalStorage),
            .init(id: "external_sync", title: "External Sync", supported: g.supportsExternalSync),
            .init(id: "camera_control", title: "Camera Control", supported: g.supportsCameraControl),
            .init(id: "smudge_detection", title: "Smudge Detection", supported: g.supportsSmudgeDetection),
        ]
    }

    private var capabilityMatrix: some View {
        let items = capabilityItems
        let rowCount = (items.count + 1) / 2
        return VStack(spacing: 0) {
            ForEach(0..<rowCount, id: \.self) { row in
                if row > 0 {
                    WitnessDivider(leading: 0)
                }
                let left = items[row * 2]
                let rightIndex = row * 2 + 1
                let right = rightIndex < items.count ? items[rightIndex] : nil
                HStack(alignment: .center, spacing: 0) {
                    capabilityCell(left)
                    if let right {
                        capabilityCell(right)
                    } else {
                        Color.clear
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .overlay {
            Rectangle()
                .fill(WT.hairlineSoft)
                .frame(width: WT.hairlineWidth)
        }
    }

    private func capabilityCell(_ item: SettingsCapabilityItem) -> some View {
        HStack(spacing: 8) {
            Image(systemName: item.supported ? "checkmark" : "minus")
                .font(.system(size: 11, weight: item.supported ? .semibold : .medium))
                .foregroundStyle(item.supported ? WT.ink : WT.inkTertiary)
                .frame(width: 14, alignment: .center)

            Text(item.title)
                .font(.system(size: 13))
                .foregroundStyle(item.supported ? WT.ink : WT.inkTertiary)
                .lineLimit(2)
                .minimumScaleFactor(0.88)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.title), \(item.supported ? "supported" : "not supported")")
    }

    // MARK: - 5. App

    private var appSection: some View {
        WitnessSection(title: "App") {
            Button {
                WT.hapticLight()
                onClose()
                router.onboardingStep = 0
                router.showOnboarding = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(width: 24, alignment: .center)
                    Text("Replay Onboarding")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WT.inkTertiary)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: WT.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
            .accessibilityLabel("Replay Onboarding")
            .accessibilityIdentifier("settings.replay_onboarding")

            #if DEBUG || targetEnvironment(simulator)
            WitnessDivider(leading: 48)

            Button {
                seedDemoTakes()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(width: 24, alignment: .center)
                    Text("Seed Demo Takes")
                        .font(.system(size: 15))
                        .foregroundStyle(isSeedingDemo ? WT.inkSecondary : WT.ink)
                    Spacer(minLength: 8)
                    if isSeedingDemo {
                        ProgressView()
                            .controlSize(.small)
                            .tint(WT.ink)
                    } else if didSeedDemo {
                        Text("Seeded")
                            .font(.system(size: 13))
                            .foregroundStyle(WT.inkSecondary)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: WT.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
            .disabled(isSeedingDemo)
            .accessibilityLabel(isSeedingDemo ? "Seeding demo takes" : "Seed Demo Takes")
            .accessibilityIdentifier("settings.seed_demo")
            #endif

            WitnessDivider(leading: 48)
            appLink("Privacy Policy", icon: "hand.raised", id: "settings.privacy_policy",
                    destination: URL(string: "https://github.com/anomalyco/witness/blob/main/PRIVACY.md")!)
            WitnessDivider(leading: 48)
            appLink("Support", icon: "questionmark.circle", id: "settings.support",
                    destination: URL(string: "https://github.com/anomalyco/witness/issues")!)

            WitnessDivider(leading: 48)

            HStack(spacing: 10) {
                WitnessMark(size: 24)
                Text("Witness")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WT.ink)
                Spacer(minLength: 8)
                Text(versionText)
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minHeight: WT.rowHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Witness version \(versionText)")
            .accessibilityIdentifier("settings.version")
        }
    }

    private func appLink(_ title: String, icon: String, id: String, destination: URL) -> some View {
        Link(destination: destination) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                    .frame(width: 24, alignment: .center)
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(WT.ink)
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WT.inkTertiary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: WT.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let rawVersion = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBuild = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (rawVersion?.isEmpty == false ? rawVersion : nil) ?? "2.0"
        let build = (rawBuild?.isEmpty == false ? rawBuild : nil) ?? "6"
        return "\(version) (\(build))"
    }

    #if DEBUG || targetEnvironment(simulator)
    @MainActor
    private func seedDemoTakes() {
        guard !isSeedingDemo else { return }
        WT.hapticLight()
        isSeedingDemo = true
        didSeedDemo = false
        Task { @MainActor in
            defer { isSeedingDemo = false }
            await store.backend?.seedDemoBundlesIfNeeded(force: true)
            await store.backend?.refreshLibrary()
            didSeedDemo = true
            store.showToast("Demo takes seeded")
            WT.hapticNotify(.success)
        }
    }
    #endif
}

private enum SettingsPermissionKind: Sendable {
    case core
    case optional(OptionalPermission)
}

private struct SettingsPermissionItem: Identifiable, Sendable {
    let id: String
    let title: String
    let symbol: String
    let state: PermissionState
    let kind: SettingsPermissionKind
}

private struct SettingsCapabilityItem: Identifiable, Sendable {
    let id: String
    let title: String
    let supported: Bool
}
