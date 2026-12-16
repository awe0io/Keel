import SwiftUI

/// The envelope from the app icon, drawn so it can answer what is going on
/// while signing in. Every movement follows a state: the fold turns blue once
/// the address looks right, draws itself over and over while the server is
/// looked for, a check appears when it is found, the envelope shakes when
/// something is wrong, and it flies off once signed in.
struct EnvelopeMark: View {
    enum Mood: Equatable {
        case idle, ready, searching, found, problem, done
    }

    var mood: Mood
    /// Goes up with each change to what is typed: a small nod per key.
    var typing: Int = 0
    /// Goes up with each mistake: one shake.
    var mistakes: Int = 0
    var width: CGFloat = 64
    /// How much of the flap fold is drawn (0...1), for the welcome entrance.
    var foldTrim: CGFloat = 1

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var height: CGFloat { width * 424 / 648 }
    private var line: CGFloat { max(2, width * 0.035) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            paper
                .overlay { fold }
                .frame(width: width, height: height)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.16), radius: width * 0.06, y: width * 0.04)
            if mood == .found || mood == .done {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: width * 0.34, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.green)
                    .background(Circle().fill(Color.keelBackground).padding(-2))
                    .offset(x: width * 0.14, y: -width * 0.12)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .modifier(Shake(travel: reduceMotion ? 0 : width * 0.12, shakes: CGFloat(mistakes)))
        .keyframeAnimator(initialValue: 1.0, trigger: reduceMotion ? 0 : typing) { content, scale in
            content.scaleEffect(scale, anchor: .bottom)
        } keyframes: { _ in
            KeyframeTrack {
                SpringKeyframe(1.05, duration: 0.07)
                SpringKeyframe(1.0, duration: 0.22)
            }
        }
        .offset(y: mood == .done && !reduceMotion ? -width * 3 : 0)
        .rotationEffect(.degrees(mood == .done && !reduceMotion ? -14 : 0))
        .opacity(mood == .done ? 0 : 1)
        .animation(mood == .done ? .easeIn(duration: 0.45).delay(0.35) : reduceMotion ? .easeInOut(duration: 0.2) : Motion.gentle, value: mood)
        .animation(.linear(duration: 0.42), value: mistakes)
        .accessibilityHidden(true)
    }

    private var paper: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: width * 0.016, bottomLeadingRadius: width * 0.07,
            bottomTrailingRadius: width * 0.07, topTrailingRadius: width * 0.016, style: .continuous
        )
        .fill(LinearGradient(colors: [.white, Color(white: 0.93)], startPoint: .top, endPoint: .bottom))
    }

    private var foldColor: AnyShapeStyle {
        switch mood {
        case .idle:
            return AnyShapeStyle(Color(white: 0.78))
        case .problem:
            return AnyShapeStyle(Color.red)
        default:
            return AnyShapeStyle(
                LinearGradient(
                    colors: [Color(red: 0.30, green: 0.64, blue: 1), Color(red: 0.04, green: 0.39, blue: 0.91)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    @ViewBuilder
    private var fold: some View {
        let style = StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round)
        if mood == .searching && !reduceMotion {
            // Waiting: the fold draws itself, again and again, until the
            // server answers.
            TimelineView(.animation) { context in
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1
                let head = min(1, phase * 1.6)
                let tail = max(0, phase * 1.6 - 0.6)
                Fold()
                    .trim(from: tail, to: head)
                    .stroke(foldColor, style: style)
            }
        } else {
            Fold()
                .trim(from: 0, to: reduceMotion ? 1 : foldTrim)
                .stroke(foldColor, style: style)
                .animation(Motion.standard, value: mood)
        }
    }
}

/// The fold of the flap, in the icon's coordinates (a 648 × 424 body).
private struct Fold: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x / 648, y: rect.minY + rect.height * y / 424)
        }
        var path = Path()
        path.move(to: point(14, 12))
        path.addLine(to: point(294, 276))
        path.addQuadCurve(to: point(354, 276), control: point(324, 300))
        path.addLine(to: point(634, 12))
        return path
    }
}

/// Side to side, a few times per mistake.
struct Shake: GeometryEffect {
    var travel: CGFloat
    var shakes: CGFloat

    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: travel * sin(shakes * .pi * 4), y: 0))
    }
}
