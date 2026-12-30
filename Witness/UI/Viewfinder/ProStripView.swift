import SwiftUI

/// What the camera is doing right now, as one row of live values. Tap one to open its dial above the row.
/// Place it bottom-aligned over the picture: it grows upward.
struct ProStripView: View {
    fileprivate enum Panel: Hashable { case value(ProValue), lock }

    let store: WitnessStore
    let router: WitnessRouter

    @State private var panel: Panel?
    @State private var isHelpOpen = false
    @State private var isWide = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(store: WitnessStore, router: WitnessRouter) {
        self.store = store
        self.router = router
    }

    var body: some View {
        let lead = LeadFormat(store: store)
        let shape = RoundedRectangle(cornerRadius: WT.radiusXL, style: .continuous)

        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                switch panel {
                case .value(let value):
                    ValuePanel(store: store, lead: lead, value: value, isHelpOpen: $isHelpOpen)
                        .id(value)
                        .transition(.opacity.animation(.easeOut(duration: 0.18)))
                case .lock:
                    LockPanel(store: store)
                        .transition(.opacity.animation(.easeOut(duration: 0.18)))
                case nil:
                    EmptyView()
                }
            }
            // Opens like a drawer: nothing slides over the readouts.
            .frame(maxWidth: .infinity)
            .clipped()

            if isWide {
                HStack(spacing: 0) {
                    readouts(lead)
                    lockButton
                    MoreButton(store: store, router: router)
                }
                .padding(.vertical, 2)
            } else {
                readouts(lead)
                    .padding(.top, 6)
                HStack(spacing: 0) {
                    lockButton
                    Spacer(minLength: 0)
                    MoreButton(store: store, router: router)
                }
                .padding(.bottom, 3)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .clipShape(shape)
        .background(.black.opacity(0.36), in: shape)
        .glassEffect(WT.chromeGlass, in: shape)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 620 } action: { isWide = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Camera values")
        .accessibilityIdentifier("vf.pro_strip")
    }

    private func readouts(_ lead: LeadFormat) -> some View {
        ReadoutRow(store: store, lead: lead, open: openValue) { toggle(.value($0)) }
    }

    private var openValue: ProValue? {
        if case .value(let value) = panel { value } else { nil }
    }

    private func toggle(_ next: Panel) {
        WT.hapticSelect()
        withAnimation(reduceMotion ? nil : WT.unfold) {
            isHelpOpen = false
            panel = panel == next ? nil : next
        }
    }

    private var lockButton: some View {
        LockButton(store: store, isHelpOpen: Binding(get: { panel == .lock }, set: { _ in toggle(.lock) }))
    }
}

#if DEBUG || targetEnvironment(simulator)
extension ProStripView {
    /// Opens on one value, or on Lock for VFX when `opened` is nil and `help` is true.
    init(store: WitnessStore, router: WitnessRouter, opened: ProValue?, help: Bool) {
        self.init(store: store, router: router)
        _panel = State(initialValue: opened.map(Panel.value) ?? (help ? .lock : nil))
        _isHelpOpen = State(initialValue: opened != nil && help)
    }
}
#endif

/// Carries the format pill's yellow dot, so the way to the explanation stays marked.
private struct MoreButton: View {
    let store: WitnessStore
    let router: WitnessRouter

    var body: some View {
        let needsAttention = store.controlsNeedAttention
        Button { router.openControls() } label: {
            HStack(spacing: 6) {
                if needsAttention {
                    Circle()
                        .fill(WT.warn)
                        .frame(width: 7, height: 7)
                }
                Text("More")
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
            }
            .stripPill(isOn: false)
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("More controls")
        .accessibilityValue(needsAttention ? "Settings need attention" : "")
        .accessibilityHint("Opens Controls")
        .accessibilityIdentifier("vf.pro.more")
        .padding(.trailing, 6)
    }
}

/// On its own, so a new camera reading redraws this and not the whole strip.
private struct LockButton: View {
    let store: WitnessStore
    @Binding var isHelpOpen: Bool

    var body: some View {
        let lock = store.vfxLock
        HStack(spacing: 0) {
            Button {
                WT.hapticRigid()
                store.backend?.setVFXLock(!lock.isOn)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: lock.isOn ? "lock.fill" : "lock.open")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 14)
                    Text("Lock for VFX")
                }
                .stripPill(isOn: lock.isOn)
            }
            .buttonStyle(WitnessPressStyle())
            .disabled(lock.isHeldByHand)
            .accessibilityLabel("Lock for VFX")
            .accessibilityValue(lock.isOn ? "On" : "Off")
            .accessibilityHint(lock.detail)
            .accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("vf.pro.lock")

            HelpButton(explainer: .vfxLock, isOpen: $isHelpOpen)
        }
        .padding(.leading, 6)
    }
}
private extension View {
    /// White means on, the same for every switch on the strip.
    func stripPill(isOn: Bool) -> some View {
        font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isOn ? .black : .white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(.white.opacity(isOn ? 1 : 0.16), in: .capsule)
            .frame(minHeight: WT.hitMin)
            .contentShape(.rect)
    }
}

// MARK: - Readouts

private struct ReadoutRow: View {
    let store: WitnessStore
    let lead: LeadFormat
    let open: ProValue?
    let onTap: (ProValue) -> Void

    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        FixedColumns {
            ForEach(ProValue.allCases) { value in
                let readout = store.proReadout(value, lead: lead)
                let isOpen = open == value
                Button { onTap(value) } label: {
                    Readout(title: value.shortTitle, readout: readout, isOpen: isOpen)
                        .background {
                            if isOpen {
                                RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                                    .fill(.white)
                                    .matchedGeometryEffect(id: reduceMotion ? value.id : "open", in: selection)
                            }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(WitnessPressStyle())
                .layoutValue(key: ColumnWeight.self, value: value.columnWeight)
                .accessibilityLabel(value.title)
                .accessibilityValue([readout.spoken, readout.mark.spoken].compactMap { $0 }.joined(separator: ", "))
                .accessibilityHint(isOpen ? "Closes the dial" : "Opens the dial")
                .accessibilityAddTraits(isOpen ? .isSelected : [])
                .accessibilityShowsLargeContentViewer { Text("\(value.title) \(readout.prefix)\(readout.value)\(readout.unit)") }
                .accessibilityIdentifier("vf.pro.\(value.id)")
            }
        }
        .frame(height: 46)
    }
}

private struct Readout: View {
    let title: String
    let readout: ProReadout
    let isOpen: Bool

    var body: some View {
        let ink: Color = isOpen ? .black : .white
        VStack(spacing: 1) {
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                switch readout.mark {
                case .auto: Text("A").font(.system(size: 10, weight: .bold))
                case .held: Image(systemName: "lock.fill").font(.system(size: 8, weight: .bold))
                case .none: EmptyView()
                }
            }
            .foregroundStyle(ink.opacity(isOpen ? 0.7 : 0.75))

            HStack(alignment: .firstTextBaseline, spacing: 1) {
                if !readout.prefix.isEmpty { quiet(readout.prefix, ink) }
                Text(readout.value)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(ink)
                if !readout.unit.isEmpty { quiet(readout.unit, ink) }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func quiet(_ text: String, _ ink: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(ink.opacity(0.7))
    }
}

private struct ColumnWeight: LayoutValueKey {
    static let defaultValue: CGFloat = 1
}

/// Columns share the width by weight, so a longer number never moves its neighbors.
private struct FixedColumns: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = subviews.reduce(0) { $0 + $1[ColumnWeight.self] }
        return CGSize(width: proposal.width ?? natural, height: proposal.height ?? WT.hitMin)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let total = subviews.reduce(0) { $0 + $1[ColumnWeight.self] }
        var x = bounds.minX
        for subview in subviews {
            let width = bounds.width * subview[ColumnWeight.self] / max(total, 1)
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

// MARK: - Panels

private struct LockPanel: View {
    let store: WitnessStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Lock for VFX")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Text(store.vfxLock.detail)
                    .panelNote()
            }
            ExplainerCard(.vfxLock, showsCaption: false)
        }
        .padding(EdgeInsets(top: 16, leading: 10, bottom: 8, trailing: 10))
    }
}

/// One value: its number, its dial, an Auto switch and, when asked, what it does.
private struct ValuePanel: View {
    let store: WitnessStore
    let lead: LeadFormat
    let value: ProValue
    @Binding var isHelpOpen: Bool

    /// The value under the needle while a dial that commits on release is still moving.
    @State private var draft: Double?

    var body: some View {
        let dial = store.proDial(value, lead: lead, draft: draft)
        let reason = blocked
        let line = reason ?? note
        VStack(alignment: .leading, spacing: 0) {
            header(dial, isBlocked: reason != nil)

            if let dial {
                ValueDial(
                    scale: dial.scale, value: dial.value, isFollowing: dial.isAuto == true,
                    name: value.title, spokenValue: dial.spoken, id: "vf.pro.dial.\(value.id)"
                ) { next, isSettled in
                    draft = isSettled ? nil : next
                    store.setProValue(value, to: next, isSettled: isSettled, lead: lead)
                }
                .disabled(reason != nil)
                .padding(.horizontal, -6)
            }

            if value == .shutter { ShutterOptions(store: store, lead: lead) }

            if let line {
                Text(line)
                    .panelNote()
                    .padding(.top, value == .shutter ? 0 : dial == nil ? 4 : 10)
                    .padding(.horizontal, 10)
                    .accessibilityIdentifier("vf.pro.note")
            }

            if isHelpOpen {
                VStack(alignment: .leading, spacing: 8) {
                    ExplainerCard(value.explainer, showsCaption: false)
                    // The card's own caption color is made for sheets, and too dark over a bright picture.
                    Text(value.explainer.caption)
                        .panelNote()
                        .accessibilityHidden(true)
                }
                .padding(.top, 12)
                .padding(.horizontal, 10)
                .transition(.opacity.animation(.easeOut(duration: 0.18)))
            }
        }
        .padding(.bottom, value == .shutter && line == nil && !isHelpOpen ? 0 : 8)
        .accessibilityElement(children: .contain)
    }

    private func header(_ dial: ProDial?, isBlocked: Bool) -> some View {
        HStack(alignment: .center, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    Text(value.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                    HelpButton(explainer: value.explainer, isOpen: $isHelpOpen)
                        .padding(.vertical, -8)
                        .padding(.leading, -4)
                }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    ZStack(alignment: .leading) {
                        // Holds the widest number, so what follows never moves.
                        number(value.widest).hidden()
                        number(dial?.text ?? still)
                    }
                    if let detail = dial?.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 14, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 8)
            if let isAuto = dial?.isAuto {
                Button {
                    WT.hapticSelect()
                    store.setProAuto(value, !isAuto, lead: lead)
                } label: {
                    Text("Auto").stripPill(isOn: isAuto)
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(isBlocked || (!isAuto && holdsUntilStop))
                .opacity(isBlocked || (!isAuto && holdsUntilStop) ? 0.4 : 1)
                .accessibilityLabel("\(value.title) auto")
                .accessibilityValue(isAuto ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
                .accessibilityIdentifier("vf.pro.auto.\(value.id)")
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 10)
    }

    private func number(_ text: ProText.Measure) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(text.value)
                .font(.system(size: 26, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
            if !text.unit.isEmpty {
                Text(text.unit)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .lineLimit(1)
        .fixedSize()
    }

    /// What a value with nothing to choose reads.
    private var still: ProText.Measure {
        let readout = store.proReadout(value, lead: lead)
        return value == .iris
            ? .init(value: "ƒ/\(readout.value)")
            : .init(value: readout.value, unit: "fps")
    }

    /// Manual exposure can only go back to auto between takes.
    private var holdsUntilStop: Bool {
        (value == .shutter || value == .iso) && store.phase.isActivelyRecording && !store.tracksCamera
    }

    /// Why this value cannot change right now.
    private var blocked: String? {
        switch value {
        case .frameRate:
            store.phase.isBusy ? "The frame rate can’t change during a take." : nil
        case .whiteBalance, .tint, .focus:
            store.ignoresLensEdits ? "Set this before you record." : nil
        case .shutter, .iris, .iso:
            nil
        }
    }

    private var note: String? {
        let light = store.setup.light
        if store.proReadout(value, lead: lead).mark == .held, isOnAuto {
            return "Held by Lock for VFX. Drag to set it by hand."
        }
        switch value {
        case .frameRate:
            if lead.isTracking { return "Live ARKit Path offers only these frame rates." }
            if lead.hasTwoCameras, lead.fastestAlone > 30 {
                return "Two cameras film at up to 30. One camera reaches \(Setup.Camera.formatFPS(lead.fastestAlone))."
            }
            return lead.rates.count < 2 ? "This is the only frame rate in this format." : nil
        case .shutter:
            guard light.mains > 0 else { return nil }
            guard isFlickerAdjusted else { return nil }
            let seconds = light.seconds(lead.fps)
            let angle = ProText.angle((seconds * lead.fps * 3600).rounded() / 10)
            return "Runs at \(ProText.speed(seconds)) (\(angle)), so \(light.mains) Hz lights don’t flicker."
        case .iris:
            if lead.isIrisHeldByLiDAR { return "The aperture is fixed while LiDAR depth is on. Use shutter, ISO or an ND filter instead." }
            return lead.apertures.count < 2 ? "This lens has a fixed aperture. Use shutter, ISO or an ND filter instead." : nil
        case .iso:
            return light.way == .hand ? "Holding ISO also holds the shutter." : nil
        case .tint:
            return "Auto sets tint and white balance together."
        case .whiteBalance:
            return nil
        case .focus:
            return lead.minFocusMM > 0 ? "Distances are estimates." : nil
        }
    }

    private var isOnAuto: Bool {
        let light = store.setup.light
        return switch value {
        case .frameRate: false
        case .shutter: store.isShutterAuto
        case .iris: lead.apertures.count > 1 && light.aperture <= 0
        case .iso: store.isISOAuto
        case .whiteBalance, .tint: !light.whiteByHand
        case .focus: light.focus == .auto
        }
    }

    private var isFlickerAdjusted: Bool {
        let light = store.setup.light
        guard !store.isShutterAuto else { return false }
        var exact = light
        exact.mains = 0
        return abs(light.seconds(lead.fps) / exact.seconds(lead.fps) - 1) > 0.02
    }
}

/// Angle or speed, and whether the shutter bends to the lights in the room.
private struct ShutterOptions: View {
    let store: WitnessStore
    let lead: LeadFormat

    private var isSpeed: Bool { store.setup.light.speed > 0 }

    var body: some View {
        let isAuto = store.isShutterAuto
        let isSafe = store.setup.light.mains > 0
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                unit("Angle", isOn: !isSpeed, id: "angle") {
                    let angle = min(360, 360 * lead.fps / max(store.setup.light.speed, 1))
                    store.setShutter(.angle(ProScale.nearestAngle(to: angle, lead: lead)), lead: lead)
                }
                unit("Speed", isOn: isSpeed, id: "speed") {
                    let angle = store.setup.light.degrees > 0 ? store.setup.light.degrees : 180
                    store.setShutter(.speed(ProScale.nearestSpeed(to: 360 * lead.fps / angle, lead: lead)), lead: lead)
                }
            }
            .background { Capsule().fill(.white.opacity(0.1)).frame(height: 30) }
            .disabled(isAuto)
            .opacity(isAuto ? 0.4 : 1)

            Spacer(minLength: 8)

            Button {
                WT.hapticSelect()
                let mains = store.flicker.mainsHz ?? Setup.Light.here
                store.updateSetup { $0.light.mains = isSafe ? 0 : mains }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isSafe ? "checkmark" : "minus")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 12)
                    Text("Avoid flicker")
                }
                .stripPill(isOn: false)
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityValue(isSafe ? "On" : "Off")
            .accessibilityHint("Keeps the shutter in step with lights on mains power")
            .accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("vf.pro.flicker")
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
    }

    private func unit(_ title: String, isOn: Bool, id: String, _ pick: @escaping () -> Void) -> some View {
        Button {
            guard !isOn else { return }
            WT.hapticSelect()
            pick()
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(isOn ? 1 : 0.75))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(.white.opacity(isOn ? 0.22 : 0), in: .capsule)
                .frame(minHeight: WT.hitMin)
                .contentShape(.rect)
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("vf.pro.shutter.\(id)")
    }
}

private extension Text {
    func panelNote() -> some View {
        font(.footnote)
            .foregroundStyle(.white.opacity(0.75))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .fixedSize(horizontal: false, vertical: true)
    }
}