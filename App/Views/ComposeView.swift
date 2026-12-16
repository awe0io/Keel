import JMAP
import KeelCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Writing a message. No cancel button: pulling the sheet down keeps what was
/// written as a draft, on the device first and then on the server.
struct ComposeView: View {
    let account: AccountModel
    let title: String

    @State private var message: OutgoingMessage
    @State private var to: String
    @State private var cc: String
    @State private var bcc: String
    @State private var showsCopies: Bool
    @State private var draftId: String?
    @State private var isSending = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var didSend = false
    /// A try ended without the server's answer: it may have gone out.
    @State private var unanswered = false
    @State private var error: String?
    @State private var errorTitle = String(localized: "没能发送")
    /// Files on their way up: shown with a spinner, and no sending yet.
    @State private var uploading: [Upload] = []
    @State private var picksPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var picksFiles = false
    /// The fields above the body, as tall as they are: at large text sizes
    /// they scroll in at most half the height, so the body keeps room.
    @State private var headerHeight: CGFloat = 0
    @FocusState private var focus: Field?
    @Environment(\.dismiss) private var dismiss

    enum Field { case to, cc, bcc, subject, body }

    struct Upload: Identifiable {
        let id = UUID()
        let name: String
    }

    private let original: OutgoingMessage
    /// The device copy this continues, when the draft never reached the server.
    /// Always one, so a copy kept when the app went to the background and
    /// the one kept on closing are the same draft, not two.
    private let pendingId: UUID

    init(account: AccountModel, request: ComposeRequest) {
        self.account = account
        title = request.title
        original = request.message
        pendingId = request.pendingId ?? UUID()
        _message = State(initialValue: request.message)
        _to = State(initialValue: request.message.to.map(AddressFormatter.full).joined(separator: ", "))
        _cc = State(initialValue: request.message.cc.map(AddressFormatter.full).joined(separator: ", "))
        _bcc = State(initialValue: request.message.bcc.map(AddressFormatter.full).joined(separator: ", "))
        _showsCopies = State(initialValue: !request.message.cc.isEmpty || !request.message.bcc.isEmpty)
        _draftId = State(initialValue: request.draftId)
    }

    /// The message as typed, with the address fields parsed.
    private var current: OutgoingMessage {
        var current = message
        current.to = AddressFormatter.parse(to)
        current.cc = AddressFormatter.parse(cc)
        current.bcc = AddressFormatter.parse(bcc)
        return current
    }

    /// The first recipient that is not an address, as typed.
    private var invalidRecipient: String? {
        current.recipients.first { !AddressFormatter.isValid($0.email) }.map { $0.email.isEmpty ? ($0.name ?? "") : $0.email }
    }

    private var canSend: Bool {
        let current = current
        return !isSending && uploading.isEmpty && !current.recipients.isEmpty
            && current.recipients.allSatisfy { AddressFormatter.isValid($0.email) }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                VStack(spacing: 0) {
                    ScrollView {
                        header
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(headerHeight, proxy.size.height * 0.5))
                    TextEditor(text: $message.body)
                        .focused($focus, equals: .body)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 11)
                        .padding(.top, 4)
                        .accessibilityLabel("正文")
                }
            }
            // What is on screen is what goes out: no edits after tapping send.
            .disabled(isSending)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await send() }
                    } label: {
                        if isSending {
                            ProgressView()
                        } else {
                            Label("发送", systemImage: "arrow.up")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .disabled(!canSend)
                }
            }
            .photosPicker(isPresented: $picksPhotos, selection: $photos, matching: .any(of: [.images, .videos]))
            .onChange(of: photos) {
                let picked = photos
                photos = []
                guard !picked.isEmpty else { return }
                clearAttachError()
                for item in picked { Task { await attach(item) } }
            }
            .fileImporter(isPresented: $picksFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
                result in
                guard case .success(let urls) = result else { return }
                clearAttachError()
                for url in urls { Task { await attach(url) } }
            }
        }
        // Pulling the sheet down mid-send would save a second copy of a
        // message that is about to go out.
        // Nor mid-upload: the draft kept would be missing that file.
        .interactiveDismissDisabled(isSending || !uploading.isEmpty)
        .onAppear {
            focus = to.isEmpty ? .to : .body
        }
        .onDisappear { keepDraft() }
        // Kept on the device as the app goes to the background too: the
        // system may end it there, and the composer never closes (#73).
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, !isSending { keepDraft(announce: false) }
        }
    }

    /// Everything above the body.
    private var header: some View {
            VStack(spacing: 0) {
                if let error {
                    // A plain grey block with red words, not a red card.
                    StatusCard(color: .red, title: errorTitle, detail: error)
                        .padding(12)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                addressRow(String(localized: "收件人"), text: $to, field: .to)
                if showsCopies {
                    addressRow(String(localized: "抄送"), text: $cc, field: .cc)
                    addressRow(String(localized: "密送"), text: $bcc, field: .bcc)
                    fromRow
                } else {
                    Button {
                        withAnimation(Motion.standard) { showsCopies = true }
                        focus = .cc
                    } label: {
                        HStack {
                            Text("抄送 / 密送，发件人").foregroundStyle(.secondary)
                            Spacer()
                            Text(message.from.email).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .font(.body)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 16)
                }
                if let invalid = invalidRecipient, focus != .to, focus != .cc, focus != .bcc {
                    // Why sending is greyed out, said once the field is left (#73).
                    Text("“\(invalid)”不像是邮箱地址")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    Divider().padding(.leading, 16)
                }
                if sendsFromHiddenAddress {
                    // Stalwart sends a temporary (masked) address's mail
                    // with the account's own address as envelope sender.
                    Text("发件人是临时邮箱地址，但服务器的退信地址（Return-Path）仍是你的主地址，对方看原始信头能看到。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    Divider().padding(.leading, 16)
                }
                HStack(spacing: 8) {
                    Text("主题").foregroundStyle(.secondary)
                    TextField("", text: $message.subject)
                        .focused($focus, equals: .subject)
                        .submitLabel(.next)
                        .onSubmit { focus = .body }
                        .accessibilityLabel("主题")
                    Menu {
                        Button {
                            picksPhotos = true
                        } label: {
                            Label("照片或视频", systemImage: "photo.on.rectangle")
                        }
                        Button {
                            picksFiles = true
                        } label: {
                            Label("文件", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "paperclip")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("添加附件")
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
                .frame(minHeight: 44)
                Divider().padding(.leading, 16)
                if message.attachments.contains(where: { !message.isHTMLImage($0) }) || !uploading.isEmpty {
                    attachmentRow
                    Divider().padding(.leading, 16)
                }
                if message.losesFormatting {
                    Text("这封草稿原来带格式。改了正文后会存成纯文本，格式会去掉。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    Divider().padding(.leading, 16)
                }
            }
    }

    private func addressRow(_ label: String, text: Binding<String>, field: Field) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(label).foregroundStyle(.secondary)
                TextField("", text: text)
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: field)
                    .accessibilityLabel(label)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            Divider().padding(.leading, 16)
        }
    }

    /// The files: carried over from the original or the draft, or added
    /// here, each removable; ones still uploading with a spinner.
    private var attachmentRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(uploading) { upload in
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(upload.name).lineLimit(1)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("正在上传 \(upload.name)")
                }
                // Not the images the kept HTML shows: they go with it.
                // By position: two files alike (the same one added twice)
                // are each their own row, and only that one goes (#73).
                ForEach(message.attachments.indices.filter { !message.isHTMLImage(message.attachments[$0]) }, id: \.self) {
                    index in
                    let part = message.attachments[index]
                    HStack(spacing: 6) {
                        Image(systemName: part.symbol).foregroundStyle(.secondary)
                        Text(part.name?.isEmpty == false ? part.name! : String(localized: "附件")).lineLimit(1)
                        Text(MailDateFormatter.byteCount(part.size))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Button {
                            withAnimation(Motion.standard) {
                                if message.attachments.indices.contains(index) { message.attachments.remove(at: index) }
                            }
                        } label: {
                            // 44 to tap, though the capsule is 32 tall.
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, -6)
                        .padding(.trailing, -6)
                        .accessibilityLabel("移除 \(part.name ?? String(localized: "附件"))")
                    }
                    .font(.subheadline)
                    .padding(.leading, 12)
                    .frame(height: 32)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    // MARK: Attaching

    private func attach(_ item: PhotosPickerItem) async {
        let type = item.supportedContentTypes.first ?? .jpeg
        let number = message.attachments.count + uploading.count + 1
        var name = String(localized: "照片 \(number).\(type.preferredFilenameExtension ?? "jpg")")
        await upload(name: name) {
            // As a file first: a long video is not read into memory just to
            // learn it is too large.
            guard let picked = try await item.loadTransferable(type: PickedFile.self) else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { try? FileManager.default.removeItem(at: picked.url) }
            var data = try await readChecked(picked.url)
            var mime = type.preferredMIMEType ?? "application/octet-stream"
            // HEIC is not something every mail app can show: sent as JPEG.
            if type.conforms(to: .heic) || type.conforms(to: .heif),
                let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9)
            {
                data = jpeg
                mime = "image/jpeg"
                name = String(localized: "照片 \(number).jpg")
            }
            return (data, name, mime)
        }
    }

    private func attach(_ url: URL) async {
        let name = url.lastPathComponent
        await upload(name: name) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let data = try await readChecked(url)
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return (data, name, type)
        }
    }

    /// A new selection: what went wrong with the last one is past.
    private func clearAttachError() {
        if errorTitle == String(localized: "没能添加附件") { error = nil }
    }

    /// A file's contents, once its size is known to be within what the
    /// server takes.
    private func readChecked(_ url: URL) async throws -> Data {
        let limit = try await account.uploadLimit()
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            throw MailError.tooLarge(limit: limit)
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    /// Reads a file and uploads it; on failure the composer says why.
    private func upload(name: String, read: () async throws -> (Data, String, String)) async {
        let pending = Upload(name: name)
        withAnimation(Motion.standard) { uploading.append(pending) }
        defer { withAnimation(Motion.standard) { uploading.removeAll { $0.id == pending.id } } }
        do {
            let (data, name, type) = try await read()
            let part = try await account.upload(data, name: name, type: type)
            // A failure of another file of the same selection stays shown.
            withAnimation(Motion.standard) { message.attachments.append(part) }
        } catch {
            Feedback.warning()
            let line = String(localized: "“\(name)”：\(error.localizedDescription)")
            // Each file that failed, not just the last.
            if errorTitle == String(localized: "没能添加附件"), let earlier = self.error {
                self.error = earlier + "\n" + line
            } else {
                self.error = line
            }
            errorTitle = String(localized: "没能添加附件")
        }
    }

    @ViewBuilder
    private var fromRow: some View {
        HStack {
            Text("发件人").foregroundStyle(.secondary)
            Spacer()
            if senders.count > 1 {
                Picker("发件人", selection: senderBinding) {
                    ForEach(senders, id: \.self) { sender in
                        Text(sender.name.map { $0.isEmpty ? sender.email : "\($0) <\(sender.email)>" } ?? sender.email)
                            .tag(sender.email.lowercased())
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            } else {
                Text(message.from.email).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        Divider().padding(.leading, 16)
    }

    /// Going out from one of the account's hidden addresses, not an identity.
    private var sendsFromHiddenAddress: Bool {
        account.hiddenAddresses.contains(message.from.email.lowercased())
    }

    /// What a message can go out from: the account's identities, and the
    /// hidden address a reply was written from (the server sends it with
    /// the default identity).
    private var senders: [EmailAddress] {
        // One row per address: identities can share one under different names.
        var list: [EmailAddress] = []
        for identity in account.identities
        where !list.contains(where: { $0.email.caseInsensitiveCompare(identity.email) == .orderedSame }) {
            list.append(identity.address)
        }
        // The one it started with stays on offer after switching away.
        for from in [original.from, message.from]
        where !from.email.isEmpty
            && !list.contains(where: { $0.email.caseInsensitiveCompare(from.email) == .orderedSame })
        {
            list.append(from)
        }
        return list
    }

    private var senderBinding: Binding<String> {
        Binding {
            message.from.email.lowercased()
        } set: { email in
            guard let sender = senders.first(where: { $0.email.lowercased() == email }) else { return }
            let identity = account.identities.first { $0.email.lowercased() == email }
            message.identityId = identity?.id ?? account.defaultIdentity?.id
            message.from = identity?.address ?? sender
        }
    }

    private func send() async {
        isSending = true
        error = nil
        defer { isSending = false }
        // Fixed before the first try, so a retry can tell whether that one
        // went out after all.
        if message.messageId == nil { message.messageId = OutgoingMessage.newMessageId(from: message.from) }
        let attempt = current
        // Look in Sent first when a try may have gone out: one here that
        // got no answer, or one before this composer opened (a draft that
        // already has its Message-ID, kept after such a try).
        let check = unanswered || (original.messageId != nil && attempt.messageId == original.messageId)
        do {
            let outcome = try await account.send(
                attempt, replacingDraft: draftId, pending: pendingId, mayHaveSent: check)
            if case .alreadySent(let asWritten) = outcome {
                guard asWritten else {
                    // An earlier version went out; the changes since did
                    // not. They stay here (and in the draft this replaces),
                    // as a new message, to send.
                    unanswered = false
                    message.messageId = OutgoingMessage.newMessageId(from: message.from)
                    Feedback.warning()
                    errorTitle = String(localized: "没能发送")
                    self.error = String(localized: "改动之前的那一版其实已经发出去了。要把改过的这一版也发出去，再点一次发送。")
                    return
                }
                account.toast = Toast(message: String(localized: "刚才那次其实已经发出去了，没有再发一遍"), kind: .info)
            }
            didSend = true
            dismiss()
        } catch {
            if MailService.mayHaveSent(after: error) { unanswered = true }
            // Saved but not sent: the next try replaces that copy.
            if case MailError.notSubmitted(_, let saved?, _) = error { draftId = saved }
            Feedback.warning()
            errorTitle = String(localized: "没能发送")
            self.error = error.localizedDescription
        }
    }

    /// Leaving without sending keeps a draft, unless nothing changed.
    private func keepDraft(announce: Bool = true) {
        guard !didSend else { return }
        let current = current
        guard !current.isEmpty else {
            // Emptied: nothing to keep, here or in Drafts.
            account.discardEmptiedDraft(draftId, pending: pendingId)
            return
        }
        // Unchanged: wherever it already is (Drafts, this device), it stays.
        guard current != original else { return }
        account.keepDraft(current, replacing: draftId, pending: pendingId, announce: announce)
    }
}

/// A photo or video from the picker as a file in tmp (named `Keel-…`, so
/// a launch clears any left behind), not as data in memory.
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .data) { received in
            let copy = FileManager.default.temporaryDirectory
                .appending(path: "Keel-\(UUID().uuidString)-\(received.file.lastPathComponent)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedFile(url: copy)
        }
    }
}
