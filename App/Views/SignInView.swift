import AuthenticationServices
import KeelCore
import SwiftUI

/// Signing in, one question at a time: the address, then (only if it has
/// to be asked) the server, then how to sign in. Each answer is checked as
/// it is typed; answered questions fold into a card at the top, where a tap
/// goes back to them. The envelope above answers along the way.
struct SignInView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model: SignInModel
    @State private var step: Step
    @State private var mistakes = 0
    /// The server was just found: the envelope shows its check a moment
    /// before the next question.
    @State private var justFound = false
    @State private var welcome: String?
    @FocusState private var focus: Step?
    private let isAdding: Bool
    private let grantsManagement: Bool

    enum Step: Hashable {
        case email, server, method, username, password
    }

    /// With `existing`, signs that account in again (in a sheet): same
    /// account id, so its cache and the drafts kept on the device stay.
    /// `adding`: one more account, in a sheet. `grantingManagement`: signed
    /// in, but the token sees mail only; authorizing again asks for more.
    init(existing: AccountConfig? = nil, adding: Bool = false, grantingManagement: Bool = false) {
        let model = SignInModel(existing: existing)
        _model = State(initialValue: model)
        _step = State(initialValue: existing == nil ? .email : (model.usesPassword ? .password : .method))
        isAdding = adding
        grantsManagement = grantingManagement
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                EnvelopeMark(mood: mood, typing: typing, mistakes: mistakes, width: 64)
                    .padding(.top, 28)
                    .padding(.bottom, 24)
                if !answered.isEmpty {
                    answeredCard
                        .padding(.bottom, 28)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
                question
                    .id(welcome == nil ? step : nil)
                    .transition(stepTransition)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) { actions }
        .background(Color.keelBackground)
        // In a sheet: not swiped away while signing in or welcoming, which
        // would carry on and switch accounts out of sight.
        .interactiveDismissDisabled(model.isWorking || justFound || welcome != nil)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.gentle, value: step)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.gentle, value: welcome)
        .animation(Motion.standard, value: model.error)
        .animation(Motion.standard, value: model.found)
        .onChange(of: model.email) { model.addressChanged() }
        // Filling in the host it found is not a change to look up again.
        .onChange(of: model.server) { if model.found?.baseURL.host() != model.server { model.addressChanged() } }
        .onChange(of: model.username) { model.clearError() }
        .onChange(of: model.password) { model.clearError() }
        .onChange(of: emailLooksRight) { _, isRight in if isRight { Feedback.selection() } }
        .onAppear { focus = step == .method ? nil : step }
        .onChange(of: step) { _, step in focus = step == .method ? nil : step }
        .task {
            // Signing in again: the server is known, look it up right away.
            guard model.existing != nil, model.found == nil else { return }
            await lookUp()
        }
    }

    // MARK: State

    private var emailLooksRight: Bool { ServerDiscovery.domain(of: model.email) != nil }

    private var mood: EnvelopeMark.Mood {
        if welcome != nil { return .done }
        if model.isWorking && model.found == nil { return .searching }
        if model.error != nil { return .problem }
        if let found = model.found, !found.isStalwart { return .problem }
        if justFound || (model.found != nil && step != .email && step != .server) { return .found }
        switch step {
        case .email: return emailLooksRight ? .ready : .idle
        case .server: return model.server.trimmingCharacters(in: .whitespaces).isEmpty ? .idle : .ready
        default: return .ready
        }
    }

    /// What is being typed now, for the envelope's nod.
    private var typing: Int {
        switch step {
        case .email: return model.email.count
        case .server: return model.server.count
        case .username: return model.username.count
        case .password: return model.password.count
        case .method: return 0
        }
    }

    private var stepTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .move(edge: .bottom).combined(with: .opacity),
            removal: .opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
    }

    // MARK: Answered

    private struct Answer: Identifiable {
        let id: Step
        let label: String
        let value: String
        let verified: Bool
    }

    private var answered: [Answer] {
        var answers: [Answer] = []
        if step != .email || welcome != nil {
            answers.append(Answer(id: .email, label: String(localized: "邮箱"), value: model.email, verified: false))
        }
        if let found = model.found, step != .email, step != .server {
            answers.append(
                Answer(
                    id: .server, label: String(localized: "服务器"),
                    // Where the password will go, not just what was typed.
                    value: found.redirectedHost ?? found.baseURL.host() ?? model.server,
                    verified: found.isStalwart && found.redirectedHost == nil))
        }
        if step == .password, model.usernameDiffers {
            answers.append(Answer(id: .username, label: String(localized: "用户名"), value: model.username, verified: false))
        }
        return answers
    }

    private var answeredCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(answered.enumerated()), id: \.element.id) { index, answer in
                if index > 0 { Divider().padding(.leading, 20) }
                Button {
                    goBack(to: answer.id)
                } label: {
                    HStack(spacing: 8) {
                        Text(answer.label).foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        Text(answer.value).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                        if answer.verified {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 20)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isWorking || justFound || welcome != nil || !canGoBack(to: answer.id))
                .accessibilityLabel("\(answer.label) \(answer.value)")
                .accessibilityHint(canGoBack(to: answer.id) ? String(localized: "回去修改") : "")
                .transition(.opacity)
            }
        }
        .background(Color.keelSurface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    /// Signing in again keeps the account's address and server; only the
    /// login name can still be corrected.
    private func canGoBack(to answer: Step) -> Bool {
        model.existing == nil || answer == .username
    }

    /// A tap on an answer: that question again. Whatever was found from it
    /// is looked up again afterwards.
    private func goBack(to answer: Step) {
        guard canGoBack(to: answer) else { return }
        Feedback.selection()
        switch answer {
        case .email:
            model.startOver()
            step = .email
        case .server:
            model.chooseServer()
            step = .server
        default:
            step = answer
        }
    }

    // MARK: Questions

    @ViewBuilder
    private var question: some View {
        if let welcome {
            heading(welcome, String(localized: "正在打开收件箱。"))
        } else {
            switch step {
            case .email:
                heading(
                    isAdding ? String(localized: "添加哪个邮箱？") : String(localized: "用哪个邮箱登录？"),
                    String(localized: "Keel 会自己找到你的 Stalwart 服务器。"))
                field(.email) {
                    TextField("邮箱", text: $model.email, prompt: Text("you@example.com"))
                        .keyboardType(.emailAddress)
                        .textContentType(.username)
                        .submitLabel(.continue)
                }
                hint(for: .email)
            case .server:
                heading(String(localized: "服务器地址是？"), serverReason)
                field(.server) {
                    TextField("服务器", text: $model.server, prompt: Text("mail.example.com"))
                        .keyboardType(.URL)
                        .submitLabel(.continue)
                }
                hint(for: .server)
            case .method:
                if model.existing != nil {
                    let connecting = model.isWorking && model.found == nil
                    if grantsManagement {
                        heading(String(localized: "再授权一次"), connecting ? String(localized: "正在连接服务器。") : String(localized: "这次会请求完整的账号权限。同意后，收信规则、应用密码和服务器管理就都能用了。"))
                    } else {
                        heading(String(localized: "重新登录"), connecting ? String(localized: "正在连接服务器。") : String(localized: "登录过期了，再登录一次就好。"))
                    }
                } else {
                    heading(String(localized: "找到你的 Stalwart 了"), serverLine)
                }
                if let elsewhere = loginPageElsewhere {
                    // The token will go to the mail server, but the sign-in
                    // page is on another host: worth a look before typing a
                    // password there.
                    Label("登录页在 \(elsewhere)，不是 \(model.found?.sessionURL.host() ?? "")。确认是你的服务器再继续。", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.blue)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let error = model.error { errorLine(error) }
            case .username:
                heading(String(localized: "用户名是？"), String(localized: "Stalwart 里的登录名和邮箱不一样时才需要填。"))
                field(.username) {
                    TextField("用户名", text: $model.username, prompt: Text(model.email))
                        .textContentType(.username)
                        .submitLabel(.continue)
                }
            case .password:
                heading(model.existing != nil ? String(localized: "重新登录") : String(localized: "最后一步：密码"), String(localized: "开了两步验证的账号，用在 Stalwart 里建的应用密码。"))
                field(.password) {
                    SecureField("密码", text: $model.password, prompt: Text("密码或应用密码"))
                        .textContentType(.password)
                        .submitLabel(.go)
                }
                if let found = model.found, let moved = found.redirectedHost {
                    // The server sent the sign-in on to another host: the
                    // password goes there, so say so before it's typed.
                    Label("\(found.baseURL.host() ?? model.server) 把登录转到了 \(moved)，密码会发到那里。确认是你的服务器再继续。", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.blue)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                hint(for: .password)
            }
        }
    }

    private var serverReason: String {
        if let found = model.found, !found.isStalwart { return String(localized: "这台不是 Stalwart 服务器。Keel 只连接 Stalwart。") }
        if model.triedDiscovery { return String(localized: "没能从邮箱地址找到服务器，填一下 Stalwart 的地址。") }
        return String(localized: "填 Stalwart 的网址，比如 mail.example.com。")
    }

    private var serverLine: String {
        guard let found = model.found else { return "" }
        let host = found.baseURL.host() ?? ""
        guard let version = found.implementation else { return host }
        return "\(version) · \(host)"
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.largeTitle.weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 20)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// One answer: a single large field, checked as it is typed.
    private func field<Content: View>(_ which: Step, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            content()
                .font(.title2)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: which)
                // For the UI tests: the title alone is not always the label.
                .accessibilityIdentifier("signin-\(which)")
                .onSubmit { advance() }
                .disabled(model.isWorking)
            if fieldLooksRight(which) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
                    .accessibilityLabel("格式没问题")
            }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 60)
        .background(Color.keelSurface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(model.error != nil ? Color.red.opacity(0.6) : .clear, lineWidth: 1.5)
        }
        .modifier(Shake(travel: reduceMotion ? 0 : 10, shakes: CGFloat(mistakes)))
        .animation(.linear(duration: 0.42), value: mistakes)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.snappy, value: fieldLooksRight(which))
    }

    private func fieldLooksRight(_ which: Step) -> Bool {
        switch which {
        case .email: return emailLooksRight
        case .server: return model.found?.isStalwart == true
        default: return false
        }
    }

    @ViewBuilder
    private func hint(for which: Step) -> some View {
        Group {
            if let error = model.error {
                errorLine(error)
            } else if model.isWorking && model.found == nil {
                Label("正在找你的 Stalwart 服务器…", systemImage: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.secondary)
            } else if justFound, model.found != nil {
                Label("找到了：\(serverLine)", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            } else if which == .email, !model.email.isEmpty, !emailLooksRight {
                Text("写完整，比如 you@example.com").foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    private func errorLine(_ error: String) -> some View {
        Label(error, systemImage: "exclamationmark.circle.fill")
            .font(.footnote)
            .foregroundStyle(.red)
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Actions

    /// The step's one main action, above the keyboard, and what else it
    /// offers under it.
    private var actions: some View {
        VStack(spacing: 10) {
            if welcome == nil {
                // Both as wide as the wider one, whatever the language.
                VStack(spacing: 12) {
                    primaryButton
                    secondaryButton
                }
                .fixedSize(horizontal: true, vertical: false)
                usernameLink
            }
            if step == .email && welcome == nil {
                Text("Keel 只连接 Stalwart 邮件服务器，通过 JMAP 收发邮件。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(Color.keelBackground)
    }

    /// Signing in again, and the server did not answer: look again.
    private var needsLookUp: Bool {
        (step == .method || step == .password) && model.found == nil
    }

    private var primaryTitle: String {
        if needsLookUp { return String(localized: "再试一次") }
        switch step {
        case .email, .server, .username: return String(localized: "继续")
        case .method: return String(localized: "用 Stalwart 登录")
        case .password: return String(localized: "登录")
        }
    }

    private var canGoOn: Bool {
        guard !model.isWorking, !justFound else { return false }
        if needsLookUp { return true }
        switch step {
        case .email: return emailLooksRight
        case .server: return !model.server.trimmingCharacters(in: .whitespaces).isEmpty
        case .username: return true
        case .method: return model.found != nil
        case .password: return model.canSignInWithPassword
        }
    }

    /// The OAuth sign-in page's host (where the password is typed), when
    /// it is not the mail server's.
    private var loginPageElsewhere: String? {
        guard let found = model.found, let endpoint = found.oauth?.authorizationEndpoint,
            let page = endpoint.host()?.lowercased(), let server = found.sessionURL.host()?.lowercased(),
            page != server
        else { return nil }
        return page
    }

    private var primaryButton: some View {
        Button(action: advance) {
            ZStack {
                Text(primaryTitle).opacity(model.isWorking ? 0 : 1)
                if model.isWorking { ProgressView().tint(.white) }
            }
            .frame(maxWidth: .infinity)
            .submitLabel()
            .contentTransition(.opacity)
        }
        .prominentGlassButton()
        .disabled(!canGoOn)
        .animation(Motion.standard, value: canGoOn)
    }

    /// The other way on: as large as the main button, tinted instead of glass.
    @ViewBuilder
    private var secondaryButton: some View {
        switch step {
        case .email where emailLooksRight && !model.isWorking:
            otherButton(String(localized: "自己填服务器地址")) {
                model.chooseServer()
                step = .server
            }
        case .method where model.found != nil && !model.isWorking:
            otherButton(String(localized: "改用应用密码")) {
                model.usesPassword = true
                step = .password
            }
        case .password where model.offersOAuth && !model.isWorking:
            otherButton(String(localized: "改用 Stalwart 登录页")) {
                model.usesPassword = false
                step = .method
            }
        default:
            EmptyView()
        }
    }

    private func otherButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            Feedback.selection()
            action()
        } label: {
            Text(title).lineLimit(1).frame(maxWidth: .infinity).submitLabel()
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(Color.accentColor)
    }

    /// A rarely needed correction: a small link under the buttons.
    @ViewBuilder
    private var usernameLink: some View {
        if step == .password, !model.isWorking, !model.usernameDiffers {
            Button {
                Feedback.selection()
                step = .username
            } label: {
                Text("用户名不是邮箱")
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// The step's main action: look the server up, or sign in.
    private func advance() {
        guard canGoOn else {
            // Return on a field that is not ready: say so with a shake.
            if !model.isWorking { stumble() }
            return
        }
        if needsLookUp {
            Task { await lookUp() }
            return
        }
        switch step {
        case .email, .server:
            Task { await lookUp() }
        case .username:
            step = .password
        case .method:
            Task { await signInWithOAuth() }
        case .password:
            Task { await signInWithPassword() }
        }
    }

    private func lookUp() async {
        await model.findServer()
        guard let found = model.found, found.isStalwart else {
            stumble()
            if model.existing == nil {
                // Next, only the server: typed by hand from here on.
                model.showsServerField = true
                step = .server
            }
            focus = step == .method ? nil : step
            return
        }
        Feedback.success()
        guard step == .email || step == .server else {
            // Signing in again: the way the server offers now (its sign-in
            // page may be gone, leaving the password).
            step = model.usesPassword ? .password : .method
            return
        }
        let from = step
        justFound = true
        try? await Task.sleep(for: .milliseconds(reduceMotion ? 300 : 700))
        justFound = false
        // The address changed during the pause: stay where it is now.
        guard step == from, model.found == found else { return }
        step = model.usesPassword ? .password : .method
    }

    private func stumble() {
        Feedback.warning()
        mistakes += 1
    }

    private func signInWithPassword() async {
        guard let result = await model.signInWithPassword() else {
            if model.error != nil { stumble() }
            return
        }
        await finish(result.0, result.1)
    }

    private func signInWithOAuth() async {
        let session = webAuthenticationSession
        let result = await model.signInWithOAuth { url in
            // Adding an account: a fresh browser session, or the sign-in
            // page would go straight through as the account already here.
            try await session.authenticate(
                using: url, callbackURLScheme: OAuthClient.callbackScheme,
                preferredBrowserSession: isAdding ? .ephemeral : .shared)
        }
        guard let result else {
            if model.error != nil { stumble() }
            return
        }
        await finish(result.0, result.1)
    }

    /// Signed in: the envelope flies off with a welcome, then the mail.
    private func finish(_ config: AccountConfig, _ credential: Credential) async {
        Feedback.success()
        focus = nil
        let name = config.displayName.isEmpty ? config.email : config.displayName
        welcome = model.existing != nil ? String(localized: "欢迎回来") : String(localized: "欢迎，\(name)")
        try? await Task.sleep(for: .milliseconds(reduceMotion ? 400 : 1000))
        do {
            if let existing = model.existing {
                try app.didReauthenticate(config, credential: credential, id: existing.id)
            } else {
                try app.didSignIn(config, credential: credential)
            }
            // In a sheet (signing in again, adding an account); nothing to
            // close on the first sign-in.
            dismiss()
        } catch {
            welcome = nil
            model.failed(error)
            stumble()
        }
    }
}
