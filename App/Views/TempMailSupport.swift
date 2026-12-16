import JMAP
import KeelCore
import SwiftUI

/// How long a new temporary address lasts: 15 minutes unless changed,
/// enough for a sign-up code.
enum TempLifetime: Int, CaseIterable, Identifiable {
    case five = 5, ten = 10, fifteen = 15, half = 30, hour = 60, day = 1440

    static let storageKey = "tempMailMinutes"
    static let standard = TempLifetime.fifteen

    /// The one picked last, as `@AppStorage(storageKey)` has it.
    static var current: TempLifetime {
        TempLifetime(rawValue: UserDefaults.standard.integer(forKey: storageKey)) ?? .standard
    }

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .hour: String(localized: "1 小时")
        case .day: String(localized: "1 天")
        // No-break space: “10 分钟” broke after the number.
        default: String(localized: "\(rawValue)\u{00A0}分钟")
        }
    }

    func expiry(from now: Date = Date()) -> Date {
        now.addingTimeInterval(TimeInterval(rawValue * 60))
    }
}

enum MaskedText {
    /// "14:32" under an hour, "5:14:32" under a day, else "还剩 3 天".
    static func countdown(until date: Date, now: Date = Date()) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded(.up))
        if seconds <= 0 { return String(localized: "已过期") }
        if seconds >= 86_400 { return String(localized: "还剩 \(seconds / 86_400) 天") }
        let h = seconds / 3600, m = seconds % 3600 / 60, s = seconds % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }

    /// "还剩 5 分钟", for a row that doesn't tick.
    static func remaining(until date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return String(localized: "已过期") }
        if seconds < 3600 { return String(localized: "还剩 \(max(1, Int(seconds / 60))) 分钟") }
        if seconds < 86_400 { return String(localized: "还剩 \(Int(seconds / 3600)) 小时") }
        return String(localized: "还剩 \(Int(seconds / 86_400)) 天")
    }

    static func message(for error: Error) -> String {
        if case MailError.rejected(let rejection) = error, rejection.type == "overQuota" {
            return String(localized: "地址数量到服务器的上限了，删掉不用的再建。")
        }
        return error.localizedDescription
    }
}

/// What a page built on Stalwart's management API shows before it can:
/// connecting, a token that needs a second grant, or a server without it.
struct ManagementGate<Content: View>: View {
    let account: AccountModel
    let feature: String
    let systemImage: String
    @ViewBuilder let content: (MailService) -> Content
    @State private var granting = false

    var body: some View {
        if account.needsSignIn {
            EmptyState(title: String(localized: "登录已失效"), systemImage: "person.crop.circle.badge.exclamationmark",
                detail: String(localized: "关掉这页，在邮箱列表里重新登录后再用。"))
        } else if account.features.management, let service = account.service {
            content(service)
        } else if account.needsManagementGrant {
            ContentUnavailableView {
                Label("要再授权一次", systemImage: systemImage)
            } description: {
                Text("登录时 Keel 只请求了收发邮件的权限，\(feature)要完整的账号权限。")
            } actions: {
                Button("再授权") { granting = true }
                    .prominentGlassButton()
            }
            .inUpperThird()
            .sheet(isPresented: $granting) {
                SignInView(existing: account.config, grantingManagement: true)
            }
        } else if account.service == nil || !account.managementChecked {
            if let error = account.connectionError {
                EmptyState(title: String(localized: "连不上服务器"), systemImage: "wifi.exclamationmark", detail: error)
            } else {
                ProgressView()
            }
        } else if account.managementCheckFailed {
            ContentUnavailableView {
                Label("读不到服务器的授权信息", systemImage: "wifi.exclamationmark")
            } description: {
                Text("可能是网络不稳，稍后再试。")
            } actions: {
                Button("重试") { Task { await account.checkManagementGrant() } }
                    .prominentGlassButton()
            }
            .inUpperThird()
        } else {
            EmptyState(title: String(localized: "服务器没开放\(feature)"), systemImage: systemImage, detail: String(localized: "要 Stalwart 1.2 以上的服务器。"))
        }
    }
}
