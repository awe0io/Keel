import AuthenticationServices
import KeelCore
import SwiftUI

struct SignInView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.dismiss) private var dismiss
    @State private var model: SignInModel
    @FocusState private var focus: Field?
    private let isAdding: Bool

    enum Field { case email, server, username, password }

    /// With `existing`, signs that account in again (in a sheet): same
    /// account id, so its cache and the drafts kept on the device stay.
    /// `adding`: one more account, in a sheet.
    init(existing: AccountConfig? = nil, adding: Bool = false) {
        _model = State(initialValue: SignInModel(existing: existing))
        isAdding = adding
    }

    private var title: String {
        if model.existing != nil { return "重新登录" }
        return isAdding ? "添加账号" : "登录"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("邮箱") {
                        TextField("邮箱", text: $model.email, prompt: Text("you@example.com"))
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .focused($focus, equals: .email)
                            .submitLabel(.continue)
                            .onSubmit { Task { await model.findServer() } }
                    }
                    if model.showsServerField {
                        LabeledContent("服务器") {
                            TextField("服务器", text: $model.server, prompt: Text("mail.example.com"))
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .multilineTextAlignment(.trailing)
                                .focused($focus, equals: .server)
                                .submitLabel(.continue)
                                .onSubmit { Task { await model.findServer() } }
                        }
                    }
                } footer: {
                    if !model.showsServerField {
                        Button("手动填写服务器地址") {
                            model.showsServerField = true
                            focus = .server
                        }
                        .font(.footnote)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                }

                if let error = model.error {
                    Section {
                        StatusCard(color: .red, title: "没能登录", detail: error)
                            .listRowBackground(Color.red.opacity(0.12))
                    }
                }

                if let found = model.found {
                    Section {
                        StatusCard(
                            color: found.isStalwart ? .green : .orange,
                            title: found.implementation ?? (found.isStalwart ? "Stalwart" : "不是 Stalwart 服务器"),
                            detail: found.baseURL.host()
                        )
                        .listRowBackground((found.isStalwart ? Color.green : Color.orange).opacity(0.12))
                    }
                    if model.usesPassword {
                        passwordSection
                    }
                }

                Section {
                    primaryButton
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    if model.found != nil, model.offersOAuth {
                        Button(model.usesPassword ? "改用 Stalwart 登录页" : "改用应用密码") {
                            withAnimation(Motion.standard) { model.usesPassword.toggle() }
                            if model.usesPassword { focus = .password }
                        }
                        .frame(maxWidth: .infinity)
                    }
                } footer: {
                    Text("Keel 只连接 Stalwart 邮件服务器，通过 JMAP 收发邮件。")
                }
            }
            .navigationTitle(title)
            .onChange(of: model.email) { model.addressChanged() }
            .onChange(of: model.server) { if model.found?.baseURL.host() != model.server { model.addressChanged() } }
            .onAppear { if model.existing == nil { focus = .email } }
            .task {
                // The server is known: look it up right away.
                guard model.existing != nil, model.found == nil else { return }
                await model.findServer()
                if model.usesPassword { focus = .password }
            }
        }
    }

    private var passwordSection: some View {
        Section {
            LabeledContent("用户名") {
                TextField("用户名", text: $model.username, prompt: Text(model.email))
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .focused($focus, equals: .username)
            }
            LabeledContent("密码") {
                SecureField("密码", text: $model.password, prompt: Text("密码或应用密码"))
                    .textContentType(.password)
                    .multilineTextAlignment(.trailing)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { Task { await signInWithPassword() } }
            }
        } footer: {
            Text("开了两步验证的账号，请在 Stalwart 的账号设置里建一个应用密码。")
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        let title = model.found == nil ? "继续" : "登录"
        Button {
            Task {
                if model.found == nil {
                    await model.findServer()
                    if model.usesPassword { focus = .password }
                } else if model.usesPassword {
                    await signInWithPassword()
                } else {
                    await signInWithOAuth()
                }
            }
        } label: {
            ZStack {
                Text(title).opacity(model.isWorking ? 0 : 1)
                if model.isWorking { ProgressView().tint(.white) }
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .disabled(model.found == nil ? !model.canContinue : (model.usesPassword && !model.canSignInWithPassword))
    }

    private func signInWithPassword() async {
        guard let result = await model.signInWithPassword() else { return }
        finish(result.0, result.1)
    }

    private func signInWithOAuth() async {
        let session = webAuthenticationSession
        let result = await model.signInWithOAuth { url in
            try await session.authenticate(
                using: url, callbackURLScheme: OAuthClient.callbackScheme, preferredBrowserSession: .shared)
        }
        guard let result else { return }
        finish(result.0, result.1)
    }

    private func finish(_ config: AccountConfig, _ credential: Credential) {
        do {
            if let existing = model.existing {
                try app.didReauthenticate(config, credential: credential, id: existing.id)
            } else {
                try app.didSignIn(config, credential: credential)
            }
            Feedback.success()
            // In a sheet (signing in again, adding an account); nothing to
            // close on the first sign-in.
            dismiss()
        } catch {
            Feedback.warning()
        }
    }
}
