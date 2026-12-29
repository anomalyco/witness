import SwiftUI
import UIKit
import AVKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import QuickLook
import UniformTypeIdentifiers

// MARK: - Witness v2 Design Tokens

/// Flat, cinema-instrument palette and motion constants.
/// Zero default iOS blue or green; signal vermilion is reserved strictly for
/// record/tally, 3D camera trajectory, audio clip, and destructive actions.
enum WT {
    // MARK: Surfaces
    static let canvas = Color(hex: 0x000000)
    static let base = Color(hex: 0x101214)
    static let sheet = Color(hex: 0x17181A)
    static let row = Color(hex: 0x222427)
    static let elevated = Color(hex: 0x2B2E33)
    static let trackOff = Color(hex: 0x2C2F34)
    static let thumbOff = Color(hex: 0x8E9299)
    static let hairline = Color(hex: 0x2E3136)
    static let hairlineSoft = Color.white.opacity(0.10)
    static let hairlineStrong = Color.white.opacity(0.18)

    // MARK: Ink
    static let ink = Color(hex: 0xF2F2EF)
    static let inkSecondary = Color(hex: 0xA1A4AA)
    static let inkTertiary = Color(hex: 0x6B6F76)

    // MARK: Signal & Restrained Semantic Status
    static let tally = Color(hex: 0xFF453A)
    static let ok = Color(hex: 0x30D158)
    static let warn = Color(hex: 0xFFD60A)
    static let caution = Color(hex: 0xFF9F0A)

    // MARK: Liquid Glass (never tinted; a soft scrim on the picture keeps text readable)
    static var chromeGlass: Glass { .regular }
    static var interactiveGlass: Glass { .regular.interactive() }
    static var strongGlass: Glass { .regular }

    // MARK: Radii & Spacing
    static let radiusXS: CGFloat = 6
    static let radiusSM: CGFloat = 10
    static let radiusMD: CGFloat = 14
    static let radiusLG: CGFloat = 18
    static let radiusXL: CGFloat = 24
    static let rowHeight: CGFloat = 44
    static let hitMin: CGFloat = 44
    static let shutterSize: CGFloat = 74
    static let hairlineWidth: CGFloat = 0.5
    static let sideInspectorWidth: CGFloat = 340

    // MARK: Zero-Bounce Motion (anomaly-ui)
    static let quick: Animation = .spring(duration: 0.25, bounce: 0)
    static let spring: Animation = .spring(duration: 0.28, bounce: 0)
    static let medium: Animation = .spring(duration: 0.34, bounce: 0)
    static let slow: Animation = .spring(duration: 0.40, bounce: 0)
    static let reducedFade: Animation = .easeOut(duration: 0.18)

    static func motion(_ animation: Animation = WT.spring, reduce: Bool) -> Animation {
        reduce ? reducedFade : animation
    }

    // MARK: Typography Helpers
    static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced).monospacedDigit()
    }

    static func label(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }

    static func sectionFont() -> Font {
        .system(size: 12, weight: .semibold)
    }

    // MARK: Scene & Screen Helpers (never UIScreen.main)
    @MainActor
    static var activeWindowScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
    }

    @MainActor
    static var activeScreen: UIScreen? {
        activeWindowScene?.screen
    }

    @MainActor
    static func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: Haptics
    @MainActor
    static func hapticLight() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    @MainActor
    static func hapticMedium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    @MainActor
    static func hapticRigid() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
    }

    @MainActor
    static func hapticSelect() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    @MainActor
    static func hapticNotify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }

    // MARK: Shared Domain Formatting
    static func lensDisplayName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "ultra wide": "Ultra Wide"
        case "wide": "Wide"
        case "telephoto": "Telephoto"
        case "truedepth": "TrueDepth"
        case "lidar": "LiDAR"
        default: raw.capitalized
        }
    }

    static func stabilizationLabel(_ raw: Int) -> String {
        switch raw {
        case 0: "Off"
        case 1: "Standard"
        case 2: "Cinematic"
        case 3: "Cinematic Ext"
        case 4: "Preview"
        case 5: "Enhanced"
        case 6: "Low Latency"
        case -1: "Auto"
        default: "Mode \(raw)"
        }
    }

    static func colorSpaceShort(_ space: ColorDescriptor.Space) -> String {
        switch space {
        case .appleLog: "LOG"
        case .appleLog2: "LOG2"
        case .hlgBT2020: "HLG"
        case .pqBT2020: "PQ"
        case .p3D65: "P3"
        case .rec709: "709"
        case .linear: "LIN"
        }
    }

    static func colorSpaceLabel(_ space: ColorDescriptor.Space) -> String {
        switch space {
        case .appleLog: "Apple Log"
        case .appleLog2: "Apple Log 2"
        case .hlgBT2020: "HLG BT.2020"
        case .pqBT2020: "PQ BT.2020"
        case .p3D65: "P3-D65"
        case .rec709: "Rec.709"
        case .linear: "Linear"
        }
    }

    static func dbString(_ value: Float, floor: Float = -90) -> String {
        guard value.isFinite, value > floor else { return "-∞" }
        return String(format: "%.1f", value)
    }

    static func lufsString(_ value: Float) -> String {
        guard value.isFinite, value > -70 else { return "—" }
        return String(format: "%.1f", value)
    }

    static func percentString(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "0%" }
        return "\(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
    }

    static func thermalLabel(_ level: Int) -> String {
        switch level {
        case 0: "Nominal"
        case 1: "Fair"
        case 2: "Warm"
        default: "Critical"
        }
    }

    static func healthColor(_ grade: HealthGrade) -> Color {
        switch grade {
        case .clean: WT.ok
        case .warn: WT.warn
        case .drops: WT.tally
        }
    }

    static func peakingSwiftUIColor(_ c: Setup.Screen.PeakingColor) -> Color {
        switch c {
        case .green: Color(hex: 0x30D158)
        case .red: Color(hex: 0xFF453A)
        case .cyan: Color(hex: 0x64D2FF)
        case .white: Color(hex: 0xF2F2EF)
        }
    }

    static func readoutSourceLabel(_ src: String) -> String {
        switch src {
        case "measured_profile": "Measured profile"
        case "user_calibrated": "User calibrated"
        default: "Unmeasured"
        }
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

extension UTType {
    static let witnessCubeLUT: UTType = UTType(filenameExtension: "cube") ?? .plainText
    static let witnessRecording: UTType = UTType(exportedAs: "anomaly.witness.recording", conformingTo: .package)
}

// MARK: - Screen Brightness Guard (no UIScreen.main)

@MainActor
final class ScreenBrightnessGuard {
    private struct ScreenEntry {
        weak var screen: UIScreen?
        let originalBrightness: CGFloat
        var owners: Set<UUID>
    }

    private static let persistedBrightnessKey = "witness.brightnessGuard.original"
    private static var entries: [ObjectIdentifier: ScreenEntry] = [:]
    private static var lifecycleObservers: [NSObjectProtocol] = []

    private let token = UUID()
    nonisolated(unsafe) private var activeScreenID: ObjectIdentifier?
    private weak var screen: UIScreen?

    deinit {
        if let screenID = activeScreenID {
            let owner = token
            Task { @MainActor in
                Self.release(owner: owner, screenID: screenID, fallbackScreen: nil)
            }
        }
    }

    /// Restores a previously persisted brightness if the process exited or crashed while boosted.
    static func recoverIfNeeded(on explicitScreen: UIScreen? = nil) {
        guard entries.isEmpty else { return }
        let defaults = UserDefaults.standard
        guard let saved = defaults.object(forKey: persistedBrightnessKey) as? Double,
              saved.isFinite else { return }
        guard let target = explicitScreen ?? WT.activeScreen else { return }
        target.brightness = CGFloat(min(max(saved, 0.0), 1.0))
        defaults.removeObject(forKey: persistedBrightnessKey)
    }

    private static func installObserversIfNeeded() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.willTerminateNotification,
        ]
        for name in names {
            let observer = center.addObserver(forName: name, object: nil, queue: nil) { _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        Self.restoreAllSynchronously()
                    }
                } else {
                    Task { @MainActor in
                        Self.restoreAllSynchronously()
                    }
                }
            }
            lifecycleObservers.append(observer)
        }
    }

    private static func restoreAllSynchronously() {
        guard !entries.isEmpty else {
            UserDefaults.standard.removeObject(forKey: persistedBrightnessKey)
            return
        }
        let snapshot = entries
        entries.removeAll()
        for entry in snapshot.values {
            (entry.screen ?? WT.activeScreen)?.brightness = entry.originalBrightness
        }
        UserDefaults.standard.removeObject(forKey: persistedBrightnessKey)
    }

    func set(_ value: CGFloat, on explicitScreen: UIScreen? = nil) {
        guard let target = explicitScreen ?? screen ?? WT.activeScreen else { return }
        Self.installObserversIfNeeded()
        Self.recoverIfNeeded(on: target)
        let targetID = ObjectIdentifier(target)
        if let previousID = activeScreenID, previousID != targetID {
            restore()
        }
        if var entry = Self.entries[targetID] {
            entry.screen = target
            entry.owners.insert(token)
            Self.entries[targetID] = entry
        } else {
            let original = target.brightness
            if Self.entries.isEmpty {
                UserDefaults.standard.set(Double(original), forKey: Self.persistedBrightnessKey)
            }
            Self.entries[targetID] = ScreenEntry(
                screen: target,
                originalBrightness: original,
                owners: [token]
            )
        }
        activeScreenID = targetID
        screen = target
        target.brightness = min(max(value, 0.02), 1.0)
    }

    func restore() {
        guard let screenID = activeScreenID else { return }
        let fallback = screen
        activeScreenID = nil
        screen = nil
        Self.release(owner: token, screenID: screenID, fallbackScreen: fallback)
    }

    private static func release(owner: UUID, screenID: ObjectIdentifier, fallbackScreen: UIScreen?) {
        guard var entry = entries[screenID] else { return }
        entry.owners.remove(owner)
        if entry.owners.isEmpty {
            entries.removeValue(forKey: screenID)
            (entry.screen ?? fallbackScreen ?? WT.activeScreen)?.brightness = entry.originalBrightness
            if entries.isEmpty {
                UserDefaults.standard.removeObject(forKey: persistedBrightnessKey)
            }
        } else {
            entries[screenID] = entry
        }
    }
}

// MARK: - Button & Toggle Styles

struct WitnessPressStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.95
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.84 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Crisp monochrome switch: `#F2F2EF` track + `#101214` thumb when ON,
/// `#2C2F34` track + `#8E9299` thumb when OFF. Entire row has >= 44 pt hit area.
struct WitnessToggleStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
            WT.hapticSelect()
        } label: {
            HStack(spacing: 12) {
                configuration.label
                    .foregroundStyle(isEnabled ? WT.ink : WT.inkTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? WT.ink : WT.trackOff)
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    configuration.isOn ? Color.clear : WT.hairlineStrong,
                                    lineWidth: 0.75
                                )
                        }
                        .frame(width: 46, height: 26)

                    Circle()
                        .fill(configuration.isOn ? WT.base : WT.thumbOff)
                        .frame(width: 20, height: 20)
                        .padding(3)
                }
                .opacity(isEnabled ? 1.0 : 0.45)
                .animation(WT.motion(WT.quick, reduce: reduceMotion), value: configuration.isOn)
            }
            .frame(minHeight: WT.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

extension ToggleStyle where Self == WitnessToggleStyle {
    static var witness: WitnessToggleStyle { WitnessToggleStyle() }
}

// MARK: - Floating Liquid Glass Primitives

struct GlassPill<Content: View>: View {
    var interactive: Bool = false
    var strong: Bool = false
    var horizontalPadding: CGFloat = 12
    var minHeight: CGFloat = 36
    @ViewBuilder let content: () -> Content

    var body: some View {
        let base = strong ? WT.strongGlass : WT.chromeGlass
        content()
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: minHeight)
            .glassEffect(interactive ? base.interactive() : base, in: .capsule)
    }
}

struct GlassIconButton: View {
    let symbol: String
    let label: String
    var id: String? = nil
    var size: CGFloat = 44
    var iconSize: CGFloat = 17
    var weight: Font.Weight = .medium
    var isActive: Bool = false
    var tintColor: Color = WT.ink
    var badgeColor: Color? = nil
    let action: () -> Void

    var body: some View {
        let visual = max(36, size)
        let hit = max(WT.hitMin, size)
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: iconSize, weight: weight))
                    .foregroundStyle(isActive ? WT.base : tintColor)
                    .frame(width: visual, height: visual)
                    .glassEffect(
                        isActive
                            ? .regular.tint(WT.ink).interactive()
                            : WT.interactiveGlass,
                        in: .circle
                    )
                if let badgeColor {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(WT.canvas, lineWidth: 1.5))
                        .offset(x: -3, y: 3)
                }
            }
            .frame(width: hit, height: hit)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .modifier(OptionalAccessibilityID(id: id))
    }
}

struct OptionalAccessibilityID: ViewModifier {
    let id: String?
    func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}

// MARK: - Flat-Dark Sheet Primitives (NO cards-inside-cards, NO gradients, NO glows)

struct WitnessSection<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(WT.sectionFont())
                    .foregroundStyle(WT.inkSecondary)
                    .padding(.horizontal, 4)
            }
            VStack(spacing: 0) {
                content()
            }
            .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
            }
            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 12))
                    .foregroundStyle(WT.inkTertiary)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct WitnessDivider: View {
    var leading: CGFloat = 14
    var body: some View {
        Rectangle()
            .fill(WT.hairlineSoft)
            .frame(height: WT.hairlineWidth)
            .padding(.leading, leading)
    }
}

struct WitnessValueRow: View {
    let title: String
    let value: String
    var valueColor: Color = WT.inkSecondary
    var monospaced: Bool = true
    var subtitle: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(WT.ink)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(WT.inkTertiary)
                }
            }
            Spacer(minLength: 8)
            Text(value)
                .font(monospaced ? .system(size: 14, weight: .medium).monospacedDigit() : .system(size: 14))
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: WT.rowHeight)
    }
}

struct WitnessSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var accessibilityID: String? = nil

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(WT.ink)
                Spacer()
                Text(valueText)
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
            }
            Group {
                if let step {
                    Slider(value: $value, in: range, step: step)
                } else {
                    Slider(value: $value, in: range)
                }
            }
            .tint(WT.ink)
            .frame(minHeight: 34)
            .accessibilityLabel(title)
            .accessibilityValue(valueText)
            .modifier(OptionalAccessibilityID(id: accessibilityID))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 58)
    }
}

/// Crisp monochrome segmented selector with `>= 44 pt` hit height and zero iOS blue.
struct WitnessSegmentedBar<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    var label: (Item) -> String
    var idPrefix: String? = nil
    var scrollable: Bool = false
    var compact: Bool = false
    @Namespace private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let trackHeight: CGFloat = compact ? 38 : 42
        Group {
            if scrollable {
                ScrollView(.horizontal) {
                    rowContent(fillEqual: false)
                        .padding(.leading, 10)
                        .padding(.trailing, 18)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .mask(EdgeFadeMask(leading: 10, trailing: 18))
            } else {
                rowContent(fillEqual: true)
                    .padding(.horizontal, 3)
            }
        }
        .frame(minHeight: WT.hitMin)
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(WT.base)
                .frame(height: trackHeight)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                .frame(height: trackHeight)
                .allowsHitTesting(false)
        }
    }

    private func rowContent(fillEqual: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                let isSelected = item == selection
                Button {
                    guard selection != item else { return }
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        selection = item
                    }
                    WT.hapticSelect()
                } label: {
                    Text(label(item))
                        .font(.system(size: compact ? 12.5 : 13.5, weight: isSelected ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(isSelected ? WT.base : WT.inkSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: !fillEqual, vertical: false)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, fillEqual ? (compact ? 4 : 6) : 12)
                        .frame(maxWidth: fillEqual ? .infinity : nil)
                        .frame(height: compact ? 32 : 36)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                    .fill(WT.ink)
                                    .matchedGeometryEffect(id: "seg_active", in: ns)
                            }
                        }
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .modifier(OptionalAccessibilityID(id: idPrefix.map { "\($0).\(label(item).lowercased().replacingOccurrences(of: " ", with: "_"))" }))
            }
        }
    }
}

struct WitnessSheetHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var onClose: (() -> Void)? = nil
    var closeID: String = "sheet.close"
    @ViewBuilder var trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        onClose: (() -> Void)? = nil,
        closeID: String = "sheet.close",
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.onClose = onClose
        self.closeID = closeID
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing()
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(width: 32, height: 32)
                        .background(WT.row, in: .circle)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Done")
                .accessibilityIdentifier(closeID)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }
}

// MARK: - Health Badge

struct HealthBadge: View {
    let grade: HealthGrade
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(WT.healthColor(grade))
                .frame(width: 6, height: 6)
            if !compact {
                Text(grade.rawValue)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(grade == .clean ? WT.inkSecondary : WT.healthColor(grade))
            }
        }
        .padding(.horizontal, compact ? 0 : 7)
        .padding(.vertical, compact ? 0 : 3)
        .background {
            if !compact {
                Capsule().fill(WT.healthColor(grade).opacity(0.11))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Health: \(grade.rawValue.lowercased())")
    }
}

// MARK: - In-Place Destructive Confirmation (anomaly-ui: 10% red fill, 30% red border)

struct InPlaceConfirmButton: View {
    let title: String
    var confirmTitle: String = "Delete"
    var prompt: String? = nil
    var symbol: String? = "trash"
    var accessibilityID: String? = nil
    let onConfirm: () -> Void

    @State private var armed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if armed {
                VStack(alignment: .leading, spacing: 10) {
                    if let prompt {
                        Text(prompt)
                            .font(.system(size: 13.5))
                            .foregroundStyle(WT.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(WT.motion(.spring(duration: 0.3, bounce: 0), reduce: reduceMotion)) {
                                armed = false
                            }
                        } label: {
                            Text("Cancel")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(WT.ink)
                                .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                                .background(WT.row, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(OptionalAccessibilityID(id: accessibilityID.map { "\($0).cancel" }))

                        Button {
                            WT.hapticNotify(.warning)
                            armed = false
                            onConfirm()
                        } label: {
                            Text(confirmTitle)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                                .background(WT.tally, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(OptionalAccessibilityID(id: accessibilityID.map { "\($0).confirm" }))
                    }
                }
                .padding(12)
                .background(WT.tally.opacity(0.10), in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                        .strokeBorder(WT.tally.opacity(0.30), lineWidth: 1)
                }
                .transition(.opacity)
            } else {
                Button {
                    WT.hapticLight()
                    withAnimation(WT.motion(.spring(duration: 0.3, bounce: 0), reduce: reduceMotion)) {
                        armed = true
                    }
                } label: {
                    HStack(spacing: 8) {
                        if let symbol {
                            Image(systemName: symbol)
                                .font(.system(size: 14, weight: .medium))
                        }
                        Text(title)
                            .font(.system(size: 15, weight: .medium))
                    }
                    .foregroundStyle(WT.tally)
                    .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                    .padding(.horizontal, 14)
                    .background(WT.tally.opacity(0.10), in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                            .strokeBorder(WT.tally.opacity(0.30), lineWidth: 0.75)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .modifier(OptionalAccessibilityID(id: accessibilityID))
            }
        }
    }
}

// MARK: - Timed Toast (4 s, 2 pt emptying progress bar)

struct TimedToastView: View {
    let message: String
    var duration: Double = 4.0
    var onDismiss: () -> Void

    @State private var remaining: CGFloat = 1.0

    var body: some View {
        Button(action: onDismiss) {
            Text(message)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WT.ink)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 12)
                .fixedSize(horizontal: false, vertical: true)
                .overlay(alignment: .bottom) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.10))
                            Rectangle()
                                .fill(WT.ink.opacity(0.6))
                                .frame(width: max(0, geo.size.width * remaining))
                                .id(message)
                        }
                    }
                    .frame(height: 2)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .glassEffect(WT.strongGlass, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(message)
        .accessibilityHint("Tap to dismiss")
        .accessibilityIdentifier("toast.banner")
        .task(id: message) {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                remaining = 1.0
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.linear(duration: duration)) {
                remaining = 0.0
            }
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled {
                onDismiss()
            }
        }
    }
}

// MARK: - Soft Horizontal Edge Fade Mask

struct EdgeFadeMask: View {
    var leading: CGFloat = 20
    var trailing: CGFloat = 20

    var body: some View {
        HStack(spacing: 0) {
            if leading > 0 {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: leading)
            }
            Rectangle().fill(.black)
            if trailing > 0 {
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: trailing)
            }
        }
    }
}

// MARK: - Witness Mark (the real app icon)

struct WitnessMark: View {
    var size: CGFloat = 48
    /// Kept for existing callers. The icon always brings its own tile.
    var showTile: Bool = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        Group {
            if let icon = Self.icon {
                Image(uiImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .scaledToFill()
            } else {
                shape.fill(WT.tally)
                    .overlay {
                        Text("W")
                            .font(.system(size: size * 0.56, weight: .black))
                            .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1) }
        .accessibilityHidden(true)
    }

    /// Uses the 2x/3x `WitnessIcon` asset (128/192 px) so the mark stays crisp up to 64 pt, falling back to `CFBundleIconFiles`.
    private static let icon: UIImage? = {
        if let crisp = UIImage(named: "WitnessIcon") { return crisp }
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let file = (primary?["CFBundleIconFiles"] as? [String])?.last
        return file.flatMap { UIImage(named: $0) } ?? UIImage(named: "AppIcon")
    }()
}
// MARK: - Crisp QR Code (nearest-neighbor CIQRCodeGenerator)

struct QRCodeView: View {
    let payload: String
    var size: CGFloat = 140
    var quietZone: CGFloat = 8
    var correctionLevel: String = "M"

    @State private var cachedImage: UIImage?
    @State private var cachedKey: String?

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: true])

    var body: some View {
        Group {
            if let img = cachedImage {
                Image(uiImage: img)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Rectangle()
                    .fill(Color.white)
                    .overlay {
                        Image(systemName: "qrcode")
                            .foregroundStyle(.black.opacity(0.4))
                    }
            }
        }
        .padding(quietZone)
        .frame(width: size, height: size)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onAppear {
            refreshImageIfNeeded()
        }
        .onChange(of: payload) { _, _ in
            refreshImageIfNeeded()
        }
        .onChange(of: correctionLevel) { _, _ in
            refreshImageIfNeeded()
        }
        .accessibilityLabel("QR code")
        .accessibilityValue(payload)
    }

    private func refreshImageIfNeeded() {
        let key = "\(correctionLevel)\u{0}\(payload)"
        guard cachedKey != key else { return }
        cachedKey = key
        cachedImage = makeImage()
    }

    private func makeImage() -> UIImage? {
        guard !payload.isEmpty, let data = payload.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = correctionLevel
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0,
              let cg = Self.ciContext.createCGImage(output, from: extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - UIKit Bridges (Share, Folder Picker, Quick Look, Native Audio Input Picker)

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onComplete: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in onComplete?() }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    var onCancel: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: (() -> Void)?
        init(onPick: @escaping (URL) -> Void, onCancel: (() -> Void)?) {
            self.onPick = onPick
            self.onCancel = onCancel
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first { onPick(first) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel?()
        }
    }
}

struct QuickLookSheet: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        let dismiss = self.dismiss
        return Coordinator(url: url, onDismiss: { dismiss() })
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        ql.navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: context.coordinator,
            action: #selector(Coordinator.close)
        )
        let nav = UINavigationController(rootViewController: ql)
        nav.overrideUserInterfaceStyle = .dark
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
        let dismiss = self.dismiss
        context.coordinator.onDismiss = { dismiss() }
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        (uiViewController.viewControllers.first as? QLPreviewController)?.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        var onDismiss: @MainActor () -> Void
        init(url: URL, onDismiss: @escaping @MainActor () -> Void) {
            self.url = url
            self.onDismiss = onDismiss
        }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
        @MainActor @objc func close() { onDismiss() }
    }
}

/// Native iOS 26 `AVInputPickerInteraction` row button with full VoiceOver support.
struct AudioInputPickerButton: View {
    var title: String = "Choose Input"
    var currentInput: String = ""
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "mic.and.signal.meter")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WT.ink)
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                if !currentInput.isEmpty {
                    Text(currentInput)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WT.inkTertiary)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: WT.rowHeight)
        .accessibilityHidden(true)
        .overlay {
            AudioInputPickerTrigger(
                label: currentInput.isEmpty ? title : "\(title), current: \(currentInput)",
                onDismiss: onDismiss
            )
        }
    }
}

private struct AudioInputPickerTrigger: UIViewRepresentable {
    let label: String
    var onDismiss: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    func makeUIView(context: Context) -> TriggerButton {
        let button = TriggerButton(type: .custom)
        button.backgroundColor = .clear
        let interaction = AVInputPickerInteraction(audioSession: .sharedInstance())
        interaction.delegate = context.coordinator
        button.addInteraction(interaction)
        context.coordinator.interaction = interaction

        button.addTarget(context.coordinator, action: #selector(Coordinator.tapped), for: .touchUpInside)
        button.isAccessibilityElement = true
        button.accessibilityTraits = .button
        button.accessibilityIdentifier = "audio.input_picker"
        button.accessibilityLabel = label
        button.accessibilityHint = "Opens the system audio input picker"
        return button
    }

    func updateUIView(_ button: TriggerButton, context: Context) {
        context.coordinator.onDismiss = onDismiss
        button.accessibilityLabel = label
    }

    final class TriggerButton: UIButton {
        override var isHighlighted: Bool {
            didSet {
                backgroundColor = isHighlighted ? UIColor.white.withAlphaComponent(0.06) : .clear
            }
        }
    }

    final class Coordinator: NSObject, AVInputPickerInteraction.Delegate {
        weak var interaction: AVInputPickerInteraction?
        var onDismiss: (() -> Void)?
        init(onDismiss: (() -> Void)?) { self.onDismiss = onDismiss }

        @objc func tapped() {
            interaction?.present()
        }

        func inputPickerInteractionDidEndDismissing(_ inputPickerInteraction: AVInputPickerInteraction) {
            onDismiss?()
        }
    }
}

/// Simple wrapper for arbitrary UIKit preview views supplied by the capture engine (e.g. `arPreviewView`, `roomCaptureView`).
struct HostedUIView: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        attach(to: container)
        return container
    }
    func updateUIView(_ container: UIView, context: Context) {
        if view.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            attach(to: container)
        }
    }
    private func attach(to container: UIView) {
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

// MARK: - Liquid Glass helpers

/// White glass with black text. The color is set on the label itself, because `.glassProminent`
/// picks its own text color and `AccentColor` is near-white.
struct WitnessProminentButtonStyle: PrimitiveButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            configuration.trigger()
        } label: {
            configuration.label
                .fontWeight(.semibold)
                .foregroundStyle(isEnabled ? AnyShapeStyle(Color.black) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.glassProminent)
        .tint(.white)
    }
}

private struct LibraryZoomKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    /// Set by `RootView`. Library posters use it with `.matchedTransitionSource(id: bundle.id, in:)`.
    var libraryZoom: Namespace.ID? {
        get { self[LibraryZoomKey.self] }
        set { self[LibraryZoomKey.self] = newValue }
    }
}

extension View {
    /// The one main action on a screen. Add `.frame(maxWidth: .infinity)` to the label for a full-width button.
    func witnessProminent() -> some View {
        buttonStyle(WitnessProminentButtonStyle()).controlSize(.large)
    }

    /// Every native switch. `WT.ink` would draw a white knob on a white track.
    func witnessSwitch() -> some View { toggleStyle(.switch).tint(WT.ok) }

    /// Lets the system sheet glass show through a `Form` or `List`.
    func witnessSheetForm() -> some View {
        scrollContentBackground(.hidden).scrollEdgeEffectStyle(.soft, for: .all)
    }
}

extension WitnessStore {
    /// 4K 60 only runs with one camera, so Smooth Motion switches the second one off.
    func selectVideoQuality(_ preset: VideoQualityPreset) {
        if preset == .smoothMotion, recordsBothCameras {
            backend?.setRecordBothCameras(false)
            guard !recordsBothCameras else { return }
        }
        updateSetup { preset.apply(to: &$0, gear: gear) }
    }
}

/// Same Quality menu in Controls and Settings.
struct VideoQualityMenu: View {
    let store: WitnessStore

    var body: some View {
        Menu {
            ForEach(VideoQualityPreset.allCases) { preset in
                Button {
                    store.selectVideoQuality(preset)
                } label: {
                    if store.videoQuality == preset { Image(systemName: "checkmark") }
                    Text(preset.label)
                    Text(preset.detail(tracked: !store.setup.beside))
                }
            }
        } label: {
            LabeledContent("Quality") {
                HStack(spacing: 4) {
                    Text(store.videoQuality?.label ?? "Custom").lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote)
                }
            }
        }
    }
}
