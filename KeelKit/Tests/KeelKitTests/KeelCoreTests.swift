import Foundation
import Testing

@testable import JMAP
@testable import KeelCore

private func bodies() throws -> [Email] {
    try Fixture.response("email_get_body.json")
        .get(MethodCall<GetResponse<Email>>(name: "Email/get", id: "b")).list
}

@Suite("Mailbox tree")
struct MailboxTreeTests {
    @Test func ordersSystemMailboxesAndNamesThemInChinese() throws {
        let mailboxes = try Fixture.response("mailbox_get.json")
            .get(MethodCall<GetResponse<Mailbox>>(name: "Mailbox/get", id: "m")).list
        let nodes = MailboxTree.nodes(mailboxes)
        #expect(nodes.map(\.title) == ["收件箱", "草稿", "已发送", "垃圾邮件", "废纸篓"])
        #expect(nodes.first?.symbol == "tray")
    }

    @Test func nestsCustomFolders() {
        let mailboxes = [
            Mailbox(id: "i", name: "Inbox", role: "inbox"),
            Mailbox(id: "w", name: "Work"),
            Mailbox(id: "p", name: "Projects", parentId: "w"),
            Mailbox(id: "a", name: "Alpha"),
            Mailbox(id: "x", name: "Under inbox", parentId: "i"),
        ]
        let nodes = MailboxTree.nodes(mailboxes)
        #expect(nodes.map(\.title) == ["收件箱", "Alpha", "Under inbox", "Work", "Projects"])
        #expect(nodes.map(\.depth) == [0, 0, 0, 0, 1])
        #expect(MailboxTree.moveTargets(mailboxes, excluding: "i").map(\.id) == ["a", "x", "w", "p"])
    }

    /// Folders that are each other's parent still show, once each, and one
    /// with no id doesn't (#73).
    @Test func survivesLoopsAndEmptyIds() {
        let mailboxes = [
            Mailbox(id: "a", name: "A", parentId: "b"),
            Mailbox(id: "b", name: "B", parentId: "a"),
            Mailbox(id: "c", name: "C", parentId: "c"),
            Mailbox(id: "", name: "Nothing"),
        ]
        let nodes = MailboxTree.nodes(mailboxes)
        #expect(nodes.map(\.id) == ["a", "b", "c"])
        #expect(nodes.map(\.depth) == [0, 1, 0])
    }
}

@Suite("Message rendering")
struct MessageRendererTests {
    @Test func locksDownHTMLMail() throws {
        let newsletter = try #require(try bodies().first { $0.subject == "Stalwart 1.2 is out" })
        let rendered = MessageRenderer.render(newsletter, allowRemoteContent: false)
        #expect(rendered.hasRemoteContent)
        #expect(!rendered.html.contains("<script"))
        #expect(!rendered.html.contains("cid:logo"))
        #expect(rendered.html.contains("keel-blob://blob/"))
        #expect(rendered.html.contains("img-src keel-blob: data:;"))
        #expect(rendered.attachments.isEmpty, "the inline logo is not an attachment")

        let allowed = MessageRenderer.render(newsletter, allowRemoteContent: true)
        #expect(allowed.html.contains("img-src keel-blob: data: https: http:"))
    }

    @Test func listsRealAttachments() throws {
        let invoice = try #require(try bodies().first { $0.subject == "Invoice for December" })
        let rendered = MessageRenderer.render(invoice, allowRemoteContent: false)
        #expect(rendered.attachments.map(\.name) == ["invoice-december.pdf"])
        #expect(!rendered.hasRemoteContent)
        #expect(!rendered.usesOwnColors)
        #expect(rendered.html.contains("Your invoice is attached."))
    }

    @Test func noticesRemoteImagesInSrcset() {
        #expect(MessageRenderer.containsRemoteContent(#"<img srcset="https://cdn.example/a.png 2x">"#))
        #expect(
            MessageRenderer.containsRemoteContent(
                #"<picture><source srcset="keel-blob://blob/x 1x, //cdn.example/b.png 2x"></picture>"#))
        #expect(!MessageRenderer.containsRemoteContent(#"<img srcset="keel-blob://blob/x?type=image/png 1x">"#))
    }

    @Test func turnsPlainTextIntoSafeHTML() {
        let html = MessageRenderer.plainTextToHTML("Hi <b>&\nsee https://stalw.art/docs.\n> quoted\n>> deeper\nback")
        #expect(html.contains("Hi &lt;b&gt;&amp;"))
        #expect(html.contains("<a href=\"https://stalw.art/docs\">https://stalw.art/docs</a>."))
        #expect(html.contains("<blockquote class=\"keel-quote\">quoted<blockquote class=\"keel-quote\">deeper"))
        #expect(html.hasSuffix("back</div>"))
    }

    @Test func stripsActiveContent() {
        let dirty = """
            <p onclick="x()">a</p><script src=x></script><iframe src="https://e.com"></iframe>
            <meta http-equiv="refresh" content="0;url=https://e.com"><a href="javascript:alert(1)">b</a>
            """
        let clean = MessageRenderer.sanitize(dirty)
        #expect(!clean.contains("onclick"))
        #expect(!clean.contains("<script"))
        #expect(!clean.contains("<iframe"))
        #expect(!clean.contains("refresh"))
        #expect(!clean.contains("javascript:"))
    }

    @Test func leavesTextThatLooksLikeAnAttributeAlone() {
        let html = #"<p title="a>b" onclick="x()">Rule one = "test" and online = true</p>"#
        let clean = MessageRenderer.sanitize(html)
        #expect(clean.contains(#"Rule one = "test" and online = true"#))
        #expect(!clean.contains("onclick"))
        #expect(clean.contains(#"title="a>b""#))
    }

    @Test func aSplitTagDoesNotComeBackTogether() {
        let clean = MessageRenderer.sanitize("<scr<script></script>ipt>alert(1)</script><if<iframe></iframe>rame>")
        #expect(!clean.lowercased().contains("<script"))
        #expect(!clean.lowercased().contains("<iframe"))
    }

    @Test func anEmailCannotNameBlobsItself() throws {
        let newsletter = try #require(try bodies().first { $0.subject == "Stalwart 1.2 is out" })
        let own = MessageRenderer.render(newsletter, allowRemoteContent: false)
        // Its own parts may load, by the type and name the email gives them.
        #expect(!own.blobs.isEmpty)
        for part in newsletter.attachments ?? [] {
            guard let blobId = part.blobId else { continue }
            #expect(own.blobs[blobId] == BlobFile(type: part.type, name: part.name ?? "file"))
        }
        let html = #"<img src="keel-blob://blob/someoneElse?type=image/png"><img src="KEEL-BLOB://blob/x">"#
        let clean = MessageRenderer.sanitize(html)
        #expect(!clean.lowercased().contains("keel-blob:"))
    }

    /// Written the ways a browser still reads as attributes.
    @Test func cleansAttributesHoweverTheyAreWritten() {
        let cases = [
            #"<img src=x alt=it's onerror=alert(1)>"#,
            #"<img/onerror=alert(1)>"#,
            #"<img src="x"onerror=alert(1)>"#,
            #"<a title=x" href="keel-blob://blob/OTHER">"#,
            #"<a href="jav&#x61;script:alert(1)">"#,
            #"<a href="java\#tscript:alert(1)">"#,
            #"<img src="keel&#45;blob://blob/OTHER">"#,
            #"<img title=x" alt="y>z" src="keel-blob://blob/OTHER">"#,
            #"<a title=x" alt="y>z" onclick=alert(1) href="javascript:alert(1)">"#,
            #"<div style="background:url(keel\-blob://blob/X)">"#,
            #"<div style="background:url(\6b eel-blob://blob/X)">"#,
            // Markup a browser does not read as tags, holding a value that
            // crosses where it ends.
            #"<!-- <a title="--><img src=x onerror=alert(1)>"> -->"#,
            #"<style><a title="</style><img src=x onerror=alert(1)>"></style>"#,
            #"<? x <a title='?><img src=x onerror=alert(1)>'>"#,
            #"</x y="<a title='"><img src=x onerror=alert(1)>'>"#,
            #"<ä title='<img src=x onerror=alert(1)>'>"#,
            #"<svg><a><animate attributeName=href values="x;javascript:alert(1)"/></a></svg>"#,
            #"<style>body{background:url(keel-blob://blob/OTHER)}</style>"#,
        ]
        for html in cases {
            let clean = MessageRenderer.sanitize(html).lowercased()
            #expect(!clean.contains("onerror"), "\(html)")
            #expect(!clean.contains("keel-blob") && !clean.contains("keel&#45;blob"), "\(html)")
            #expect(!clean.contains("script:"), "\(html)")
        }
    }

    /// "on" inside a value is text, not a handler: nothing after it is lost.
    @Test func keepsValuesThatMentionOn() {
        let html = #"<img alt="Shop online = save" src=a>Important text</p>"#
        #expect(MessageRenderer.sanitize(html) == html)
        // A stray quote after a value starts no value: the text stays.
        let stray = #"<td width="50%"">Sign up online, only once</td><td class="x">ok</td>"#
        #expect(MessageRenderer.sanitize(stray).contains("Sign up online, only once</td>"))
    }

    /// Comments (Outlook's conditional ones too) and a `<style>` stay as written.
    @Test func keepsCommentsAndStyles() {
        let html = #"<!--[if mso]><v:rect fill="t"/><![endif]--><style>p > a { color: red }</style><p>ok</p>"#
        #expect(MessageRenderer.sanitize(html) == html)
        #expect(!MessageRenderer.sanitize(#"<title><a title="</title><iframe src=x></iframe>"></title>"#).contains("<iframe"))
        // Text that only mentions a script URL stays; a style using one goes.
        let text = #"<textarea>Bookmark javascript:history.back() for later</textarea><p>After</p>"#
        #expect(MessageRenderer.sanitize(text) == text)
        #expect(!MessageRenderer.sanitize(#"<style>p { background: url(javascript:x) }</style>"#).contains("javascript"))
    }

    /// Inside `<svg>` a title, a style or CDATA holds markup, not text:
    /// nothing in them gets through as a tag.
    @Test func foreignContentHidesNoMarkup() {
        let cases = [
            #"<svg><title><img src=x onerror=alert(1)><iframe src=https://evil.example></iframe></title></svg>"#,
            #"<svg><style><img src=x onerror=alert(1)><a href="javascript:alert(1)">x</a></style></svg>"#,
            #"<svg><plaintext><p><img src=x onerror=alert(1)><iframe src=https://evil.example></iframe>"#,
            #"<svg><![CDATA[><a title="]]><p><img src=x onerror=alert(1)><iframe src=x></iframe>"></a></svg>"#,
            #"<![CDATA[><img src=x onerror=alert(1)>]]>"#,
        ]
        for html in cases {
            let clean = MessageRenderer.sanitize(html).lowercased()
            #expect(clean.range(of: #"<[a-z][^>]*(onerror|javascript:)"#, options: .regularExpression) == nil, "\(html)")
            #expect(!clean.contains("<iframe") && !clean.contains("<plaintext"), "\(html)")
        }
        // Text in a title reads as written: as is in HTML, escaped in SVG.
        #expect(MessageRenderer.sanitize("<title>a < b</title>") == "<title>a < b</title>")
        #expect(MessageRenderer.sanitize("<svg><title>a < b</title></svg>") == "<svg><title>a &lt; b</title></svg>")
        // A closed SVG title hides nothing after it.
        let closed = #"<svg><title/><circle r="10"/></svg><p>Visible message</p>"#
        #expect(MessageRenderer.sanitize(closed) == closed)
    }

    /// A highlighter's style sheet naming the language stays.
    @Test func keepsAStyleThatOnlyNamesJavaScript() {
        let css = "<style>.language-javascript:before { content: \"JS\" } /* JavaScript: */</style>"
        #expect(MessageRenderer.sanitize(css) == css)
        // The old comment wrapper and a range query stay, or rules would be lost.
        let wrapped = "<style><!-- .notice { color: red } --></style>"
        #expect(MessageRenderer.sanitize(wrapped) == wrapped)
        let range = "<style>@media (width < 600px) { p { color: red } }</style>"
        #expect(MessageRenderer.sanitize(range) == range)
    }

    @Test func showsANestingTooDeepAsText() {
        let deep = String(repeating: "<scr", count: 12) + "<script></script>" + String(repeating: "ipt>", count: 12)
        let clean = MessageRenderer.sanitize(deep)
        #expect(!clean.lowercased().contains("<script"))
    }

    @Test func aBodyOfOpenTagsStaysQuick() {
        let bodies = [
            String(repeating: "<a ", count: 50_000),
            String(repeating: "<a ", count: 50_000) + ">",
            String(repeating: "<meta ", count: 20_000) + ">",
            String(repeating: "<script>", count: 20_000),
            String(repeating: "<a", count: 50_000) + " x>",
        ]
        for html in bodies {
            let start = Date()
            _ = MessageRenderer.sanitize(html)
            #expect(Date().timeIntervalSince(start) < 3)
        }
    }

    /// `<link>` reaches out past the CSP (prefetch, preconnect, a remote
    /// stylesheet), so it goes with the rest (#73).
    @Test func dropsLinks() {
        let clean = MessageRenderer.sanitize(
            #"<link rel="dns-prefetch" href="//t.example"><LINK rel=preconnect href=https://t.example><p>a</p>"#)
        #expect(!clean.lowercased().contains("<link"))
        #expect(clean.contains("<p>a</p>"))
    }

    /// The place an inline image goes can't be written into the mail: one
    /// in an attribute would get the image's markup and break out of it.
    @Test func inlineImageMarkersCantBeForged() {
        var email = Email(id: "e", threadId: "t", mailboxIds: [:], receivedAt: Date())
        email.htmlBody = [
            EmailBodyPart(partId: "1", type: "text/html"),
            EmailBodyPart(partId: "2", blobId: "B1", type: "image/png"),
        ]
        email.bodyValues = ["1": EmailBodyValue(value: "<p title=\"\u{FFFC}keel-image-0\u{FFFC}\">hi</p>")]
        let html = MessageRenderer.render(email, allowRemoteContent: false).html
        #expect(!html.contains("title=\"<img"))
        #expect(html.contains("keel-blob://blob/B1"))
    }

    @Test func replacesACidWithoutQuotesOrInAStyle() {
        var email = Email(id: "e", threadId: "t", mailboxIds: [:], receivedAt: Date())
        email.htmlBody = [EmailBodyPart(partId: "1", type: "text/html")]
        email.bodyValues = [
            "1": EmailBodyValue(value: "<img src=cid:img1>\nHello <b>x</b><div style=\"background:url(&quot;cid:img2&quot;)\">")
        ]
        email.attachments = [
            EmailBodyPart(blobId: "B1", type: "image/png", cid: "img1"),
            EmailBodyPart(blobId: "B2", type: "image/png", cid: "img2"),
        ]
        let html = MessageRenderer.render(email, allowRemoteContent: false).html
        #expect(html.contains("name=file>") || html.contains("image/png>"))
        #expect(html.contains("\nHello <b>x</b>"))
        #expect(html.contains("keel-blob://blob/B2?"))
    }

    /// "cid:" in the words of a mail is not a reference: the part stays an
    /// attachment, and a forward carries it (#73).
    @Test func cidInTheTextIsJustText() {
        var email = Email(id: "e", threadId: "t", mailboxIds: [:], receivedAt: Date())
        email.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        email.bodyValues = ["1": EmailBodyValue(value: "The logo is cid:logo, see attached.")]
        email.attachments = [EmailBodyPart(blobId: "BL", name: "logo.png", type: "image/png", cid: "logo")]
        let rendered = MessageRenderer.render(email, allowRemoteContent: false)
        #expect(rendered.attachments.map(\.blobId) == ["BL"])
        #expect(ReplyComposer.forwardedAttachments(of: email).map(\.blobId) == ["BL"])
        // In HTML text likewise; in a tag or a style sheet it is replaced.
        email.htmlBody = [EmailBodyPart(partId: "1", type: "text/html")]
        email.bodyValues = ["1": EmailBodyValue(value: "<p>Reply with cid:logo</p>")]
        #expect(MessageRenderer.render(email, allowRemoteContent: false).attachments.map(\.blobId) == ["BL"])
        email.bodyValues = ["1": EmailBodyValue(value: "<style>p{background:url(cid:logo)}</style><p>x</p>")]
        let styled = MessageRenderer.render(email, allowRemoteContent: false)
        #expect(!styled.html.contains("cid:logo"))
    }

    @Test func replacesEachCidExactly() {
        var email = Email(id: "e", threadId: "t", mailboxIds: [:], receivedAt: Date())
        email.htmlBody = [EmailBodyPart(partId: "1", type: "text/html")]
        email.bodyValues = ["1": EmailBodyValue(value: #"<img src="cid:img1"><img src="CID:img10"><img src='cid:<logo@x>'>"#)]
        email.attachments = [
            EmailBodyPart(blobId: "B1", type: "image/png", cid: "img1"),
            EmailBodyPart(blobId: "B10", type: "image/png", cid: "img10"),
            EmailBodyPart(blobId: "BL", type: "image/png", cid: "<logo@x>"),
        ]
        let rendered = MessageRenderer.render(email, allowRemoteContent: false)
        #expect(rendered.html.contains("keel-blob://blob/B1?"))
        #expect(rendered.html.contains("keel-blob://blob/B10?"))
        #expect(rendered.html.contains("keel-blob://blob/BL?"))
        #expect(!rendered.html.lowercased().contains("cid:"))
        #expect(rendered.attachments.isEmpty)
    }

    /// Percent-encoded (RFC 2392), closing an unquoted `<img/>`, with
    /// "&amp;", and an image in the body itself (multipart/mixed) that the
    /// HTML shows: each shown once, where the HTML puts it.
    @Test func replacesCidsHoweverTheyAreWritten() {
        var email = Email(id: "e", threadId: "t", mailboxIds: [:], receivedAt: Date())
        email.htmlBody = [
            EmailBodyPart(partId: "1", type: "text/html"),
            EmailBodyPart(partId: "2", blobId: "BI", type: "image/png", cid: "<inline@x>"),
        ]
        email.bodyValues = [
            "1": EmailBodyValue(
                value: #"<img src="cid:logo%40example.com"><img src=cid:img1/><img src="cid:a&amp;b"><img src="cid:inline@x"><img src="cid:it's@x">"#)
        ]
        email.attachments = [
            EmailBodyPart(partId: "3", blobId: "BL", type: "image/png", cid: "<logo@example.com>"),
            EmailBodyPart(partId: "4", blobId: "B1", type: "image/png", cid: "img1"),
            EmailBodyPart(partId: "5", blobId: "BA", type: "image/png", cid: "a&b"),
            EmailBodyPart(partId: "6", blobId: "BQ", type: "image/png", cid: "it's@x"),
        ]
        let rendered = MessageRenderer.render(email, allowRemoteContent: false)
        for blob in ["BL", "B1", "BA", "BI", "BQ"] {
            #expect(rendered.html.components(separatedBy: "keel-blob://blob/\(blob)?").count == 2, "\(blob)")
        }
        #expect(!rendered.html.lowercased().contains("cid:"))
        #expect(rendered.attachments.isEmpty)

        // A long run of "&" after "cid:" stays quick.
        email.bodyValues = ["1": EmailBodyValue(value: "<img src=\"cid:" + String(repeating: "&a", count: 200_000) + "\">")]
        let start = Date()
        _ = MessageRenderer.render(email, allowRemoteContent: false)
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func roundTripsBlobURLs() throws {
        let string = MessageRenderer.blobURL(blobId: "cAbC123", type: "image/png", name: "logo 1.png")
        let url = try #require(URL(string: string))
        let reference = try #require(MessageRenderer.blobReference(from: url))
        #expect(reference.blobId == "cAbC123")
        #expect(reference.type == "image/png")
        #expect(reference.name == "logo 1.png")
    }
}

@Suite("Composing")
struct ComposingTests {
    let shanghai: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()
    let zh = Locale(identifier: "zh_Hans_CN")

    @Test func prefixesSubjectsOnce() {
        #expect(ReplyComposer.replySubject("Hello") == "Re: Hello")
        #expect(ReplyComposer.replySubject("RE: Hello") == "RE: Hello")
        #expect(ReplyComposer.replySubject("回复：你好") == "回复：你好")
        #expect(ReplyComposer.forwardSubject("Hello") == "Fwd: Hello")
        #expect(ReplyComposer.forwardSubject("Fw: Hello") == "Fw: Hello")
    }

    @Test func repliesToTheSenderWithThreadingHeaders() throws {
        let plan = try #require(try bodies().first { $0.subject == "周五的发布计划" })
        let me = Identity(id: "id1", name: "Keel Tester", email: "tester@example.org")
        let reply = ReplyComposer.draft(
            .reply, to: plan, from: me, myAddresses: ["tester@example.org"], calendar: shanghai, locale: zh)
        #expect(reply.to == [EmailAddress(name: "Alice Chen", email: "alice@example.org")])
        #expect(reply.cc.isEmpty)
        #expect(reply.subject == "Re: 周五的发布计划")
        #expect(reply.inReplyTo == ["plan-1@example.org"])
        #expect(reply.references == ["plan-1@example.org"])
        #expect(reply.replyingTo == plan.id)
        #expect(reply.identityId == "id1")
        #expect(reply.body.contains("Alice Chen 写道："))
        #expect(reply.body.contains("> 周五下午三点发布 1.2"))
    }

    @Test func aReplyToAHiddenAddressGoesOutFromIt() {
        let original = Email(
            id: "e1", threadId: "t", mailboxIds: ["a": true], receivedAt: Date(),
            from: [EmailAddress(name: "Shop", email: "news@shop.example")],
            to: [EmailAddress(email: "Shop.k2x9@example.org")],
            cc: [EmailAddress(email: "friend@example.net"), EmailAddress(email: "shop.k2x9@example.org")],
            subject: "Your order")
        let me = Identity(id: "id1", name: "Keel Tester", email: "tester@example.org")
        let hidden: Set<String> = ["shop.k2x9@example.org"]
        let reply = ReplyComposer.draft(
            .replyAll, to: original, from: me, myAddresses: ["tester@example.org"], hidden: hidden)
        #expect(reply.from == EmailAddress(email: "Shop.k2x9@example.org"))
        #expect(reply.identityId == "id1")
        #expect(reply.to.map(\.email) == ["news@shop.example"])
        #expect(reply.cc.map(\.email) == ["friend@example.net"])
        // Following up on my own reply sent from it: still from it.
        let mine = Email(
            id: "e2", threadId: "t", mailboxIds: ["s": true], receivedAt: Date(),
            from: [EmailAddress(email: "shop.k2x9@example.org")],
            to: [EmailAddress(name: "Shop", email: "news@shop.example")], subject: "Re: Your order")
        let followUp = ReplyComposer.draft(.reply, to: mine, from: me, myAddresses: ["tester@example.org"], hidden: hidden)
        #expect(followUp.from.email == "shop.k2x9@example.org")
        #expect(followUp.to.map(\.email) == ["news@shop.example"])
        // No identity yet: my own address, not a hidden one.
        let early = ReplyComposer.draft(
            .reply, to: mine, from: nil, myAddresses: ["tester@example.org", "a.zzz@example.org"],
            hidden: ["a.zzz@example.org"])
        #expect(early.from.email == "tester@example.org")
        // A forward is mine to send as myself.
        let forward = ReplyComposer.draft(.forward, to: original, from: me, myAddresses: [], hidden: hidden)
        #expect(forward.from.email == "tester@example.org")
    }

    @Test func replyAllLeavesMeOut() {
        let original = {
            var email = Email(
                id: "e1", threadId: "t", mailboxIds: ["a": true], receivedAt: Date(),
                from: [EmailAddress(name: "Bob Li", email: "bob@example.net")],
                to: [EmailAddress(name: "Alice Chen", email: "alice@example.org")],
                cc: [EmailAddress(name: "Keel Tester", email: "Tester@example.org")],
                subject: "Re: plan")
            email.messageId = ["m2@example.net"]
            email.references = ["m1@example.org"]
            return email
        }()
        let reply = ReplyComposer.draft(.replyAll, to: original, from: nil, myAddresses: ["tester@example.org"])
        #expect(reply.to.map(\.email) == ["bob@example.net"])
        #expect(reply.cc.map(\.email) == ["alice@example.org"])
        #expect(reply.subject == "Re: plan")
        #expect(reply.references == ["m1@example.org", "m2@example.net"])
    }

    @Test func forwardsWithAHeaderBlock() throws {
        let invoice = try #require(try bodies().first { $0.subject == "Invoice for December" })
        let forward = ReplyComposer.draft(
            .forward, to: invoice, from: nil, myAddresses: [], calendar: shanghai, locale: zh)
        #expect(forward.subject == "Fwd: Invoice for December")
        #expect(forward.to.isEmpty)
        #expect(forward.forwarding == invoice.id)
        #expect(forward.body.contains("---------- 转发的邮件 ----------"))
        #expect(forward.body.contains("发件人: Billing <billing@example.net>"))
        #expect(forward.body.contains("Your invoice is attached."))
    }

    @Test func forwardCarriesTheAttachments() throws {
        let invoice = try #require(try bodies().first { $0.subject == "Invoice for December" })
        let forward = ReplyComposer.draft(.forward, to: invoice, from: nil, myAddresses: [])
        #expect(forward.attachments.map(\.name) == ["invoice-december.pdf"])
        let draft = MailService.draftObject(forward, mailboxId: "d")
        let file = try #require(draft["attachments"]?.arrayValue?.first)
        #expect(file["blobId"]?.stringValue == invoice.attachments?.first?.blobId)
        #expect(file["name"] == "invoice-december.pdf")
        #expect(file["type"] == "application/pdf")
        #expect(file["disposition"] == "attachment")
    }

    @Test func forwardLeavesInlineImagesBehind() throws {
        let newsletter = try #require(try bodies().first { $0.subject == "Stalwart 1.2 is out" })
        let forward = ReplyComposer.draft(.forward, to: newsletter, from: nil, myAddresses: [])
        #expect(forward.attachments.isEmpty)
        #expect(MailService.draftObject(forward, mailboxId: "d")["attachments"] == nil)
    }

    @Test func keepsLinkTargetsInPlainText() {
        let html = """
            <p>See <a href="https://example.com/invoice?id=1&amp;x=2">View invoice</a> or \
            <a href="https://stalw.art">https://stalw.art</a>, mail <a href="mailto:bob@example.net">Bob</a>.</p>\
            <a href="https://t.example/x"><img src="cid:logo"></a><p>Literal &amp;lt;tag&amp;gt; stays</p>
            """
        let text = ReplyComposer.stripTags(html)
        #expect(text.contains("View invoice <https://example.com/invoice?id=1&x=2>"))
        #expect(text.contains("https://stalw.art,"))
        #expect(!text.contains("https://stalw.art <"))
        #expect(text.contains("Bob <bob@example.net>"))
        #expect(text.contains("https://t.example/x\nLiteral &lt;tag&gt; stays"))
    }

    @Test func decodesCharacterReferencesOnce() {
        let html = "<p>&#20013;&#25991; &#x1F600; &euro;100 &copy; &amp;#20013; &amp;lt; &bogus; &#0; a&b</p>"
        #expect(ReplyComposer.stripTags(html) == "中文 😀 €100 © &#20013; &lt; &bogus; \u{FFFD} a&b")
    }

    @Test func resumesASavedDraft() {
        var draft = Email(
            id: "d1", threadId: "t", mailboxIds: ["d": true], keywords: ["$draft": true], receivedAt: Date(),
            from: [EmailAddress(name: "Keel Tester", email: "Tester@example.org")],
            to: [EmailAddress(name: "Alice Chen", email: "alice@example.org")], subject: "Re: plan")
        draft.bcc = [EmailAddress(email: "boss@example.org")]
        draft.inReplyTo = ["m1@example.org"]
        draft.references = ["m1@example.org"]
        draft.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        draft.bodyValues = ["1": EmailBodyValue(value: "还没写完")]
        draft.attachments = [
            EmailBodyPart(partId: "2", blobId: "b2", size: 24, name: "a.pdf", type: "application/pdf")
        ]
        let me = Identity(id: "id1", name: "Keel Tester", email: "tester@example.org")
        let message = ReplyComposer.resume(draft, identities: [me])
        #expect(message.identityId == "id1")
        #expect(message.to.map(\.email) == ["alice@example.org"])
        #expect(message.bcc.map(\.email) == ["boss@example.org"])
        #expect(message.subject == "Re: plan")
        #expect(message.body == "还没写完")
        #expect(message.inReplyTo == ["m1@example.org"])
        #expect(message.attachments.map(\.blobId) == ["b2"])
        #expect(!draft.hasTruncatedBody)
        draft.bodyValues = ["1": EmailBodyValue(value: "还没写", isTruncated: true)]
        #expect(draft.hasTruncatedBody)
    }

    @Test func keepsAnHTMLDraftsFormattingUntilTheTextIsEdited() throws {
        var draft = Email(
            id: "d1", threadId: "t", mailboxIds: ["d": true], keywords: ["$draft": true], receivedAt: Date(),
            from: [EmailAddress(email: "tester@example.org")], subject: "Plan")
        draft.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        draft.htmlBody = [EmailBodyPart(partId: "2", type: "text/html")]
        draft.bodyValues = ["1": EmailBodyValue(value: "Hello"), "2": EmailBodyValue(value: "<p><b>Hello</b></p>")]
        var message = ReplyComposer.resume(draft, identities: [])
        #expect(message.originalHTML == "<p><b>Hello</b></p>")
        #expect(!message.losesFormatting)
        // Untouched: the HTML goes back with it.
        let kept = MailService.draftObject(message, mailboxId: "d")
        #expect(kept["htmlBody"] != nil)
        #expect(kept["bodyValues"]?["html"]?["value"] == "<p><b>Hello</b></p>")
        // Kept on the device, it still has its HTML.
        let reloaded = try JSONDecoder().decode(OutgoingMessage.self, from: JSONEncoder().encode(message))
        #expect(reloaded.originalHTML == message.originalHTML)
        #expect(!reloaded.losesFormatting)
        // An image the HTML shows stays inline under its Content-ID.
        var withImage = message
        withImage.originalHTML = "<p>Hello <img src=\"cid:Logo%40x\"></p>"
        withImage.attachments = [
            EmailBodyPart(blobId: "b1", size: 3, name: "logo.png", type: "image/png", cid: "<logo@x>"),
            EmailBodyPart(blobId: "b2", size: 4, name: "plan.pdf", type: "application/pdf"),
        ]
        let files = try #require(MailService.draftObject(withImage, mailboxId: "d")["attachments"]?.arrayValue)
        #expect(files.count == 2)
        #expect(files.first?["disposition"] == "inline")
        #expect(files.first?["cid"] == "logo@x")
        #expect(files.last?["disposition"] == "attachment")
        #expect(files.last?["cid"] == nil)
        // Its sent copy, image inline as it went out, is the same message:
        // a retry finds it instead of sending it twice.
        var sent = Email(
            id: "s1", threadId: "t", mailboxIds: ["s": true], receivedAt: Date(),
            from: [EmailAddress(email: "tester@example.org")], subject: "Plan")
        sent.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        sent.bodyValues = ["1": EmailBodyValue(value: "Hello")]
        sent.attachments = [
            EmailBodyPart(blobId: "c1", size: 3, name: "logo.png", type: "image/png", disposition: "inline", cid: "<logo@x>"),
            EmailBodyPart(blobId: "c2", size: 4, name: "plan.pdf", type: "application/pdf", disposition: "attachment"),
        ]
        #expect(MailService.isSame(withImage, as: sent))
        sent.attachments?.removeLast()
        #expect(!MailService.isSame(withImage, as: sent))
        // Edited: plain text only, and the composer says so.
        message.body = "Hello again"
        #expect(message.losesFormatting)
        let edited = MailService.draftObject(message, mailboxId: "d")
        #expect(edited["htmlBody"] == nil)
        #expect(edited["bodyValues"]?["html"] == nil)
    }

    @Test func keepsAPlainAppendixOfAnHTMLDraft() {
        var draft = Email(
            id: "d1", threadId: "t", mailboxIds: ["d": true], keywords: ["$draft": true], receivedAt: Date(),
            from: [EmailAddress(email: "tester@example.org")], subject: "Plan")
        draft.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        draft.htmlBody = [EmailBodyPart(partId: "2", type: "text/html"), EmailBodyPart(partId: "3", type: "text/plain")]
        draft.bodyValues = [
            "1": EmailBodyValue(value: "Hello"), "2": EmailBodyValue(value: "<p>Hello</p>"),
            "3": EmailBodyValue(value: "Appendix"),
        ]
        let html = ReplyComposer.resume(draft, identities: []).originalHTML
        #expect(html?.hasPrefix("<p>Hello</p>") == true)
        #expect(html?.contains("Appendix") == true)
    }

    @Test func keepsTheImagesAnHTMLDraftShows() throws {
        var draft = Email(
            id: "d1", threadId: "t", mailboxIds: ["d": true], keywords: ["$draft": true], receivedAt: Date(),
            from: [EmailAddress(email: "tester@example.org")], subject: "Plan")
        draft.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        draft.htmlBody = [
            EmailBodyPart(partId: "2", type: "text/html"),
            EmailBodyPart(partId: "3", blobId: "img", size: 5, name: "logo.png", type: "image/png", cid: "<logo@x>"),
        ]
        draft.bodyValues = ["1": EmailBodyValue(value: "Hello"), "2": EmailBodyValue(value: "<img src=\"cid:logo@x\">")]
        var message = ReplyComposer.resume(draft, identities: [])
        #expect(message.attachments.count == 1)
        #expect(message.isHTMLImage(message.attachments[0]))
        let kept = try #require(MailService.draftObject(message, mailboxId: "d")["attachments"]?.arrayValue)
        #expect(kept.first?["cid"] == "logo@x")
        // Edited: the HTML goes, and the image it showed with it; a file
        // that is inline but not shown by it (a forward's) stays.
        message.body = "Hello again"
        #expect(MailService.draftObject(message, mailboxId: "d")["attachments"] == nil)
        message.attachments.append(
            EmailBodyPart(blobId: "file", size: 3, name: "a.png", type: "image/png", disposition: "inline", cid: "<a@x>"))
        let files = try #require(MailService.draftObject(message, mailboxId: "d")["attachments"]?.arrayValue)
        #expect(files.count == 1)
        #expect(files.first?["blobId"] == "file")
    }

    @Test func parsesRecipientFields() {
        let parsed = AddressFormatter.parse("Alice Chen <alice@example.org>, bob@example.net；\"Li, Carol\" <carol@example.com>")
        #expect(parsed == [
            EmailAddress(name: "Alice Chen", email: "alice@example.org"),
            EmailAddress(name: nil, email: "bob@example.net"),
            EmailAddress(name: "Li, Carol", email: "carol@example.com"),
        ])
        #expect(AddressFormatter.full(parsed[2]) == "\"Li, Carol\" <carol@example.com>")
        // A Chinese name with a full-width comma comes back as one address.
        let team = EmailAddress(name: "市场部，北京", email: "bj@example.org")
        #expect(AddressFormatter.parse(AddressFormatter.full(team)) == [team])
        #expect(AddressFormatter.isValid("a@b.co"))
        #expect(!AddressFormatter.isValid("a@b"))
    }

    @Test func formatsListDates() throws {
        let now = try #require(JMAPCoding.parseDate("2026-12-10T06:32:00Z"))  // Thu 14:32 in Shanghai
        func format(_ string: String) throws -> String {
            MailDateFormatter.listString(
                for: try #require(JMAPCoding.parseDate(string)), now: now, calendar: shanghai, locale: zh)
        }
        #expect(try format("2026-12-10T01:05:00Z") == "09:05")
        #expect(try format("2026-12-09T01:05:00Z") == "昨天")
        #expect(try format("2026-12-07T01:05:00Z") == "周一")
        #expect(try format("2026-11-30T01:05:00Z") == "11月30日")
        #expect(try format("2025-12-09T01:05:00Z") == "2025年12月9日")
    }
}

@Suite("Server discovery")
struct DiscoveryTests {
    @Test func guessesServersFromTheAddress() {
        #expect(
            ServerDiscovery.candidates(email: "me@Example.org", server: nil).map(\.absoluteString) == [
                "https://mail.example.org", "https://example.org", "https://jmap.example.org",
            ])
        #expect(
            ServerDiscovery.candidates(email: "me@example.org", server: "http://127.0.0.1:18890/jmap/session")
                .map(\.absoluteString) == ["http://127.0.0.1:18890"])
        #expect(ServerDiscovery.candidates(email: "nobody", server: nil).isEmpty)
        #expect(ServerDiscovery.normalize("Mail.Example.org/")?.absoluteString == "https://mail.example.org")
    }

    @Test func recognisesStalwartWithoutCredentials() async throws {
        let transport = MockTransport { request in
            switch request.url?.path {
            case "/jmap/session": return (200, try Fixture.data("session_anonymous.json"))
            case "/.well-known/oauth-authorization-server": return (200, try Fixture.data("oauth_metadata.json"))
            default: return (404, Data())
            }
        }
        let server = try await ServerDiscovery(transport: transport).probe(URL(string: "http://127.0.0.1:18890")!)
        #expect(server.isStalwart)
        #expect(server.sessionURL.absoluteString == "http://127.0.0.1:18890/jmap/session")
        #expect(server.oauth?.supportsKeelSignIn == true)
        #expect(server.implementation?.hasPrefix("Stalwart") == true)
    }
    /// An HTTPS server redirected to plain HTTP: the password is not sent there.
    @Test func refusesARedirectToPlainHTTP() async throws {
        struct Downgrading: HTTPTransport {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                components.scheme = "http"
                let response = HTTPURLResponse(
                    url: components.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (try Fixture.data("session_anonymous.json"), response)
            }
            func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
                throw URLError(.unsupportedURL)
            }
        }
        await #expect(throws: JMAPError.self) {
            _ = try await ServerDiscovery(transport: Downgrading()).probe(URL(string: "https://mail.example.org")!)
        }
    }
}

@Suite("OAuth")
struct OAuthTests {
    @Test func computesPKCEChallenge() {
        // RFC 7636 appendix B.
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(pkce.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(PKCE.generate().verifier.count >= 43)
    }

    @Test func buildsTheAuthorizationRequest() throws {
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        #expect(metadata.registrationEndpoint?.path == "/auth/register")
        let url = OAuthClient().authorizationURL(
            metadata: metadata, clientId: "swc1.x", pkce: PKCE(verifier: "v".padding(toLength: 43, withPad: "v", startingAt: 0)),
            state: "s1", loginHint: "me@example.org")
        let items = Dictionary(
            uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map {
                ($0.name, $0.value ?? "")
            })
        #expect(url.path == "/login")
        #expect(items["redirect_uri"] == "one.darker.keel:/oauth/callback")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["scope"] == "openid urn:ietf:params:oauth:scope:mail urn:stalwart:oauth:scope:full")
        #expect(items["login_hint"] == "me@example.org")
    }

    /// Without Stalwart's own scope the token can't see rules, app passwords
    /// or the admin. Asked for only where the server offers it.
    @Test func asksForStalwartsScopeWhereOffered() throws {
        var metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        #expect(metadata.offersManagement)
        #expect(OAuthClient.scope(for: metadata).hasSuffix(" urn:stalwart:oauth:scope:full"))
        metadata.scopesSupported = ["openid", "urn:ietf:params:oauth:scope:mail"]
        #expect(!metadata.offersManagement)
        #expect(OAuthClient.scope(for: metadata) == "openid urn:ietf:params:oauth:scope:mail")
        metadata.scopesSupported = nil
        #expect(OAuthClient.scope(for: metadata) == "openid urn:ietf:params:oauth:scope:mail")
    }

    @Test func checksTheCallback() throws {
        let issuer = "http://127.0.0.1:18890"
        let ok = URL(string: "one.darker.keel:/oauth/callback?code=abc&state=s1&iss=http%3A%2F%2F127.0.0.1%3A18890")!
        #expect(try OAuthClient.code(from: ok, state: "s1", issuer: issuer) == "abc")
        #expect(throws: OAuthError.stateMismatch) {
            try OAuthClient.code(from: ok, state: "other", issuer: issuer)
        }
        #expect(throws: OAuthError.issuerMismatch) {
            try OAuthClient.code(from: ok, state: "s1", issuer: "https://evil.example")
        }
        let denied = URL(string: "one.darker.keel:/oauth/callback?error=access_denied&state=s1")!
        #expect(throws: OAuthError.server(code: "access_denied", description: nil)) {
            try OAuthClient.code(from: denied, state: "s1", issuer: issuer)
        }
        // A server that says it sends `iss`: a redirect without it is refused.
        let noIssuer = try #require(URL(string: "keel://oauth?code=abc&state=s1"))
        #expect(try OAuthClient.code(from: noIssuer, state: "s1", issuer: issuer) == "abc")
        #expect(throws: OAuthError.issuerMismatch) {
            try OAuthClient.code(from: noIssuer, state: "s1", issuer: issuer, requiresIssuer: true)
        }
    }

    @Test func refreshesOnceForConcurrentFailures() async throws {
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let transport = MockTransport { request in
            #expect(request.url?.path == "/auth/token")
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            #expect(body.contains("grant_type=refresh_token"))
            #expect(body.contains("refresh_token=r1"))
            Thread.sleep(forTimeInterval: 0.05)
            return (200, Data(#"{"access_token":"a2","refresh_token":"r2","expires_in":3600,"token_type":"Bearer"}"#.utf8))
        }
        let stored = StoredTokens()
        let authenticator = OAuthAuthenticator(
            tokens: OAuthTokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(3000)),
            clientId: "swc1.x", metadata: metadata, client: OAuthClient(transport: transport)
        ) { stored.set($0) }

        async let first = authenticator.recoverFromUnauthorized(rejected: "Bearer a1")
        async let second = authenticator.recoverFromUnauthorized(rejected: "Bearer a1")
        let results = try await [first, second]
        #expect(results == [true, true])
        #expect(transport.requests.count == 1)
        #expect(stored.value?.refreshToken == "r2")
        #expect(try await authenticator.authorizationHeader() == "Bearer a2")
    }

    @Test func keepsFreshTokensWhenTheKeychainFails() async throws {
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let transport = MockTransport { _ in
            (200, Data(#"{"access_token":"a2","refresh_token":"r2","expires_in":3600,"token_type":"Bearer"}"#.utf8))
        }
        let keychain = FlakyKeychain(failures: 1)
        let authenticator = OAuthAuthenticator(
            tokens: OAuthTokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(10)),
            clientId: "swc1.x", metadata: metadata, client: OAuthClient(transport: transport)
        ) { try keychain.store($0) }
        // About to expire: refreshes. The write fails, but r1 is spent, so a2 is used anyway.
        #expect(try await authenticator.authorizationHeader() == "Bearer a2")
        #expect(keychain.value == nil)
        // The next request writes them.
        #expect(try await authenticator.authorizationHeader() == "Bearer a2")
        #expect(keychain.value?.refreshToken == "r2")
        #expect(transport.requests.count == 1)
    }
}

extension OAuthTests {
    /// The captured metadata, as if the server at `issuer` had published it.
    private func metadata(issuer: String, token: String? = nil) throws -> OAuthMetadata {
        var metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let origin = URL(string: issuer)!
        func moved(_ url: URL) -> URL {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            components.scheme = origin.scheme
            components.host = origin.host
            components.port = origin.port
            return components.url!
        }
        metadata.issuer = issuer
        metadata.authorizationEndpoint = moved(metadata.authorizationEndpoint)
        metadata.tokenEndpoint = token.map { URL(string: $0)! } ?? moved(metadata.tokenEndpoint)
        metadata.registrationEndpoint = metadata.registrationEndpoint.map(moved)
        metadata.revocationEndpoint = metadata.revocationEndpoint.map(moved)
        return metadata
    }

    @Test func trustsOnlyMetadataOfTheServerAsked() throws {
        let base = URL(string: "https://mail.example.org")!
        #expect(OAuthClient.trusts(try metadata(issuer: "https://mail.example.org"), from: base, answeredBy: nil))
        #expect(OAuthClient.trusts(try metadata(issuer: "https://mail.example.org/"), from: base, answeredBy: nil))
        // Another name for the server, as Stalwart's public URL may be: its
        // endpoints are all there.
        #expect(OAuthClient.trusts(try metadata(issuer: "https://mx.example.org"), from: base, answeredBy: nil))
        // An issuer the endpoints are not on.
        var mixed = try metadata(issuer: "https://mail.example.org")
        mixed.issuer = "https://other.example"
        #expect(!OAuthClient.trusts(mixed, from: base, answeredBy: nil))
        #expect(!OAuthClient.trusts(try metadata(issuer: "http://mail.example.org"), from: base, answeredBy: nil))
        #expect(
            !OAuthClient.trusts(
                try metadata(issuer: "https://mail.example.org", token: "http://mail.example.org/auth/token"),
                from: base, answeredBy: nil))
        // Redirected to another HTTPS server: that one answers for itself.
        let moved = URL(string: "https://login.example.org/.well-known/oauth-authorization-server")!
        #expect(OAuthClient.trusts(try metadata(issuer: "https://login.example.org"), from: base, answeredBy: moved))
        // The server asked, with an endpoint on a third party: not taken,
        // even though the issuer is right (#73).
        for path in [\OAuthMetadata.authorizationEndpoint, \.tokenEndpoint] {
            var elsewhere = try metadata(issuer: "https://mail.example.org")
            elsewhere[keyPath: path] = URL(string: "https://evil.example/oauth")!
            #expect(!OAuthClient.trusts(elsewhere, from: base, answeredBy: nil))
        }
        var registration = try metadata(issuer: "https://mail.example.org")
        registration.registrationEndpoint = URL(string: "https://evil.example/register")!
        #expect(!OAuthClient.trusts(registration, from: base, answeredBy: nil))
        var revocation = try metadata(issuer: "https://mail.example.org")
        revocation.revocationEndpoint = URL(string: "https://evil.example/revoke")!
        #expect(!OAuthClient.trusts(revocation, from: base, answeredBy: nil))
        // A local server on plain HTTP, as the captured metadata comes.
        let local = URL(string: "http://127.0.0.1:18890")!
        #expect(OAuthClient.trusts(try metadata(issuer: "http://127.0.0.1:18890"), from: local, answeredBy: nil))
    }

    /// A token endpoint answering with a redirect: the form (code verifier,
    /// refresh token) is not sent on to wherever it points.
    @Test func tokenRequestsDoNotFollowRedirects() async throws {
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let transport = MockTransport(headers: { _ in (307, Data(), ["Location": "https://elsewhere.example/token"]) })
        await #expect(throws: OAuthError.invalidResponse) {
            _ = try await OAuthClient(transport: transport).refresh(
                OAuthTokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date()), clientId: "c", metadata: metadata)
        }
        #expect(transport.requests.count == 1)
    }

    @Test func aRejectedRefreshMeansSigningInAgain() async throws {
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let transport = MockTransport { _ in
            (400, Data(#"{"error":"invalid_grant","error_description":"Refresh token expired"}"#.utf8))
        }
        let authenticator = OAuthAuthenticator(
            tokens: OAuthTokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(10)),
            clientId: "swc1.x", metadata: metadata, client: OAuthClient(transport: transport)
        ) { _ in }
        // Not a connection problem to retry: the app has to ask for sign-in.
        await #expect(throws: JMAPError.unauthorized) {
            try await authenticator.authorizationHeader()
        }
    }

    /// A bare 401 from the token endpoint (a proxy, or a server that leaves
    /// out OAuth's JSON) is a dead grant too, not something to retry (#73).
    @Test func aBare401FromTheTokenEndpointMeansSigningInAgain() async throws {
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let transport = MockTransport { _ in (401, Data("Unauthorized".utf8)) }
        let authenticator = OAuthAuthenticator(
            tokens: OAuthTokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(10)),
            clientId: "swc1.x", metadata: metadata, client: OAuthClient(transport: transport)
        ) { _ in }
        await #expect(throws: JMAPError.unauthorized) {
            try await authenticator.authorizationHeader()
        }
    }

    /// The client stops for a dead OAuth grant as for a 401: nothing more
    /// goes to the server, the token endpoint included.
    @Test func aDeadGrantStopsTheClient() async throws {
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let tokenServer = MockTransport { _ in
            (400, Data(#"{"error":"invalid_grant","error_description":"Refresh token expired"}"#.utf8))
        }
        let authenticator = OAuthAuthenticator(
            tokens: OAuthTokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(10)),
            clientId: "swc1.x", metadata: metadata, client: OAuthClient(transport: tokenServer)
        ) { _ in }
        let mail = fixtureServer { _ in Data() }
        let client = JMAPClient(sessionURL: fixtureSessionURL, authenticator: authenticator, transport: mail)
        for _ in 0..<3 {
            await #expect(throws: JMAPError.unauthorized) { try await client.fetchSession() }
        }
        #expect(await client.isRejected)
        #expect(tokenServer.requests.count == 1)
        #expect(mail.requests.isEmpty)
    }
}

final class FlakyKeychain: @unchecked Sendable {
    struct Locked: Error {}
    private let lock = NSLock()
    private var failures: Int
    private var tokens: OAuthTokens?

    init(failures: Int) { self.failures = failures }

    var value: OAuthTokens? { lock.withLock { tokens } }

    func store(_ new: OAuthTokens) throws {
        try lock.withLock {
            if failures > 0 {
                failures -= 1
                throw Locked()
            }
            tokens = new
        }
    }
}

final class StoredTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: OAuthTokens?
    var value: OAuthTokens? { lock.withLock { tokens } }
    func set(_ new: OAuthTokens) { lock.withLock { tokens = new } }
}

@Suite("Mail service")
struct MailServiceTests {
    func service(_ transport: MockTransport) -> MailService {
        MailService(
            client: JMAPClient(
                sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
                transport: transport),
            accountId: "d333333")
    }

    @Test func junkTrainsStalwart() async throws {
        let transport = fixtureServer { sent in
            if sent.methodNames == ["Mailbox/get"] { return try renumbered("mailbox_get.json") }
            return try renumbered("email_set_junk.json")
        }
        let mail = service(transport)
        let junk = try await mail.markJunk(["qaaaaae"], from: "a")
        #expect(junk == "c")
        let update = try #require(transport.requests.compactMap(SentRequest.init).last?.call("Email/set"))
        let patch = try #require(update.arguments["update"]?["qaaaaae"])
        #expect(patch["mailboxIds/a"] == .null)
        #expect(patch["mailboxIds/c"] == .bool(true))
        #expect(patch["keywords/$junk"] == .bool(true))
        #expect(patch["keywords/$notjunk"] == .null)
    }

    @Test func archiveCreatesTheMailboxStalwartLacks() async throws {
        let calls = CallLog()
        let transport = fixtureServer { sent in
            calls.append(sent.methodNames)
            switch sent.methodNames {
            case ["Mailbox/get"]:
                // Before the create: the default five. After: with Archive.
                if calls.count(of: ["Mailbox/set"]) == 0 { return try renumbered("mailbox_get.json") }
                var list = try Fixture.arguments("mailbox_get.json", "Mailbox/get")["list"]?.arrayValue ?? []
                list.append(["id": "h", "name": "Archive", "role": "archive"])
                let json: JSONValue = [
                    "methodResponses": [["Mailbox/get", ["accountId": "d333333", "state": "x", "list": .array(list), "notFound": []], "c0"]],
                    "sessionState": "12a06551",
                ]
                return try JMAPCoding.encoder.encode(json)
            case ["Mailbox/set"]: return try renumbered("mailbox_set_create.json")
            default: return try renumbered("email_set_update.json")
            }
        }
        let archive = try await service(transport).archive(["maaaaad"], from: "a")
        #expect(archive == "h")
        let create = try #require(transport.requests.compactMap(SentRequest.init).first { $0.methodNames == ["Mailbox/set"] })
        #expect(create.call("Mailbox/set")?.arguments["create"]?["archive"]?["role"] == "archive")
    }

    @Test func sendSubmitsAndFilesIntoSent() async throws {
        let transport = fixtureServer { sent in
            if sent.methodNames == ["Mailbox/get"] { return try renumbered("mailbox_get.json") }
            // Pretend the server accepted everything.
            let json: JSONValue = [
                "methodResponses": [
                    [
                        "Email/set",
                        [
                            "accountId": "d333333",
                            "created": ["draft": ["id": "e9", "blobId": "b", "threadId": "t", "size": 1]],
                            "updated": ["e1": nil],
                        ],
                        "c0",
                    ],
                    ["EmailSubmission/set", ["accountId": "d333333", "created": ["send": ["id": "s1"]]], "c1"],
                    ["Email/set", ["accountId": "d333333", "updated": ["e9": nil]], "c1"],
                ],
                "sessionState": "12a06551",
            ]
            return try JMAPCoding.encoder.encode(json)
        }
        let message = OutgoingMessage(
            identityId: "i1", from: EmailAddress(name: "Me", email: "me@example.org"),
            to: [EmailAddress(email: "you@example.org")], subject: "Hi", body: "Hello", replyingTo: "e1")
        try await service(transport).send(message, replacingDraft: "old")

        let requests = transport.requests.compactMap(SentRequest.init)
        let request = try #require(requests.first { $0.call("EmailSubmission/set") != nil })
        #expect(request.methodNames == ["Email/set", "EmailSubmission/set"])
        #expect(request.using.contains(Capability.submission))
        let create = try #require(request.calls.first?.arguments)
        // The old draft goes only once the new message exists.
        #expect(create["destroy"] == nil)
        #expect(create["create"]?["draft"]?["mailboxIds"] == ["d": true])
        #expect(create["create"]?["draft"]?["bodyValues"]?["text"]?["value"] == "Hello")
        let submit = try #require(request.call("EmailSubmission/set")?.arguments)
        #expect(submit["create"]?["send"]?["emailId"] == "#draft")
        #expect(submit["onSuccessUpdateEmail"]?["#send"]?["mailboxIds/e"] == .bool(true))
        #expect(submit["onSuccessUpdateEmail"]?["#send"]?["keywords/$draft"] == .null)
        // The original is marked answered only after the server took the message.
        let followUp = try #require(requests.last)
        #expect(followUp.methodNames == ["Email/set"])
        #expect(followUp.calls.first?.arguments["update"]?["e1"]?["keywords/$answered"] == .bool(true))
        #expect(followUp.calls.first?.arguments["destroy"] == ["old"])
    }

    /// Captured (`capture-fixtures.py sent_lookup`): sent with this
    /// Message-ID, a copy of it left in Drafts, an unrelated draft, and the
    /// sent copy as read back.
    func retryServer() -> MockTransport {
        fixtureServer { sent in
            switch sent.methodNames {
            case ["Mailbox/get"]: return try renumbered("mailbox_get.json")
            case ["Email/query", "Email/get"]: return try renumbered("email_sent_lookup.json")
            case ["Email/get"]: return try renumbered("email_sent_copy.json")
            default:
                let json: JSONValue = [
                    "methodResponses": [["Email/set", ["accountId": "d333333"], "c0"]], "sessionState": "12a06551",
                ]
                return try JMAPCoding.encoder.encode(json)
            }
        }
    }

    /// The message as the capture sent it.
    func retried() -> OutgoingMessage {
        var message = OutgoingMessage(
            identityId: "i1", from: EmailAddress(email: "lin@keel.test"), to: [EmailAddress(email: "lin@keel.test")],
            cc: [EmailAddress(name: "Alice Chen", email: "alice@example.org")], subject: "重试", body: "第一行\n第二行",
            replyingTo: "e1")
        message.messageId = "retry-1@keel.test"
        return message
    }

    @Test func aRetryFindsTheMessageAlreadySent() async throws {
        let transport = retryServer()
        let outcome = try await service(transport).send(retried(), replacingDraft: "old", mayHaveSent: true)
        #expect(outcome == .alreadySent(asWritten: true))
        let requests = transport.requests.compactMap(SentRequest.init)
        #expect(!requests.contains { $0.call("EmailSubmission/set") != nil })
        let followUp = try #require(requests.first { $0.call("Email/set") != nil })
        #expect(followUp.calls.first?.arguments["update"]?["e1"]?["keywords/$answered"] == .bool(true))
        #expect(followUp.calls.first?.arguments["destroy"] == ["old", "eaaaaab"])
    }

    @Test func aRetryTellsWhenTheChangesDidNotGoOut() async throws {
        var changed = retried()
        changed.body += "\n补一句"
        let outcome = try await service(retryServer()).send(changed, replacingDraft: nil, mayHaveSent: true)
        #expect(outcome == .alreadySent(asWritten: false))
        var moreRecipients = retried()
        moreRecipients.to.append(EmailAddress(email: "bob@example.net"))
        let again = try await service(retryServer()).send(moreRecipients, replacingDraft: nil, mayHaveSent: true)
        #expect(again == .alreadySent(asWritten: false))
        var blindCopy = retried()
        blindCopy.bcc = [EmailAddress(email: "bob@example.net")]
        let hidden = try await service(retryServer()).send(blindCopy, replacingDraft: nil, mayHaveSent: true)
        #expect(hidden == .alreadySent(asWritten: false))
        var otherSender = retried()
        otherSender.from = EmailAddress(email: "hidden.k3x9@keel.test")
        let other = try await service(retryServer()).send(otherSender, replacingDraft: nil, mayHaveSent: true)
        #expect(other == .alreadySent(asWritten: false))
    }

    /// The draft holding changes that did not go out stays on the server;
    /// the older copy of what did go out is dropped.
    @Test func changesThatDidNotGoOutKeepTheirDraft() async throws {
        var changed = retried()
        changed.body += "\n补一句"
        let transport = retryServer()
        let outcome = try await service(transport).send(changed, replacingDraft: "old", mayHaveSent: true)
        #expect(outcome == .alreadySent(asWritten: false))
        let requests = transport.requests.compactMap(SentRequest.init)
        let followUp = try #require(requests.first { $0.call("Email/set") != nil })
        #expect(followUp.calls.first?.arguments["destroy"] == ["eaaaaab"])

        // Resumed from that very copy (same Message-ID): it holds the
        // changes, so nothing is dropped; the original is still marked.
        let again = retryServer()
        let resumed = try await service(again).send(changed, replacingDraft: "eaaaaab", mayHaveSent: true)
        #expect(resumed == .alreadySent(asWritten: false))
        let tidy = try #require(again.requests.compactMap(SentRequest.init).first { $0.call("Email/set") != nil })
        #expect(tidy.calls.first?.arguments["destroy"] == nil)
        #expect(tidy.calls.first?.arguments["update"]?["e1"]?["keywords/$answered"] == .bool(true))
    }

    /// The server folds the subject's spaces; a retry is still the same message.
    @Test func aRetryIgnoresSpacesTheServerFolded() async throws {
        var spaced = retried()
        spaced.subject = " 重试  "
        let outcome = try await service(retryServer()).send(spaced, replacingDraft: nil, mayHaveSent: true)
        #expect(outcome == .alreadySent(asWritten: true))
    }

    @Test func aCacheFromBeforeHiddenAddressesStillLoads() throws {
        let old = Data(#"{"mailboxes":[],"pages":{},"savedAt":"2026-12-01T00:00:00Z"}"#.utf8)
        let snapshot = try JMAPCoding.decoder.decode(MailSnapshot.self, from: old)
        #expect(snapshot.hiddenAddresses.isEmpty)
        #expect(snapshot.features == .none)
        #expect(!snapshot.needsManagementGrant)
    }

    @Test func theCacheKeepsWhatTheServerAllows() throws {
        let saved = MailSnapshot(features: ServerFeatures(vacation: true, management: true), needsManagementGrant: true)
        let data = try JMAPCoding.encoder.encode(saved)
        let loaded = try JMAPCoding.decoder.decode(MailSnapshot.self, from: data)
        #expect(loaded.features.management)
        #expect(loaded.features.vacation)
        #expect(loaded.needsManagementGrant)
    }

    @Test func aResumedDraftKeepsItsMessageId() {
        var draft = Email(
            id: "d1", threadId: "t", mailboxIds: ["d": true], receivedAt: Date(),
            from: [EmailAddress(email: "lin@keel.test")], subject: "x")
        draft.messageId = ["retry-1@keel.test"]
        #expect(ReplyComposer.resume(draft, identities: []).messageId == "retry-1@keel.test")
    }

    @Test func theMessageIdTravelsWithTheMessage() {
        var message = OutgoingMessage(from: EmailAddress(email: "me@example.org"))
        message.messageId = OutgoingMessage.newMessageId(from: message.from)
        #expect(message.messageId?.hasSuffix("@example.org") == true)
        let draft = MailService.draftObject(message, mailboxId: "d")
        #expect(draft["messageId"] == .strings([message.messageId!]))
    }

    @Test func onlyAnswerlessFailuresMayHaveSent() {
        #expect(MailService.mayHaveSent(after: JMAPError.transport("服务器没有响应")))
        #expect(MailService.mayHaveSent(after: JMAPError.http(status: 502, problem: nil)))
        #expect(!MailService.mayHaveSent(after: JMAPError.http(status: 400, problem: nil)))
        #expect(!MailService.mayHaveSent(after: JMAPError.unauthorized))
        #expect(!MailService.mayHaveSent(after: MailError.noIdentity))
        // Refused by the server: not sent. No readable answer to the
        // submission: maybe sent, so the next try looks first (#73).
        #expect(!MailService.mayHaveSent(after: MailError.notSubmitted(reason: "x", draftId: "d")))
        #expect(MailService.mayHaveSent(after: MailError.notSubmitted(reason: "x", draftId: "d", unconfirmed: true)))
    }

    @Test func failedSubmissionKeepsTheDraftAndLeavesTheOriginalAlone() async throws {
        let transport = fixtureServer { sent in
            if sent.methodNames == ["Mailbox/get"] { return try renumbered("mailbox_get.json") }
            let json: JSONValue = [
                "methodResponses": [
                    [
                        "Email/set",
                        [
                            "accountId": "d333333",
                            "created": ["draft": ["id": "e9", "blobId": "b", "threadId": "t", "size": 1]],
                        ],
                        "c0",
                    ],
                    [
                        "EmailSubmission/set",
                        [
                            "accountId": "d333333",
                            "notCreated": ["send": ["type": "forbiddenToSend", "description": "Not allowed to send"]],
                        ],
                        "c1",
                    ],
                ],
                "sessionState": "12a06551",
            ]
            return try JMAPCoding.encoder.encode(json)
        }
        let mail = service(transport)
        let message = OutgoingMessage(
            identityId: "i1", from: EmailAddress(email: "me@example.org"),
            to: [EmailAddress(email: "you@example.org")], subject: "Hi", body: "Hello", replyingTo: "e1")
        await #expect(throws: MailError.notSubmitted(reason: "Not allowed to send", draftId: "e9")) {
            try await mail.send(message, replacingDraft: "old")
        }
        let requests = transport.requests.compactMap(SentRequest.init)
        #expect(!requests.contains { request in request.calls.contains { $0.arguments["update"] != nil } })
        // e9 now holds the text, so the version it replaces goes.
        #expect(requests.last?.calls.first?.arguments["destroy"] == ["old"])
    }

    @Test func replacesADraftOnlyOnceTheNewOneExists() async throws {
        let message = OutgoingMessage(from: EmailAddress(email: "me@example.org"), subject: "Draft", body: "v2")
        // Refused (over quota): the old version must stay.
        let refused = fixtureServer { sent in
            if sent.methodNames == ["Mailbox/get"] { return try renumbered("mailbox_get.json") }
            let json: JSONValue = [
                "methodResponses": [
                    ["Email/set", ["accountId": "d333333", "notCreated": ["draft": ["type": "overQuota"]]], "c0"]
                ],
                "sessionState": "12a06551",
            ]
            return try JMAPCoding.encoder.encode(json)
        }
        await #expect(throws: MailError.rejected(SetError(type: "overQuota"))) {
            try await service(refused).saveDraft(message, replacing: "old")
        }
        let refusedSets = refused.requests.compactMap(SentRequest.init).compactMap { $0.call("Email/set") }
        #expect(refusedSets.count == 1)
        #expect(refusedSets.first?.arguments["destroy"] == nil)

        // Accepted: then, and only then, the old version goes.
        let accepted = fixtureServer { sent in
            if sent.methodNames == ["Mailbox/get"] { return try renumbered("mailbox_get.json") }
            let json: JSONValue = [
                "methodResponses": [
                    [
                        "Email/set",
                        [
                            "accountId": "d333333",
                            "created": ["draft": ["id": "e9", "blobId": "b", "threadId": "t", "size": 1]],
                            "destroyed": ["old"],
                        ],
                        "c0",
                    ]
                ],
                "sessionState": "12a06551",
            ]
            return try JMAPCoding.encoder.encode(json)
        }
        #expect(try await service(accepted).saveDraft(message, replacing: "old") == "e9")
        let sets = accepted.requests.compactMap(SentRequest.init).compactMap { $0.call("Email/set") }
        #expect(sets.count == 2)
        #expect(sets.first?.arguments["destroy"] == nil)
        #expect(sets.last?.arguments["destroy"] == ["old"])

        // Saved, but the old one could not be removed: handed back to try
        // again, not forgotten with two copies in Drafts.
        let stuck = fixtureServer { sent in
            if sent.methodNames == ["Mailbox/get"] { return try renumbered("mailbox_get.json") }
            let destroying = sent.call("Email/set")?.arguments["destroy"] != nil
            let json: JSONValue =
                destroying
                ? [
                    "methodResponses": [
                        ["Email/set", ["accountId": "d333333", "notDestroyed": ["old": ["type": "forbidden"]]], "c0"]
                    ],
                    "sessionState": "12a06551",
                ]
                : [
                    "methodResponses": [
                        [
                            "Email/set",
                            [
                                "accountId": "d333333",
                                "created": ["draft": ["id": "e9", "blobId": "b", "threadId": "t", "size": 1]],
                            ],
                            "c0",
                        ]
                    ],
                    "sessionState": "12a06551",
                ]
            return try JMAPCoding.encoder.encode(json)
        }
        let saved = try await service(stuck).saveDraftReportingLeftover(message, replacing: "old")
        #expect(saved.id == "e9")
        #expect(saved.leftover == "old")
    }

    /// Mail already gone is fine to delete or change; another refusal in the
    /// same answer is still reported, wherever it comes in the list (#73).
    @Test func aRefusalAmongGoneOnesIsNotSwallowed() async throws {
        let server = fixtureServer { sent in
            if sent.methodNames == ["Mailbox/get"] { return try renumbered("mailbox_get.json") }
            let json: JSONValue = [
                "methodResponses": [
                    [
                        "Email/set",
                        [
                            "accountId": "d333333",
                            "notDestroyed": [
                                "a": ["type": "notFound"], "b": ["type": "notFound"], "c": ["type": "forbidden"],
                            ],
                        ],
                        "c0",
                    ]
                ],
                "sessionState": "12a06551",
            ]
            return try JMAPCoding.encoder.encode(json)
        }
        await #expect(throws: MailError.self) { try await service(server).destroy(["a", "b", "c"]) }
    }

    @Test func opensDraftsWithTheWholeBody() async throws {
        let transport = fixtureServer { _ in try renumbered("email_get_body.json") }
        let mail = service(transport)
        _ = try await mail.email("eaaaaab")
        _ = try await mail.email("eaaaaab", completeBodies: true)
        let gets = transport.requests.compactMap(SentRequest.init).compactMap { $0.call("Email/get") }
        #expect(gets.first?.arguments["maxBodyValueBytes"] == .int(1_000_000))
        #expect(gets.last?.arguments["maxBodyValueBytes"] == nil)
        #expect(gets.last?.arguments["fetchTextBodyValues"] == .bool(true))
    }

    @Test func searchesFromAPosition() async throws {
        let transport = fixtureServer { _ in try renumbered("email_query_list.json") }
        _ = try await service(transport).search("发布", in: nil, position: 50)
        let query = try #require(transport.requests.compactMap(SentRequest.init).last?.call("Email/query"))
        #expect(query.arguments["position"] == .int(50))
        #expect(query.arguments["filter"]?["text"] == "发布")
        #expect(query.arguments["filter"]?["inMailbox"] == nil)
    }

    @Test func splitsLargeChangesToTheServerLimit() async throws {
        let transport = fixtureServer { sent in
            let json: JSONValue = [
                "methodResponses": [["Email/set", ["accountId": "d333333", "newState": "s1"], "c0"]],
                "sessionState": "12a06551",
            ]
            return try JMAPCoding.encoder.encode(json)
        }
        let ids = (0..<501).map { "e\($0)" }
        try await service(transport).setKeyword(Keyword.seen, to: true, on: ids)
        let sets = transport.requests.compactMap(SentRequest.init).compactMap { $0.call("Email/set") }
        #expect(sets.map { $0.arguments["update"]?.objectValue?.count ?? 0 } == [500, 1])
    }

    @Test func fetchesLongThreadsInBatches() async throws {
        let ids = (0..<501).map { "e\($0)" }
        let transport = fixtureServer { sent in
            if sent.methodNames == ["Thread/get", "Email/get"] {
                let json: JSONValue = [
                    "methodResponses": [
                        [
                            "Thread/get",
                            ["accountId": "d333333", "state": "s", "list": [["id": "t1", "emailIds": .strings(ids)]]],
                            "c0",
                        ],
                        ["error", ["type": "requestTooLarge"], "c1"],
                    ],
                    "sessionState": "12a06551",
                ]
                return try JMAPCoding.encoder.encode(json)
            }
            // The batches: each Email/get gets back the emails it asked for.
            let responses: [JSONValue] = sent.calls.map { call in
                let list: [JSONValue] = (call.arguments["ids"]?.arrayValue ?? []).map { id in
                    ["id": id, "threadId": "t1", "mailboxIds": ["a": true], "receivedAt": "2026-12-10T09:00:00Z"]
                }
                return [.string(call.name), ["accountId": "d333333", "state": "s", "list": .array(list)], .string(call.id)]
            }
            let json: JSONValue = ["methodResponses": .array(responses), "sessionState": "12a06551"]
            return try JMAPCoding.encoder.encode(json)
        }
        let emails = try await service(transport).thread("t1")
        #expect(emails.count == 501)
        let batch = try #require(transport.requests.compactMap(SentRequest.init).last)
        #expect(batch.methodNames == ["Email/get", "Email/get"])
        #expect(batch.calls.map { $0.arguments["ids"]?.arrayValue?.count ?? 0 } == [500, 1])
    }

    @Test func listsAMailboxByThread() async throws {
        let transport = fixtureServer { _ in try renumbered("email_query_list.json") }
        let page = try await service(transport).emails(in: "a")
        #expect(page.emails.map(\.id) == ["qaaaaae", "maaaaad", "eaaaaac"])
        #expect(page.threadCounts["b"] == 2)
        #expect(page.total == 3)
        #expect(!page.hasMore)
        let query = try #require(transport.requests.compactMap(SentRequest.init).last?.call("Email/query"))
        #expect(query.arguments["collapseThreads"] == .bool(true))
        #expect(query.arguments["limit"] == .int(50))
    }

    @Test func wrongPasswordIsNotRetried() async throws {
        let transport = MockTransport { _ in (401, try Fixture.data("problem_unauthorized.json")) }
        let mail = service(transport)
        await #expect(throws: JMAPError.unauthorized) {
            try await mail.fetchMailboxes()
        }
        #expect(transport.requests.count == 1)
    }
}

final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    func append(_ names: [String]) { lock.withLock { calls.append(names) } }
    func count(of names: [String]) -> Int { lock.withLock { calls.filter { $0 == names }.count } }
}

@Suite("Drafts on the device")
struct DraftOutboxTests {
    @Test func keepsDraftsUntilCleared() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = UUID()
        let outbox = DraftOutbox(directory: directory, accountId: account)
        #expect(outbox.load().isEmpty)
        let message = OutgoingMessage(
            from: EmailAddress(email: "me@example.org"), to: [EmailAddress(email: "you@example.org")],
            subject: "离线写的", body: "正文",
            attachments: [EmailBodyPart(blobId: "b1", size: 3, name: "a.pdf", type: "application/pdf")])
        let draft = PendingDraft(message: message, replacing: "old")
        try outbox.save([draft])
        // The app started again: a new outbox finds it.
        let reloaded = DraftOutbox(directory: directory, accountId: account).load()
        #expect(reloaded.map(\.id) == [draft.id])
        #expect(reloaded.first?.message == message)
        #expect(reloaded.first?.replacing == "old")
        try outbox.save([])
        #expect(outbox.load().isEmpty)
    }

    /// A file it can't read or make sense of is never written over with a
    /// shorter list (#73).
    @Test func neverWritesOverDraftsItCouldNotRead() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = UUID()
        let message = OutgoingMessage(from: EmailAddress(email: "me@example.org"), subject: "第一封")
        let first = PendingDraft(message: message, replacing: nil)
        try DraftOutbox(directory: directory, accountId: account).save([first])
        let file = directory.appending(path: "drafts-\(account.uuidString).json")

        // Not readable for now: nothing is written, and once it is, the
        // earlier draft stays beside the new one.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        let locked = DraftOutbox(directory: directory, accountId: account)
        #expect(locked.load().isEmpty)
        let second = PendingDraft(message: OutgoingMessage(from: message.from, subject: "第二封"), replacing: nil)
        #expect(throws: (any Error).self) { try locked.save([second]) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let written = try locked.save([second])
        #expect(Set(written.map(\.id)) == [first.id, second.id])
        #expect(Set(locked.load().map(\.id)) == [first.id, second.id])

        // Damaged: put aside, then a fresh list.
        try Data("not json".utf8).write(to: file)
        let damaged = DraftOutbox(directory: directory, accountId: account)
        #expect(damaged.load().isEmpty)
        let aside = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains("damaged") }
        #expect(aside.count == 1)
        // Signing out takes the damaged copy as well.
        damaged.clear()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func readsMessagesSavedWithFewerFields() throws {
        let json = #"{"from":{"email":"me@example.org"},"subject":"旧版本"}"#
        let message = try JMAPCoding.decoder.decode(OutgoingMessage.self, from: Data(json.utf8))
        #expect(message.subject == "旧版本")
        #expect(message.to.isEmpty)
        #expect(message.attachments.isEmpty)
    }
}

@Suite("Accounts")
struct AccountTests {
    private func config(_ session: String, _ name: String, auth: AuthMethod = .password) -> AccountConfig {
        let url = URL(string: session)!
        return AccountConfig(
            email: "\(name)@example.org", username: name, displayName: name, baseURL: url,
            sessionURL: url.appending(path: "jmap/session"), auth: auth, serverImplementation: nil)
    }

    @Test func recognisesTheSameAccountSignedInAgain() {
        let first = config("https://mail.example.org", "lin")
        #expect(first.isSameAccount(as: config("https://MAIL.example.org", "Lin")))
        // Another way of signing in is still the same account.
        let oauth = OAuthMetadataSnapshot(
            OAuthMetadata(
                issuer: "https://mail.example.org", authorizationEndpoint: URL(string: "https://mail.example.org/login")!,
                tokenEndpoint: URL(string: "https://mail.example.org/auth/token")!, registrationEndpoint: nil,
                revocationEndpoint: nil, deviceAuthorizationEndpoint: nil, codeChallengeMethodsSupported: ["S256"],
                scopesSupported: nil, authorizationResponseIssParameterSupported: true))
        #expect(first.isSameAccount(as: config("https://mail.example.org", "lin", auth: .oauth(clientId: "c", metadata: oauth))))
        #expect(!first.isSameAccount(as: config("https://mail.example.org", "wang")))
        #expect(!first.isSameAccount(as: config("https://mail.example.org:8443", "lin")))
        #expect(!first.isSameAccount(as: config("https://mail.example.net", "lin")))
    }

    @Test func keepsSeveralAccountsInOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AccountStore(directory: directory, secrets: InMemorySecretStore())
        let lin = config("https://mail.example.org", "lin")
        let wang = config("https://mail.example.net", "wang")
        try store.save(lin, credential: .password("a"))
        try store.save(wang, credential: .password("b"))
        #expect(store.accounts().map(\.id) == [lin.id, wang.id])
        try store.remove(lin.id)
        #expect(store.accounts().map(\.id) == [wang.id])
        #expect(try store.credential(for: lin.id) == nil)
        #expect(try store.credential(for: wang.id) == .password("b"))
    }
}

@Suite("Server settings")
struct ServerSettingsTests {
    /// The rules in `mail_rules.json`, as Stalwart 1.2.4 returns them from
    /// `x:MailRule/get` (captured by `scripts/capture-fixtures.py`).
    private func rules() throws -> [String: MailRule] {
        let arguments = try Fixture.arguments("mail_rules.json", "x:MailRule/get")
        let list = try arguments.decode(GetResponse<MailRule>.self).list
        return Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0) })
    }

    @Test func readsASimpleRule() throws {
        let billing = try #require(try rules()["账单进归档"])
        let form = try #require(SimpleRule(billing))
        let archive = try #require(billing.actions["moveTo"]?.objectValue?.keys.first)
        #expect(form == SimpleRule(name: "账单进归档", field: .from, match: .contains, value: "billing@example.net", moveTo: archive, markRead: true))
        #expect(form.isComplete)
        // Written back, it is the same rule.
        let again = form.rule(existing: billing, position: 5)
        #expect(again.id == billing.id)
        #expect(again.position == billing.position)
        #expect(again.conditions == billing.conditions)
        #expect(again.actions == billing.actions)
    }

    @Test func leavesRulesItCannotShowAlone() throws {
        let rules = try rules()
        #expect(rules.count == 4)
        // A forward, a second test, a keyword other than read.
        for name in ["账单转给会计", "带附件的账单", "账单标为重要"] {
            let rule = try #require(rules[name])
            #expect(SimpleRule(rule) == nil, "\(name)")
        }
    }

    @Test func needsSomethingToTestAndToDo() {
        #expect(!SimpleRule(value: "x").isComplete)
        #expect(!SimpleRule(value: " ", flag: true).isComplete)
        #expect(SimpleRule(value: "x", flag: true).isComplete)
    }

    @Test func clearsVacationFieldsExplicitly() {
        let patch = VacationResponse(isEnabled: true, subject: "休假中").patch
        #expect(patch["isEnabled"] == true)
        #expect(patch["subject"] == "休假中")
        #expect(patch["toDate"] == .null)
        #expect(patch["textBody"] == .null)
    }
}

@Suite("Mail filters")
struct MailFilterTests {
    @Test func buildsJMAPQueryFiltersAndMatchesRows() {
        let unread = Email(id: "e1", threadId: "t1", mailboxIds: ["in": true], keywords: [:], receivedAt: Date())
        let flaggedWithFile = Email(
            id: "e2", threadId: "t2", mailboxIds: ["in": true],
            keywords: [Keyword.seen: true, Keyword.flagged: true],
            receivedAt: Date(), hasAttachment: true)

        #expect(MailFilter.all.jmapFilter(in: "in") == ["inMailbox": "in"])
        #expect(MailFilter.unread.jmapFilter(in: "in") == ["inMailbox": "in", "notKeyword": "$seen"])
        #expect(MailFilter.flagged.jmapFilter(in: "in") == ["inMailbox": "in", "hasKeyword": "$flagged"])
        #expect(MailFilter.attachments.jmapFilter(in: "in") == ["inMailbox": "in", "hasAttachment": true])

        #expect(MailFilter.all.matches(unread) && MailFilter.all.matches(flaggedWithFile))
        #expect(MailFilter.unread.matches(unread) && !MailFilter.unread.matches(flaggedWithFile))
        #expect(!MailFilter.flagged.matches(unread) && MailFilter.flagged.matches(flaggedWithFile))
        #expect(!MailFilter.attachments.matches(unread) && MailFilter.attachments.matches(flaggedWithFile))
    }
}

@Suite("Temporary addresses")
struct TempMailTests {
    @Test func prefixesAreWhatStalwartTakes() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let prefix = TempMail.randomPrefix(using: &generator)
            #expect(prefix.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") })
            #expect(prefix.contains("_") && prefix.count <= 16)
        }
    }

    @Test func findsTheAddressAmongRecipients() {
        let email = Email(
            id: "e", threadId: "t", mailboxIds: [:], receivedAt: Date(),
            to: [EmailAddress(email: "me@keel.test")],
            cc: [EmailAddress(name: "临时", email: "Calm_Otter27.A7T@keel.test")])
        #expect(TempMail.isAddressed(email, to: "calm_otter27.a7t@keel.test"))
        #expect(!TempMail.isAddressed(email, to: "other@keel.test"))
    }

    @Test(arguments: [
        ("您的验证码为482913，5分钟内有效", nil, "482913"),
        ("[GitHub] Please verify your device", "Verification code: 482913 If you did not try to sign in", "482913"),
        ("G-482913 is your Google verification code", nil, "482913"),
        ("Your code is 123 456", nil, "123456"),
        ("Sign in to Slack", "Your confirmation code is K7M2QX. Enter it in your browser", "K7M2QX"),
        ("認証コード", "あなたの認証コードは 5839 です。", "5839"),
        ("Welcome to Notion", "Here is your login code: 9921-3345", "99213345"),
        ("Verify your email", "Click the link below to verify your email address. Code 004512", "004512"),
        ("Your verification code is 2026", nil, "2026"),
        ("Sign in", "Your code is:\n123 456\n\nThanks", "123456"),
        ("登录", "验证码：\nK7M2QX", "K7M2QX"),
        ("验证码：2000", nil, "2000"),
    ] as [(String, String?, String)])
    func findsTheCode(subject: String, text: String?, code: String) {
        #expect(VerificationCode.find(subject: subject, text: text) == code)
    }

    @Test func onlyKeelsExpiringAddressesAreTemporary() {
        let ours = MaskedEmail(id: "a", email: "a@x", description: TempMail.marker, expiresAt: Date())
        let elsewhere = MaskedEmail(id: "b", email: "b@x", description: "活动报名", expiresAt: Date())
        let lasting = MaskedEmail(id: "c", email: "c@x", description: TempMail.marker)
        #expect(TempMail.isOurs(ours))
        #expect(!TempMail.isOurs(elsewhere))
        #expect(!TempMail.isOurs(lasting))
    }

    /// Line breaks written either way read the same, as in the Node
    /// service; and a code only the HTML part has is found (#73).
    @Test func readsCRLFAsLFAndLooksInTheHTML() {
        for text in ["Your code is:\n\nSee below\n\n482913", "验证码\n123456\n\n订单 2048", "Code\n\n\nK7M2QX"] {
            let crlf = text.replacingOccurrences(of: "\n", with: "\r\n")
            #expect(VerificationCode.find(subject: nil, text: crlf) == VerificationCode.find(subject: nil, text: text))
        }
        var email = Email(id: "e", threadId: "t", mailboxIds: [:], receivedAt: Date())
        email.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        email.htmlBody = [EmailBodyPart(partId: "2", type: "text/html")]
        email.bodyValues = [
            "1": EmailBodyValue(value: "Open this mail in HTML to see it."),
            "2": EmailBodyValue(value: "<p>Your sign-in code is <b>K7M2QX</b></p>"),
        ]
        #expect(VerificationCode.find(subject: "Welcome", text: ReplyComposer.plainText(of: email)) == nil)
        #expect(VerificationCode.find(subject: "Welcome", text: ReplyComposer.htmlText(of: email)) == "K7M2QX")
    }

    @Test func leavesOtherMailAlone() {
        #expect(VerificationCode.find(subject: "Keel 周报 · 第 12 期", text: "这周发生了三件事：推送更省电、草稿不丢") == nil)
        #expect(VerificationCode.find(subject: "你的 12 月账单", text: "你好，本月共消费 1280 元") == nil)
        #expect(VerificationCode.find(subject: "Your 2026 verification code", text: nil) == nil)
    }
}

@Suite("Moving rows")
struct MovingRowTests {
    private func row(_ id: String, thread: String) -> Email {
        Email(id: id, threadId: thread, mailboxIds: ["in": true], keywords: [:], receivedAt: Date())
    }

    private func page(_ rows: [Email]) -> EmailPage {
        EmailPage(emails: rows, threadCounts: [:], position: 0, total: rows.count, queryState: nil)
    }

    /// A read under way when a row is archived does not bring it back; the
    /// first read started after the server has the move shows what it has.
    @Test func aReadUnderWayDoesNotBringAMovedRowBack() {
        var holds = RowHolds()
        let early = holds.beginRead()
        holds.hold("t1", in: "in")
        let during = holds.beginRead()
        holds.settle("t1", in: "in")
        let rows = page([row("e1", thread: "t1"), row("e2", thread: "t2")])
        #expect(holds.finish(rows, in: "in", read: early).emails.map(\.id) == ["e2"])
        #expect(holds.finish(rows, in: "in", read: during).emails.map(\.id) == ["e2"])
        #expect(holds.finish(rows, in: "in", read: during).total == 1)
        let after = holds.beginRead()
        #expect(holds.finish(rows, in: "in", read: after).emails.map(\.id) == ["e1", "e2"])
        // Other mailboxes are not affected.
        #expect(holds.finish(rows, in: "archive", read: early).emails.count == 2)
    }

    /// A filter's read beside the list's own does not end the hold the
    /// list's older read still needs.
    @Test func aFilterReadLeavesTheHoldsAlone() {
        var holds = RowHolds()
        let listRead = holds.beginRead()
        holds.hold("t1", in: "in")
        holds.settle("t1", in: "in")
        let filterRead = holds.beginRead()
        let rows = page([row("e1", thread: "t1")])
        #expect(holds.filter(rows, in: "in", read: filterRead).emails.count == 1)
        #expect(holds.finish(rows, in: "in", read: listRead).emails.isEmpty)
    }

    /// And the other way round: the list's read does not end the hold an
    /// older filter read still under way needs.
    @Test func aListReadLeavesAHoldAnOlderReadNeeds() {
        var holds = RowHolds()
        let filterRead = holds.beginRead()
        holds.hold("t1", in: "in")
        holds.settle("t1", in: "in")
        let listRead = holds.beginRead()
        let rows = page([row("e1", thread: "t1")])
        #expect(holds.finish(rows, in: "in", read: listRead).emails.count == 1)
        holds.endRead(listRead)
        #expect(holds.filter(rows, in: "in", read: filterRead).emails.isEmpty)
        holds.endRead(filterRead)
        // Once nothing older is under way, a newer read ends it.
        let later = holds.beginRead()
        _ = holds.finish(rows, in: "in", read: later)
        #expect(!holds.isHeld("t1", in: "in", read: filterRead))
    }

    @Test func aMoveStillUnderWayHoldsEveryRead() {
        var holds = RowHolds()
        holds.hold("t1", in: "in")
        let read = holds.beginRead()
        #expect(holds.isHeld("t1", in: "in", read: read))
        holds.release("t1", in: "in")
        #expect(!holds.isHeld("t1", in: "in", read: read))
    }

    /// Undoing "mark as junk" puts `$junk` and `$notjunk` back as they were.
    @Test func undoingJunkPutsItsKeywordsBack() {
        var before = row("e1", thread: "t1")
        before.keywords = ["$notjunk": true, "$seen": true]
        let patch = MailService.undoPatch(before, from: "junk", to: "in", keywords: [Keyword.junk, Keyword.notJunk])
        #expect(patch["mailboxIds/junk"] == .null)
        #expect(patch["mailboxIds/in"] == .bool(true))
        #expect(patch["keywords/$junk"] == .null)
        #expect(patch["keywords/$notjunk"] == .bool(true))
        #expect(patch["keywords/$seen"] == nil)
        // In the junk folder before as well: it stays there.
        var both = before
        both.mailboxIds = ["in": true, "junk": true]
        let kept = MailService.undoPatch(both, from: "junk", to: "in", keywords: [])
        #expect(kept == ["mailboxIds/in": .bool(true)])
        // A plain move changes no keywords.
        #expect(MailService.undoPatch(before, from: "archive", to: "in", keywords: []).keys.allSatisfy {
            $0.hasPrefix("mailboxIds")
        })
    }

    /// A move starts from the list while the thread has mail there; from
    /// out-of-date data (a reader left open, temporary mail, a search) it
    /// starts where the email is now, instead of quietly moving nothing.
    @Test func aMoveStartsWhereTheMailReallyIs() {
        func mail(_ id: String, in boxes: [String]) -> Email {
            Email(
                id: id, threadId: "t1", mailboxIds: Dictionary(uniqueKeysWithValues: boxes.map { ($0, true) }),
                keywords: [:], receivedAt: Date())
        }
        let thread = [mail("e1", in: ["temp"]), mail("e2", in: ["sent"])]
        // Listed right: that list.
        #expect(MailService.moveSource(listed: "temp", row: "e1", thread: thread, destination: "archive") == "temp")
        // Listed as the inbox, but filed away meanwhile.
        #expect(MailService.moveSource(listed: "in", row: "e1", thread: thread, destination: "archive") == "temp")
        // Already archived: nothing to do.
        let archived = [mail("e1", in: ["archive"])]
        #expect(MailService.moveSource(listed: "in", row: "e1", thread: archived, destination: "archive") == nil)
        // Gone from the server: nothing, and never another email of the thread.
        #expect(MailService.moveSource(listed: "in", row: "e9", thread: thread, destination: "trash") == nil)
        // In Sent and elsewhere: not Sent.
        let both = [mail("e1", in: ["sent", "work"])]
        #expect(
            MailService.moveSource(listed: "in", row: "e1", thread: both, destination: "trash", avoiding: ["sent"])
                == "work")
        // Only in Sent: Sent it is.
        #expect(
            MailService.moveSource(listed: "in", row: "e2", thread: thread, destination: "trash", avoiding: ["sent"])
                == "sent")
    }
}

extension AccountTests {
    /// Refreshes keep reaching the keychain, however many there are; a grant
    /// from signing in again, or signing out, is not overwritten by an old
    /// authenticator's refresh.
    @Test func refreshedTokensReachTheKeychainUntilAnotherGrantReplacesThem() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AccountStore(directory: directory, secrets: InMemorySecretStore())
        let metadata = try JSONDecoder().decode(OAuthMetadata.self, from: Fixture.data("oauth_metadata.json"))
        let account = config(
            "https://mail.example.org", "lin", auth: .oauth(clientId: "swc1.x", metadata: OAuthMetadataSnapshot(metadata)))
        // A fraction of a second, as a fresh token's expiry has.
        let first = OAuthTokens(accessToken: "a0", refreshToken: "r0", expiresAt: Date().addingTimeInterval(3000.5))
        try store.save(account, credential: .oauth(first))
        let counter = TokenCounter()
        let transport = MockTransport { _ in
            let n = counter.next()
            return (200, Data(#"{"access_token":"a\#(n)","refresh_token":"r\#(n)","expires_in":3600}"#.utf8))
        }
        let authenticator = try store.authenticator(for: account, oauth: OAuthClient(transport: transport))
        func refreshToken() throws -> String? {
            guard case .oauth(let tokens)? = try store.credential(for: account.id) else { return nil }
            return tokens.refreshToken
        }

        #expect(try await authenticator.recoverFromUnauthorized(rejected: "Bearer a0"))
        #expect(try refreshToken() == "r1")
        #expect(try await authenticator.recoverFromUnauthorized(rejected: "Bearer a1"))
        #expect(try refreshToken() == "r2")

        // Signed in again: the new grant stays.
        let again = OAuthTokens(accessToken: "b0", refreshToken: "s0", expiresAt: Date().addingTimeInterval(3000))
        try store.save(account, credential: .oauth(again))
        #expect(try await authenticator.recoverFromUnauthorized(rejected: "Bearer a2"))
        #expect(try refreshToken() == "s0")

        // Signed out: nothing comes back.
        try store.remove(account.id)
        _ = try? await authenticator.recoverFromUnauthorized(rejected: "Bearer a3")
        #expect(try store.credential(for: account.id) == nil)
    }
}

private final class TokenCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@Suite("Widget")
struct WidgetSnapshotTests {
    private func listing() throws -> [Email] {
        try Fixture.response("email_query_list.json")
            .get(MethodCall<GetResponse<Email>>(name: "Email/get", id: "g")).list
    }

    @Test func takesTheInboxAndItsNewestMail() throws {
        let emails = try listing()
        let id = UUID()
        let page = EmailPage(emails: emails, threadCounts: [:], position: 0, total: emails.count, queryState: nil)
        let inbox = Mailbox(id: "i", name: "Inbox", role: "inbox", unreadEmails: 4)
        let snapshot = WidgetSnapshot(accountId: id, accountEmail: "lin@keel.test", inbox: inbox, page: page)
        #expect(snapshot.isSignedIn)
        #expect(snapshot.unread == 4)
        #expect(snapshot.messages.map(\.id) == emails.map(\.id))
        let invoice = try #require(snapshot.messages.first)
        #expect(invoice.sender == "Billing")
        #expect(invoice.subject == "Invoice for December")
        #expect(invoice.isUnread && invoice.isFlagged && invoice.hasAttachment)
    }

    @Test func keepsAtMostWhatTheLargestWidgetShows() throws {
        let one = try #require(try listing().first)
        let many = (0..<10).map { n -> Email in
            var email = one
            email.id = "e\(n)"
            return email
        }
        let page = EmailPage(emails: many, threadCounts: [:], position: 0, total: 10, queryState: nil)
        let snapshot = WidgetSnapshot(accountId: UUID(), accountEmail: "a@b", inbox: nil, page: page)
        #expect(snapshot.messages.count == WidgetSnapshot.limit)
        #expect(snapshot.unread == 0)
    }

    @Test func savesAndLoads() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetStore(directory: directory)
        #expect(store.load() == nil)
        let page = EmailPage(emails: try listing(), threadCounts: [:], position: 0, total: 3, queryState: nil)
        let snapshot = WidgetSnapshot(accountId: UUID(), accountEmail: "a@b", inbox: nil, page: page)
        try store.save(snapshot)
        #expect(store.load() == snapshot)
        try store.save(.signedOut)
        #expect(store.load()?.isSignedIn == false)
    }

    @Test func triesTheConfiguredGroupThenRenamedOnes() {
        let candidates = AppGroup.candidates(
            configured: "group.one.darker.keel",
            infoGroups: ["group.one.darker.keel.ABCDE12345"],
            provisioned: ["group.other.app", "group.one.darker.keel.ABCDE12345", "group.one.darker.keel.Z"])
        #expect(
            candidates == [
                "group.one.darker.keel", "group.one.darker.keel.ABCDE12345", "group.one.darker.keel.Z",
            ])
    }

    @Test func readsGroupsFromAProvisioningProfile() {
        // A profile is the plist wrapped in CMS: bytes before and after it.
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>Entitlements</key><dict>
            <key>com.apple.security.application-groups</key>
            <array><string>group.one.darker.keel.ABCDE12345</string></array>
            </dict></dict></plist>
            """
        var data = Data([0x30, 0x82, 0x01, 0x00])
        data.append(Data(plist.utf8))
        data.append(Data([0xA0, 0x82, 0x00]))
        #expect(AppGroup.groups(inProfile: data) == ["group.one.darker.keel.ABCDE12345"])
        #expect(AppGroup.groups(inProfile: Data([1, 2, 3])).isEmpty)
    }
}

@Suite("Links into the app")
struct AppLinkTests {
    @Test func roundTrips() {
        let account = UUID()
        let links: [AppLink] = [
            .compose, .search, .newTempAddress, .inbox(account: nil), .inbox(account: account),
            .email(account: account, id: "Ma1b/2+c"),
        ]
        for link in links {
            #expect(AppLink(url: link.url) == link)
            #expect(link.url.scheme == "keel")
        }
        #expect(AppLink(string: "keel://inbox?account=\(account.uuidString)")?.account == account)
    }

    @Test func refusesOtherLinks() {
        #expect(AppLink(string: "https://keel.test/inbox") == nil)
        #expect(AppLink(string: "keel://nowhere") == nil)
        // An email needs both the account and the id.
        #expect(AppLink(string: "keel://email?id=a") == nil)
        #expect(AppLink(string: "keel://email?account=\(UUID().uuidString)") == nil)
        // The OAuth callback uses a scheme of its own.
        #expect(AppLink(string: "one.darker.keel:/callback?code=x") == nil)
    }
}

@Suite("Mail cache")
struct MailCacheTests {
    func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "keel-cache-\(UUID().uuidString)")
    }

    @Test func savesAndLoadsPerAccount() throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = MailCache(directory: folder, accountId: UUID())
        let other = MailCache(directory: folder, accountId: UUID())
        #expect(one.load() == nil)
        let snapshot = MailSnapshot(
            savedAt: Date(timeIntervalSince1970: 1_800_000_000), hiddenAddresses: ["a.b@example.org"],
            needsManagementGrant: true)
        one.save(snapshot)
        // Loading waits for the write queued before it.
        #expect(one.load() == snapshot)
        #expect(other.load() == nil)
    }

    @Test func theLatestWriteWins() throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MailCache(directory: folder, accountId: UUID())
        for n in 0..<20 {
            cache.save(MailSnapshot(savedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(n))))
        }
        #expect(cache.load()?.savedAt == Date(timeIntervalSince1970: 1_800_000_019))
    }

    @Test func clearingForgetsIt() throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MailCache(directory: folder, accountId: UUID())
        cache.save(MailSnapshot(savedAt: Date(timeIntervalSince1970: 1_800_000_000)))
        cache.clear()
        #expect(cache.load() == nil)
    }

    /// A cache an older version wrote (fewer fields) still loads, and one
    /// that is damaged is ignored rather than crashing the launch.
    @Test func oldAndDamagedFiles() throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = UUID()
        let file = folder.appending(path: "cache-\(id.uuidString).json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"mailboxes":[],"pages":{}}"#.utf8).write(to: file)
        let cache = MailCache(directory: folder, accountId: id)
        let old = try #require(cache.load())
        #expect(old.hiddenAddresses.isEmpty)
        #expect(old.features == ServerFeatures.none)
        #expect(!old.needsManagementGrant)
        try Data("{not json".utf8).write(to: file)
        #expect(cache.load() == nil)
    }
}
