# 架构

## 分层

```
App (SwiftUI)          界面、导航、ASWebAuthenticationSession、网页视图
  │
KeelCore               账号、登录、钥匙串、缓存、同步、邮件操作、正文处理
  │        KeelAdmin   管理后台：界面描述、权限、x: 读写、补丁（App/Views/Admin 按它画页面）
  │
JMAP                   会话、请求 / 回引、标准方法、RFC 8621 模型、EventSource
```

- `JMAP` 只依赖 Foundation，不知道“应用”是什么。新协议能力（Sieve、配额、Stalwart 管理接口）先在这里加类型。
- `KeelCore` 不依赖 SwiftUI。界面要的状态由 App 里的 `@Observable` 模型从 `KeelCore` 取。
- App 只做展示和交互，业务逻辑往下放，方便在 CI 上用 `swift test` 测。

## 数据流

1. 登录：`ServerDiscovery` 从邮箱推断服务器 → 拿会话 → 账号信息存 `AccountStore`，凭据（应用密码或 OAuth 令牌）存钥匙串。
2. 启动：先读本地缓存（邮箱列表、每个邮箱第一页邮件），界面立刻有内容；再按 JMAP 状态增量同步。
3. 同步：
   - 邮箱：`Mailbox/get`（首次）或 `Mailbox/changes`（之后）。
   - 邮件列表：`Email/query`（`collapseThreads`、按 `receivedAt` 倒序、分页）+ `Email/get`（回引 `#ids`）+ `Thread/get`（数线程）。顶部快捷筛选（未读 `notKeyword: $seen`、旗标 `hasKeyword: $flagged`、附件 `hasAttachment: true`）走同一套服务端分页查询，离线时回退到本机缓存页筛选。
   - 状态变化：EventSource 推来 `StateChange` 后，对变化的类型做 `*/changes`，刷新当前看着的列表。
4. 操作：先改本地状态、界面立即变化，再发 `Email/set`；失败回滚并在顶部提示。删除、归档、移动给撤销。

## 缓存

第一版用 JSON 文件（Application Support 下按账号分目录），只存邮箱列表、每个邮箱最近一页邮件摘要，以及上次连上时服务器给这个账号开了什么（服务器管理、自动回复、要不要再授权），这样“服务器管理”那一行和缓存里的邮箱一起出来，不会晚一拍。正文按需取，内存里缓存。以后需要离线全文或全文搜索再换 SQLite。

## 草稿

- 关掉写信页就存草稿：先写进本机的 `drafts-<账号>.json`（`DraftOutbox`），再存到服务器；服务器确认后才从本机删掉。连不上时留在本机，草稿箱顶部单独列出，每次连上（启动、回到前台、推送重连）自动补传。
- 草稿箱里的邮件点开进写信页（`ReplyComposer.resume`），保存或发送时替换原草稿。
- 替换草稿先建新的，确认建好了再另发请求删旧的。同一个 `Email/set` 里 create 被拒时 destroy 照样执行，旧草稿会跟着没了。
- 发送是一个请求：`Email/set` 新建 + `EmailSubmission/set`（`onSuccessUpdateEmail` 移到已发送）。之后再发一个收尾请求：新邮件建好了就删掉它替换的旧草稿；确认发出了才给原邮件加 `$answered` / `$forwarded`。没发出时，新建的那份留在草稿箱，写信页改用它的 id；写信页是从本机草稿打开的，本机那份随之作废。发送中不能下拉关掉写信页。
- 本机这份在补传途中被重新编辑，新版本改为替换刚存上去的那份；补传途中已经发出或清空，就删掉刚存上去的那份。发送时它刚好补传完，补传的那份也删掉。
- 登录失效时“重新登录”只换凭据：账号 id 不变，本机草稿和缓存都留着，登录后还要核对是同一个账号。只有在设置里退出登录才会删，退出前会提示还有几封只在本机的草稿。
- 打开草稿取完整正文（不带 `maxBodyValueBytes`）。服务器仍然截断时，编辑后存成新草稿，不替换原来那份。
- 回复和转发也一样：阅读页的正文超过 1 MB 被截断时，先取完整正文再进写信页。转发时服务器仍然截断就报错，不发半截。

## 账号

- `AppModel` 为每个登录的账号建一个 `AccountModel`，当前账号的 id 存在 `UserDefaults`（`currentAccount`）。只有屏幕上那个账号连服务器、连推送；其余的只读本机缓存，切过去时再连。
- 缓存、本机草稿、钥匙串条目都按账号 id 分开。退出某个账号只删它自己的。
- 再登录一次已经在的账号（同一服务器、同一账号名），只换凭据，账号 id 不变（`AccountConfig.isSameAccount`）。

## 服务器设置

- `MailService.serverFeatures()` 看会话能力：`urn:ietf:params:jmap:vacationresponse` 决定自动回复，账号能力里的 `urn:stalwart:jmap` 决定规则和应用密码。连上时存在 `AccountModel.features`。
- 这些页面直接读写服务器，不进本机缓存，也不走草稿那套离线队列：设置只在联网时才有意义，离线时页面显示错误。
- 规则的条件和动作以 JSON 原样保存（`MailRule.conditions` / `actions`），`SimpleRule` 只是能编辑的那部分的视图，保存时写回全部动作键。

## 前台与推送

iPad 可以开多个窗口，共用一个 `AccountModel`。每个窗口报告自己的前后台状态，只要还有一个窗口在前台，推送连接就不断。

第一次连接失败（离线启动、服务器暂时不可达），在前台时按 2 秒起翻倍、最长 60 秒的间隔重试；下拉刷新会立刻重连。`NetworkMonitor`（`NWPathMonitor`）发现网络恢复时也会立刻重连或刷新，不等退避计时器；无可用网络路径时列表底部显示离线提示条，可一键跳系统设置。登录失效（401、刷新令牌被拒）不重试，等用户重新登录，免得错误凭据反复尝试被服务器封 IP。回到前台时也不自动连接、不连推送、不刷新，直到重新登录。

新账号登录进入收件箱后请求系统通知权限；若用户开启了角标权限，收件箱未读数变化与退出账号时自动同步桌面图标角标。

## 小组件和快捷操作

- 小组件（`KeelWidget/`，WidgetKit 扩展）自己不连服务器，只读 App 写下的快照：屏幕上那个账号的收件箱未读数和第一页最新 6 封（`WidgetSnapshot`，`KeelCore`）。`AccountRootView` 在快照变化时写进 App Group 里的 `widget.json`（`WidgetBridge`），再让小组件重画。所以账号在前台时一直同步收件箱第一页（不管列表开没开），推送来了小组件跟着变；App 不在前台时靠系统的后台刷新（`BGAppRefreshTask` `one.darker.keel.refresh`，SwiftUI `.backgroundTask(.appRefresh)`）：进后台时排一次，最早 15 分钟后，什么时候醒由系统决定；醒来每个账号连上、取收件箱第一页，写快照、更新角标，再按下面的规则发新邮件通知，然后排下一次。退出最后一个账号写一份“已退出”。
- 新邮件通知是本地通知，不走 APNs（免签包拿不到推送权限，Stalwart 也只推 Web Push）：每个账号记一个时间 `notifiedUpTo-<账号 id>`（UserDefaults），离开 App 时和每次后台刷新后推到收件箱里最新一封的时间；后台醒来时比它新的未读信各发一条（最多 5 条，标题发件人、正文主题，多账号时副标题写账号），点了用 `keel://email` 打开那封。第一次没有记录时只记下、不发。没开通知权限就不发。
- App Group 是 `group.one.darker.keel`。免签 IPA 在 CI 里用 ad-hoc 签名把这个权限带进 App 和扩展；AltStore / SideStore 用自己的 Apple ID 重签时会把组名后面加上团队 ID，新名字记在 Info.plist 的 `ALTAppGroups`。`AppGroup` 依次试配置的名字、`ALTAppGroups`、描述文件里授权的同名组，用第一个 iOS 给得出容器的。都没有时小组件显示“打开 Keel 一次”，App 照常用。
- 进 App 的链接统一是 `keel://`（`AppLink`）：`inbox`、`email?account=&id=`、`compose`、`search`、`temp-mail`。小组件点整块进收件箱、点一封信直接打开它；主屏图标长按的快捷操作（写邮件、搜索邮件、生成临时邮箱）的 type 就是同一个链接。快捷操作只有 scene delegate 收得到，所以 `AppDelegate` 给 SwiftUI 的场景挂了 `SceneDelegate`；链接两边都可能收到，`AppActions` 一秒内同一个只认一次。链接带着收到它的窗口（scene session），iPad 开着几个窗口时只由那个窗口处理（`SceneSessionReader` 让每个窗口知道自己的 session）。
- 链接先放进 `AppActions.pending`，界面准备好了再取（冷启动时也不丢）：`RootView` 先切到链接里的账号，`AccountRootView` 处理临时邮箱（打开 Sheet，连上后生成并拷贝），其余交给 `MailRootView`（先关掉设置、服务器管理的 Sheet，再选中收件箱、打开那封信或搜索栏，生成临时邮箱也从这里走）。写信页、登录页这类关不掉的 Sheet 开着时（`Presentation.showsSheet`），写邮件和生成临时邮箱都不动，不在看不见的地方新建地址、改剪贴板。小组件里的某封信由 `MailRootView` 直接打开（iPhone 上一路跳到阅读页，列表可能不在屏幕上），列表只按 `revealRequest` 清掉会把它藏起来的搜索和筛选，也不会因为它不在当前结果里就关掉它。
- 阅读页在账号连上之前打开（冷启动从小组件或缓存列表点开），先转圈等着，连上后自动加载，不报“没能打开”。

## 语言（Languages）

- 界面是简体中文加英文（#6）。开发语言是 `zh-Hans`，代码里直接写中文；英文在 `App/Resources/Localizable.xcstrings`（String Catalog），键就是代码里的中文。App 和小组件共用这一份（`project.yml` 把它也加进了小组件）。系统语言是英文时显示英文，其他语言按 iOS 的规则在中文、英文里挑。
- 怎么写：
  - SwiftUI 自带控件的第一个参数直接写中文字面量：`Text("…")`、`Label("…", systemImage:)`、`Button("…")`、`.navigationTitle("…")`、`Section("…")`、`Picker("…")` 等，它们是 `LocalizedStringKey`，会自己查表。
  - 其他地方（`String` 变量、返回值、自己写的组件参数、三元表达式、错误描述、`KeelKit` 里的文字）一律包成 `String(localized: "…")`。自己写的组件参数都是 `String`，传进去的已经是翻好的。
  - 数量用插值，别拼字符串：`String(localized: "还剩 \(n) 天")`。键里插值变成格式符：`Int` 是 `%lld`，`String` 是 `%@`，`Int32`（`OSStatus`）是 `%d`。英文需要单复数时在目录里用 `plural` 变体，一句里有好几个参数时用 `substitutions`。日期一律用 `DateFormatter.setLocalizedDateFormatFromTemplate` 或 `formatted()`，跟着系统语言走。
  - 不翻的：给服务器和别的程序看的数据（`TempMail.marker`、`TempMail.folderName`，验证码识别的关键词，回复 / 转发主题前缀的识别，HTML 实体表），以及 UI 测试（`ScreenshotTests` 固定用中文启动）。
- `KeelKit` 的 `String(localized:)` 不带 `bundle`，查的是主程序的表（App 或小组件），所以翻译也写在 App 的目录里；`swift test` 下没有这张表，原样返回中文，测试照旧比中文。
- 服务器的管理界面描述本身是英文：中文界面用 `AdminText`（`admin-zh.json`）翻成中文，英文界面直接用服务器的英文（`AdminText.chinese`，App 启动时按当前语言设）。
- 检查：Xcode 编译时把查表用的键抽到 `.stringsdata`，CI 在“Build for the simulator”之后跑 `scripts/check-strings.py`，带中文的键在目录里没有英文就失败，并把缺的键列在运行摘要里。`KeelKit` 是 Swift 包，它的键 Xcode 不一定抽，改了 `KeelKit` 里的文字要自己记得补目录。
- 改目录：它是 JSON，可以直接编辑（键按字母排好），每条是 `"中文": {"extractionState": "manual", "localizations": {"en": {"stringUnit": {"state": "translated", "value": "English"}}}}`。英文按苹果的习惯：按钮、菜单、标题用标题大小写（Mark as Read），句子用句首大写。
