// The visible pill is smaller than its existing hit target.
// Hovering reveals VocaMac's full controls without activating a window.
import SwiftUI

struct DictationBubble: View {
    enum Phase: Equatable { case connecting, listening, finishing }

    let phase: Phase
    let level: Float
    let tick: Int
    let preview: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    private static let weights: [CGFloat] = [0.21, 0.45, 0.73, 0.42, 0.92, 1, 0.55, 0.87, 0.48, 0.33, 0.17]

    private func height(_ index: Int) -> CGFloat {
        let signal = sqrt(min(1, max(0, CGFloat(level) * 2.7)))
        let phaseOffset = Double(index) * 1.48
        let movement = reduceMotion ? 1 : 0.8 + 0.2 * sin(Double(tick) * 0.62 + phaseOffset)
        return 2.2 + 14.4 * signal * Self.weights[index] * movement
    }

    private static func tailWords(_ preview: String) -> String {
        var words = preview.suffix(60).split(whereSeparator: \.isWhitespace)[...]
        while words.count > 1 && words.joined(separator: " ").count > 26 { words = words.dropFirst() }
        return words.joined(separator: " ")
    }

    var body: some View {
        HStack(spacing: 8) {
            if phase == .listening {
                Circle().fill(Color(red: 1, green: 0.31, blue: 0.29)).frame(width: 6, height: 6)
                HStack(spacing: 2) {
                    ForEach(Self.weights.indices, id: \.self) { index in
                        Capsule().fill(.white).frame(width: 2.2, height: height(index))
                    }
                }
                .frame(height: 18)
                .animation(reduceMotion ? nil : .interactiveSpring(response: 0.14, dampingFraction: 0.8), value: tick)
                if !preview.isEmpty {
                    Text(verbatim: Self.tailWords(preview))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1).truncationMode(.head)
                        .frame(maxWidth: 212, alignment: .leading)
                        .transition(.opacity)
                }
            } else if reduceMotion {
                Image(systemName: phase == .connecting ? "mic" : "ellipsis")
            } else {
                ProgressView().controlSize(.small).tint(.white)
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .padding(.horizontal, 11)
        .frame(minWidth: 62, maxWidth: 308, minHeight: 28, maxHeight: 28)
        .fixedSize(horizontal: true, vertical: true)
        .background { surface }
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.21), radius: 5, y: 2)
        .animation(reduceMotion ? nil : .smooth(duration: 0.15), value: preview.isEmpty)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(phase == .listening ? "Aufnahme" : phase == .connecting ? "Mikrofon startet" : "Verarbeitung")
        .accessibilityValue(preview)
    }

    @ViewBuilder private var surface: some View {
        if #available(macOS 26, *), !opaque && contrast == .standard {
            Capsule().fill(Color(white: 0.065).opacity(0.97))
                .overlay { Color.clear.glassEffect(.regular.tint(.black.opacity(0.68)), in: Capsule()) }
                .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        } else {
            Capsule().fill(Color(white: 0.075))
                .overlay(Capsule().strokeBorder(.white.opacity(contrast == .increased ? 0.65 : 0.16), lineWidth: 0.75))
        }
    }
}
