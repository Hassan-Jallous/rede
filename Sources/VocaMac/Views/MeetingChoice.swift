// MeetingChoice.swift
// VocaMac
//
// The dropdown of the meeting start sheet: a field that shows the current
// choice, and a list that floats above the sheet's content. Drawn by the app
// rather than by a system menu, which can stay shut while a menu bar app is
// still becoming a regular one.

import AppKit
import SwiftUI

struct MeetingChoiceOption: Identifiable, Equatable {
    enum Icon: Equatable {
        case app(bundleID: String)
        case symbol(String)
    }

    let id: String
    let title: String
    var detail: String?
    let icon: Icon
}

/// Motion shared by the start sheet. Leaving is quicker than arriving.
enum MeetingMotion {
    static func open(reduced: Bool) -> Animation {
        reduced ? .easeOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.86)
    }
    static func close(reduced: Bool) -> Animation {
        .easeOut(duration: reduced ? 0.1 : 0.16)
    }
    static let feedback = Animation.easeOut(duration: 0.14)
}

// MARK: - Field

struct MeetingChoiceField: View {
    let label: String
    var placeholder = "Bitte wählen"
    let selected: MeetingChoiceOption?
    let isOpen: Bool
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 11) {
                MeetingChoiceIcon(icon: selected?.icon ?? .symbol("mic.slash"), size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(selected?.title ?? placeholder)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)
                    if let detail = selected?.detail {
                        Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .id(selected?.id)
                .transition(.opacity)
                Spacer(minLength: 6)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isOpen ? VocaDesign.accent : Color.secondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MeetingFieldStyle(isOpen: isOpen))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: selected)
        .accessibilityLabel(label)
        .accessibilityValue([selected?.title, selected?.detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(isOpen ? "Schließt die Auswahl" : "Öffnet die Auswahl")
    }
}

private struct MeetingFieldStyle: ButtonStyle {
    let isOpen: Bool
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        configuration.label
            .background(shape.fill(VocaDesign.surface))
            .overlay(shape.fill(VocaDesign.accent.opacity(configuration.isPressed ? 0.08 : isHovered && !isOpen ? 0.035 : 0)))
            .overlay(shape.strokeBorder(
                isOpen ? VocaDesign.accent : isHovered ? VocaDesign.accent.opacity(0.4) : Color.primary.opacity(0.12),
                lineWidth: isOpen ? 1.5 : 1
            ))
            .onHover { isHovered = $0 }
            .animation(MeetingMotion.feedback, value: isHovered)
            .animation(MeetingMotion.feedback, value: configuration.isPressed)
    }
}

// MARK: - Floating list

struct MeetingChoiceList: View {
    static let rowHeight: CGFloat = 42
    static let inset: CGFloat = 6

    init(
        label: String, options: [MeetingChoiceOption], selectedID: String,
        choose: @escaping (String) -> Void, close: @escaping () -> Void
    ) {
        self.label = label
        self.options = options
        self.selectedID = selectedID
        self.choose = choose
        self.close = close
        // Set from the first frame, so the highlight arrives with the list.
        _highlighted = State(initialValue: selectedID)
    }

    private var highlightedIndex: Int? { options.firstIndex { $0.id == highlighted } }

    /// The row at a height inside the list, or nil outside of it.
    static func row(at y: CGFloat, of count: Int) -> Int? {
        let index = Int((y / rowHeight).rounded(.down))
        return y >= 0 && index < count ? index : nil
    }

    static func height(rows: Int) -> CGFloat { CGFloat(rows) * rowHeight + 2 * inset }

    let label: String
    let options: [MeetingChoiceOption]
    let selectedID: String
    let choose: (String) -> Void
    let close: () -> Void

    /// The row under the pointer or reached with the arrow keys.
    @State private var highlighted: String
    @FocusState private var hasFocus: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(options) { option in row(option).id(option.id) }
                }
                // One highlight that moves. A highlight per row would fade
                // out in one place while it fades in at the next, and flicker
                // as the pointer runs down the list.
                .background(alignment: .top) {
                    if let index = highlightedIndex {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(VocaDesign.accent.opacity(0.13))
                            .frame(height: Self.rowHeight)
                            .offset(y: CGFloat(index) * Self.rowHeight)
                    }
                }
                .contentShape(Rectangle())
                // Asked of the list as a whole: single rows report leaving
                // and entering separately, and out of order in quick moves.
                .onContinuousHover { phase in
                    guard case .active(let point) = phase,
                          let index = Self.row(at: point.y, of: options.count) else { return }
                    setHighlight(options[index].id)
                }
                .padding(Self.inset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(shape.fill(VocaDesign.surface))
            .clipShape(shape)
            // By night a shadow disappears into the canvas, so a hairline
            // carries the edge there.
            .overlay { if colorScheme == .dark { shape.strokeBorder(Color.white.opacity(0.13)) } }
            .compositingGroup()
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.2), radius: 20, y: 9)
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            // Keys reach the focused view and what encloses it, so every
            // handler sits outside `focused`.
            .focusable()
            .focusEffectDisabled()
            .focused($hasFocus)
            .onKeyPress(.downArrow) { move(1, scroll) }
            .onKeyPress(.upArrow) { move(-1, scroll) }
            .onKeyPress(.return) { confirm() }
            .onKeyPress(.space) { confirm() }
            .onKeyPress(.escape) { close(); return .handled }
            .onAppear {
                scroll.scrollTo(selectedID)
                hasFocus = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private func row(_ option: MeetingChoiceOption) -> some View {
        Button { choose(option.id) } label: {
            HStack(spacing: 11) {
                MeetingChoiceIcon(icon: option.icon, size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text(option.title).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                    if let detail = option.detail {
                        Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 6)
                if option.id == selectedID {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(VocaDesign.accent)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(option.id == selectedID ? .isSelected : [])
    }

    private func setHighlight(_ id: String) {
        guard highlighted != id else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.14)) { highlighted = id }
    }

    private func move(_ step: Int, _ scroll: ScrollViewProxy) -> KeyPress.Result {
        guard !options.isEmpty else { return .ignored }
        let current = highlightedIndex ?? (step > 0 ? -1 : options.count)
        let next = min(max(current + step, 0), options.count - 1)
        setHighlight(options[next].id)
        scroll.scrollTo(options[next].id)
        return .handled
    }

    private func confirm() -> KeyPress.Result {
        guard highlightedIndex != nil else { return .ignored }
        choose(highlighted)
        return .handled
    }
}

/// Where the floating list goes: under its field when there is room, above
/// it otherwise, and never past the edge of the sheet.
struct MeetingChoicePlacement: Equatable {
    static let gap: CGFloat = 6
    static let margin: CGFloat = 12

    let y: CGFloat
    let height: CGFloat
    let opensUp: Bool

    init(field: CGRect, container: CGFloat, rows: Int) {
        let wanted = MeetingChoiceList.height(rows: rows)
        let below = container - field.maxY - Self.gap - Self.margin
        let above = field.minY - Self.gap - Self.margin
        opensUp = wanted > below && above > below
        height = max(MeetingChoiceList.height(rows: 1), min(wanted, opensUp ? above : below))
        y = opensUp ? field.minY - Self.gap - height : field.maxY + Self.gap
    }
}

// MARK: - Icons

struct MeetingChoiceIcon: View {
    let icon: MeetingChoiceOption.Icon
    let size: CGFloat

    var body: some View {
        switch icon {
        case .app(let bundleID):
            if let image = Self.appIcon(bundleID) {
                Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size)
                    .accessibilityHidden(true)
            } else {
                tile("app.fill")
            }
        case .symbol(let name):
            tile(name)
        }
    }

    private func tile(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(VocaDesign.accent)
            .frame(width: size, height: size)
            .background(VocaDesign.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }

    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor private static func appIcon(_ bundleID: String) -> NSImage? {
        if let cached = cache[bundleID] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cache[bundleID] = image
        return image
    }

    /// The symbol for a microphone, from the name macOS gives it.
    static func symbol(for device: AudioDevice) -> String {
        let name = device.name.lowercased()
        if name.contains("airpods max") { return "airpodsmax" }
        if name.contains("airpods pro") { return "airpodspro" }
        if name.contains("airpods") { return "airpods" }
        if name.contains("iphone") { return "iphone" }
        if name.contains("headset") || name.contains("headphone") || name.contains("beats") { return "headphones" }
        return device.isBuiltIn ? "laptopcomputer" : "mic.fill"
    }
}

// MARK: - Consent and buttons

struct MeetingCheckboxStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 10) {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                ZStack {
                    shape.fill(configuration.isOn ? VocaDesign.accentSolid : VocaDesign.surface)
                    shape.strokeBorder(configuration.isOn ? Color.clear : Color.primary.opacity(0.32), lineWidth: 1.2)
                    MeetingCheckmark()
                        .trim(from: 0, to: configuration.isOn ? 1 : 0)
                        .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .frame(width: 10, height: 8)
                }
                .frame(width: 20, height: 20)
                configuration.label.font(.system(size: 13))
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: configuration.isOn)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

private struct MeetingCheckmark: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.width * 0.37, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        }
    }
}

struct MeetingSheetButtonStyle: ButtonStyle {
    let isPrimary: Bool

    func makeBody(configuration: Configuration) -> some View {
        MeetingSheetButtonBody(configuration: configuration, isPrimary: isPrimary)
    }
}

private struct MeetingSheetButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isPrimary: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        let shape = Capsule()
        let isLit = isHovered && isEnabled
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isPrimary ? Color.white : Color.primary)
            .padding(.horizontal, isPrimary ? 18 : 15)
            .frame(height: 36)
            .background(shape.fill(isPrimary ? VocaDesign.accentSolid : Color.primary.opacity(isLit ? 0.1 : 0.055)))
            .overlay(shape.fill(Color.white.opacity(isPrimary && isLit ? 0.1 : 0)))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.42)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .onHover { isHovered = $0 }
            .animation(MeetingMotion.feedback, value: isHovered)
            .animation(MeetingMotion.feedback, value: configuration.isPressed)
            .animation(MeetingMotion.feedback, value: isEnabled)
    }
}

/// The one filled button of the Meetings sidebar.
struct MeetingNewButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.white)
            .background(VocaDesign.accentSolid, in: Capsule())
            .overlay(Capsule().fill(Color.white.opacity(isHovered ? 0.1 : 0)))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .onHover { isHovered = $0 }
            .animation(MeetingMotion.feedback, value: isHovered)
            .animation(MeetingMotion.feedback, value: configuration.isPressed)
    }
}

/// A row of the meeting history.
struct MeetingRowStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Color.primary.opacity(configuration.isPressed ? 0.08 : isHovered ? 0.045 : 0),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .onHover { isHovered = $0 }
            .animation(MeetingMotion.feedback, value: isHovered)
    }
}
