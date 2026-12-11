import SwiftUI

/// Shown on first launch (and after signing out of every account): a calm
/// entrance with the app's paper envelope and blue fold line, leading into the
/// step-by-step sign-in flow.
struct WelcomeView: View {
    let onStart: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var foldTrim: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 32)
            VStack(spacing: 24) {
                EnvelopeMark(mood: .ready, width: 96, foldTrim: foldTrim)
                    .scaleEffect(appeared || reduceMotion ? 1 : 0.92)
                    .opacity(appeared ? 1 : 0)
                VStack(spacing: 8) {
                    Text("Keel")
                        .font(.system(size: 34, weight: .bold))
                    Text("专为 Stalwart 打造的邮件客户端")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared || reduceMotion ? 0 : 8)
            }
            .padding(.horizontal, 24)
            Spacer(minLength: 32)
            Spacer(minLength: 16)
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                Button {
                    Feedback.selection()
                    onStart()
                } label: {
                    Text("登录")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .accessibilityIdentifier("welcome-sign-in")

                Text("直连你的 Stalwart 服务器，收发邮件与管理后台")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .opacity(appeared ? 1 : 0)
        }
        .background(Color.keelBackground.ignoresSafeArea())
        .onAppear {
            if reduceMotion {
                foldTrim = 1
                withAnimation(.easeInOut(duration: 0.2)) {
                    appeared = true
                }
            } else {
                withAnimation(Motion.gentle) {
                    appeared = true
                }
                withAnimation(.easeOut(duration: 0.55).delay(0.12)) {
                    foldTrim = 1
                }
            }
        }
    }
}
