import XCTest

/// Walks the main screens of the demo account (`scripts/demo-account.py`)
/// and keeps a screenshot of each; CI uploads them as an artifact. It is a
/// smoke test too: signing in with a password, the inbox, the mailboxes,
/// settings, an HTML message, a thread and replying all have to show up.
///
/// Opening mail marks it read on the server, so the screens that show unread
/// counts come first, in both appearances. CI seeds the account afresh for
/// each device. Every screen starts from a fresh launch, so one that goes
/// wrong does not leave the next one somewhere unexpected.
final class ScreenshotTests: XCTestCase {
    private let appearances = ["light", "dark"]
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    override func setUp() {
        continueAfterFailure = false
        // Three columns on iPad.
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
    }

    func testScreens() {
        for appearance in appearances { inbox(appearance) }
        for appearance in appearances { mailboxesAndSettings(appearance) }
        for appearance in appearances { addresses(appearance) }
        for appearance in appearances { signIn(appearance) }
        // From here on, opening mail changes what is unread.
        for appearance in appearances { message(appearance) }
        for appearance in appearances { threadAndReply(appearance) }
    }

    // MARK: Screens

    /// A thread with an unread reply, a newsletter, a flagged bill, plus the
    /// filter chips, the offline bar and the search field.
    private func inbox(_ appearance: String) {
        let app = launchToInbox(appearance)
        capture("1-inbox", appearance)

        let attachments = app.buttons["filter-attachments"].firstMatch
        wait(for: attachments, "the filter chips", in: appearance)
        attachments.tap()
        wait(for: app.staticTexts["附件 2 封"], "the filtered inbox", in: appearance)
        settle()
        XCTAssertTrue(row(app, "设计稿第二版").exists)
        XCTAssertFalse(row(app, "周末去爬山吗？").exists)
        capture("1b-inbox-filtered", appearance)

        let offlineApp = launchToInbox(appearance, offline: true)
        wait(for: offlineApp.staticTexts["离线，检查网络连接"], "the offline bar", in: appearance)
        settle()
        capture("1c-inbox-offline", appearance)

        // Search is a button until tapped.
        let searchApp = launchToInbox(appearance)
        XCTAssertFalse(searchApp.searchFields.firstMatch.exists)
        searchApp.buttons["search-button"].firstMatch.tap()
        wait(for: searchApp.searchFields.firstMatch, "the search field", in: appearance)
        settle()
        capture("1d-search", appearance)
    }

    /// iPhone opens on them; on iPad the sidebar is shown on demand.
    private func mailboxesAndSettings(_ appearance: String) {
        let app: XCUIApplication
        if isPad {
            app = launchToInbox(appearance)
            showSidebar(app)
        } else {
            app = launch(appearance)
            wait(for: row(app, "收件箱"), "the mailboxes", in: appearance)
        }
        let settings = app.buttons["设置"].firstMatch
        wait(for: settings, "the mailboxes", in: appearance)
        settle()
        capture("2-mailboxes", appearance)
        settings.tap()
        wait(for: app.navigationBars["设置"], "settings", in: appearance)
        settle()
        capture("3-settings", appearance)
    }

    /// The tabs beside mail: the demo account's temporary address with the
    /// code sent to it, then its lasting masked addresses.
    private func addresses(_ appearance: String) {
        let app: XCUIApplication
        if isPad {
            app = launch(appearance)
        } else {
            // iPhone: no tabs over a mailbox's list; back on the mailboxes, they return.
            app = launchToInbox(appearance)
            let hiddenTab = tab(app, "临时邮箱")
            XCTAssertFalse(hiddenTab.exists && hiddenTab.isHittable, "the tabs show over a mailbox's list")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            wait(for: row(app, "收件箱"), "the mailboxes after going back", in: appearance)
            settle()
        }
        let temporary = tab(app, "临时邮箱")
        wait(for: temporary, "the tabs", in: appearance)
        temporary.tap()
        // The list: each address with the newest code at the end of its row.
        // The row reads as one, the code in its value once the mail is in.
        let code = app.descendants(matching: .any).matching(identifier: "temp-mail-row")
            .matching(NSPredicate(format: "value CONTAINS %@", "482913")).firstMatch
        wait(for: code, "the temporary address with its code", in: appearance)
        settle()
        capture("8-temp-mail", appearance)
        // One address: the whole of it, its time left, the mail sent to it.
        code.tap()
        wait(for: app.staticTexts["temp-mail-address"], "the temporary address's page", in: appearance)
        settle()
        capture("8b-temp-address", appearance)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        wait(for: code, "the temporary addresses after going back", in: appearance)
        tab(app, "隐藏地址").tap()
        wait(for: row(app, "论坛注册"), "the masked addresses", in: appearance)
        settle()
        capture("9-masked", appearance)
    }

    /// Welcome screen first, then one question at a time: the address (checked
    /// as it is typed), the server when the address does not lead to one, then
    /// how to sign in.
    private func signIn(_ appearance: String) {
        let app = launch(appearance, signedIn: false)
        let start = app.buttons["welcome-sign-in"]
        wait(for: start, "the welcome screen", in: appearance)
        settle()
        capture("4a-welcome", appearance)
        start.tap()

        let email = app.textFields["signin-email"]
        wait(for: email, "the sign-in screen", in: appearance)
        email.tap()
        email.typeText("lin@keel.test")
        settle()
        capture("4-sign-in", appearance)
        // keel.test has no server of its own: the next question is the server.
        app.buttons["继续"].firstMatch.tap()
        let server = app.textFields["signin-server"]
        wait(for: server, "the server question", in: appearance)
        server.tap()
        server.typeText(ProcessInfo.processInfo.environment["KEEL_UITEST_SERVER"] ?? "http://127.0.0.1:18890")
        settle()
        capture("4b-sign-in-server", appearance)
        app.buttons["继续"].firstMatch.tap()
        // Its sign-in: Stalwart's page, or a password.
        let found = app.buttons.matching(NSPredicate(format: "label IN %@", ["用 Stalwart 登录", "登录"])).firstMatch
        wait(for: found, "the found server", in: appearance)
        settle()
        capture("4c-sign-in-found", appearance)
    }

    /// An HTML newsletter whose remote images are blocked.
    private func message(_ appearance: String) {
        let app = launchToInbox(appearance)
        row(app, "Keel 周报 · 第 12 期").tap()
        wait(for: app.buttons["加载图片"], "the newsletter", in: appearance)
        // The HTML body itself, not just the banner above it.
        let body = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "三件事")).firstMatch
        wait(for: body, "the newsletter body", in: appearance)
        settle()
        capture("5-message", appearance)
    }

    private func threadAndReply(_ appearance: String) {
        let app = launchToInbox(appearance)
        row(app, "周五的发布计划").tap()
        let reply = app.buttons["回复"].firstMatch
        wait(for: reply, "the thread", in: appearance)
        settle(2)
        capture("6-thread", appearance)
        // A tap replies to the sender; holding opens the menu.
        reply.press(forDuration: 1.2)
        let replyAll = app.buttons["全部回复"].firstMatch
        wait(for: replyAll, "the reply menu", in: appearance)
        replyAll.tap()
        wait(for: app.buttons["发送"], "the composer", in: appearance)
        settle()
        capture("7-reply", appearance)
    }

    // MARK: Helpers

    private func launch(_ appearance: String, signedIn: Bool = true, offline: Bool = false) -> XCUIApplication {
        let env = ProcessInfo.processInfo.environment
        let app = XCUIApplication()
        app.launchEnvironment = [
            "KEEL_UITEST_SERVER": env["KEEL_UITEST_SERVER"] ?? "http://127.0.0.1:18890",
            "KEEL_UITEST_EMAIL": env["KEEL_UITEST_EMAIL"] ?? "lin@keel.test",
            "KEEL_UITEST_PASSWORD": env["KEEL_UITEST_PASSWORD"] ?? "keel-demo-pass",
            "KEEL_UITEST_APPEARANCE": appearance,
        ]
        if !signedIn { app.launchEnvironment["KEEL_UITEST_SIGNED_OUT"] = "1" }
        if offline { app.launchEnvironment["KEEL_UITEST_OFFLINE"] = "1" }
        // The simulators run in English; the screenshots (and the labels
        // this test looks for) are Chinese.
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 60)
        return app
    }

    /// Signed in, with the inbox listed: on iPhone a tap from the mailboxes
    /// the app opens on, on iPad beside them.
    private func launchToInbox(_ appearance: String, offline: Bool = false) -> XCUIApplication {
        let app = launch(appearance, offline: offline)
        if !isPad {
            let inbox = row(app, "收件箱")
            wait(for: inbox, "the mailboxes", in: appearance)
            inbox.tap()
        }
        wait(for: row(app, "周五的发布计划"), "the inbox", in: appearance)
        settle()
        return app
    }

    /// A list row: rows read as one element, so match part of the label.
    /// Only the lists are searched; the whole iPad window is slow to query.
    private func row(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.collectionViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// A tab: in the tab bar along the bottom on iPhone, at the top on iPad.
    private func tab(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        let inBar = app.tabBars.buttons[name].firstMatch
        return inBar.exists ? inBar : app.buttons[name].firstMatch
    }

    /// iPad: the sidebar button, unless the sidebar is already showing.
    private func showSidebar(_ app: XCUIApplication) {
        guard !app.buttons["设置"].firstMatch.isHittable else { return }
        for label in ["ToggleSidebar", "显示边栏", "Show Sidebar"] where app.buttons[label].exists {
            app.buttons[label].firstMatch.tap()
            return
        }
    }

    private func wait(for element: XCUIElement, _ what: String, in appearance: String) {
        guard !element.waitForExistence(timeout: 45) else { return }
        capture("failed-\(what.replacingOccurrences(of: " ", with: "-"))", appearance)
        XCTFail("\(what) did not show up")
    }

    /// Lists animate in and web views render after they appear.
    private func settle(_ seconds: UInt32 = 1) {
        sleep(seconds)
    }

    private func capture(_ name: String, _ appearance: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(isPad ? "ipad" : "iphone")-\(appearance)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
