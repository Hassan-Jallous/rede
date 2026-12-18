import SwiftUI

/// Keep the landscape still while meters and timestamps update.
struct MeetingArtwork: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VocaScene(mood: scheme == .dark ? .night : .dusk, animated: false, scrim: false, framing: .horizon)
            .overlay(LinearGradient(colors: [.black.opacity(0.03), .black.opacity(0.64)],
                                    startPoint: .top, endPoint: .bottom))
            .accessibilityHidden(true)
    }
}

struct MeetingSignalPill: View {
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduce
    private let heights: [CGFloat] = [5, 9, 14, 8, 18, 16, 11, 19, 13, 7, 5]

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(red: 1, green: 0.31, blue: 0.29)).frame(width: 7, height: 7)
            HStack(spacing: 2) {
                ForEach(heights.indices, id: \.self) { i in
                    Capsule().fill(.white)
                        .frame(width: 2.3, height: 3 + heights[i] * sqrt(min(1, CGFloat(max(0, level)) * 3)))
                }
            }
            .animation(reduce ? nil : .easeInOut(duration: 0.22), value: level)
        }
        .frame(width: 86, height: 34)
        .background(Color(white: 0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        .accessibilityHidden(true)
    }
}

struct MeetingWelcome: View {
    var disabled: Bool
    var start: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            MeetingArtwork()
                .frame(maxWidth: .infinity)
                .frame(height: 144)
                .overlay(alignment: .bottomLeading) {
                    Label("Alles bleibt auf diesem Mac", systemImage: "lock.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.93)).padding(18)
                }
                .clipShape(RoundedRectangle(cornerRadius: 17))
            Spacer()
            Text("Dein erstes Meeting").font(VocaDesign.display(29))
            Text("Nimm beide Seiten auf. Rede ordnet die Stimmen zu und hält die wichtigsten Punkte für dich fest.")
                .font(.system(size: 14)).lineSpacing(3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 332)
                .padding(.vertical, 14)
            Button("Aufnahme vorbereiten …", action: start)
                .disabled(disabled)
                .buttonStyle(VocaPrimaryButtonStyle())
            Spacer()
        }.padding(22)
    }
}
