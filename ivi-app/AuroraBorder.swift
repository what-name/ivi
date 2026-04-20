import SwiftUI

/// A rotating conic-gradient border. Applies to any view; intended for the
/// input pill but generalizable to any rounded shape.
///
/// Rendered inside a screensaver panel — uses TimelineView(.animation)
/// since `withAnimation` silently fails in that context.
struct AuroraBorder: ViewModifier {
    var cornerRadius: CGFloat = 18
    var lineWidth: CGFloat = 1.5
    var cyclePeriod: Double = 6.0    // seconds per full rotation

    func body(content: Content) -> some View {
        content.overlay(
            TimelineView(.animation) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let phase = (t.truncatingRemainder(dividingBy: cyclePeriod)) / cyclePeriod
                let angle = Angle.degrees(phase * 360)

                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(
                        AngularGradient(
                            gradient: Gradient(colors: [
                                ARC.cyan,
                                ARC.blue,
                                ARC.orange,
                                ARC.yellow,
                                ARC.red,
                                ARC.cyan
                            ]),
                            center: .center,
                            angle: angle
                        ),
                        lineWidth: lineWidth
                    )
            }
        )
    }
}

extension View {
    func auroraBorder(cornerRadius: CGFloat = 18, lineWidth: CGFloat = 1.5) -> some View {
        modifier(AuroraBorder(cornerRadius: cornerRadius, lineWidth: lineWidth))
    }
}

#Preview("Aurora") {
    RoundedRectangle(cornerRadius: 18)
        .fill(Color(hex: 0x141217))
        .frame(width: 360, height: 52)
        .auroraBorder(cornerRadius: 18, lineWidth: 1.5)
        .padding(40)
        .background(Color.black)
}
