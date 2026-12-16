# Keel

专门适配 Stalwart 邮件服务器的 iOS 应用：邮件客户端加完整的服务器管理后台，原生 SwiftUI，只走 JMAP。Claude Code、Codex、Antigravity 都读这份。

## 产品定位

- 只服务 Stalwart（1.x）。不做 IMAP、不做通用邮箱客户端。Stalwart 有的能力尽量用上：JMAP 推送、OAuth 动态注册、垃圾邮件训练、配额、休假回复、Sieve 规则、应用密码。
- **Stalwart 管理后台的所有功能都要有**：网页管理界面里能做的（域名、账号、群组、DKIM、队列、报告、日志、存储、反垃圾、服务器设置……），管理员在 Keel 里都能做。页面按服务器 `/api/schema` 的界面描述动态生成，不逐页手写，做法见 `docs/ADMIN.md`。按账号权限显示：普通用户只看到自己的账号设置。
  - 但不把 Stalwart 的导航树原样摆给用户（用户嫌“一堆新鲜名词不知道干啥用”）：服务器管理在设置里，首页按管理员要做的事分几组，每行一句人话说明（`ServerHomeView`）；原样的整棵树收在最下面“全部设置”里。见 `docs/DESIGN.md`“服务器管理”。
  - 例外：改错就会连不上服务器的设置（监听端口、网络、HTTP、JMAP 限制、TLS 证书、登录和目录、数据存储、集群、自动封禁）不放进 Keel，留给网页后台。手机连不上了就改不回来。清单在 `AdminAccess.webOnly`。
- 临时邮箱也开放给 App 以外用：`tempmail/` 是一个 Node 小服务，同一套规则提供 REST API 和 MCP（stdio / HTTP），给脚本和 AI 智能体收验证码。
- 中文优先，也有英文界面（#6）：界面文字写中文，英文放在 `App/Resources/Localizable.xcstrings`；SwiftUI 控件外的文字要包 `String(localized:)`，加了新文字要在目录里补英文，CI 会查。做法见 `docs/ARCHITECTURE.md`“语言”。
- 界面先读 `docs/DESIGN.md`，它优先于全局的 `~/.claude/skills/ui-design/SKILL.md`，两者冲突先指出来。
- 最低 iOS 18。iOS 26 上悬浮控件用液态玻璃，低版本退回 `ultraThinMaterial`。

## 先看

- `docs/STALWART.md`：Stalwart 的接口细节和坑（会话地址、相对 URL、OAuth 回调规则、默认邮箱、垃圾邮件训练、限额）。改协议相关代码前先看，新发现的坑补进去。
- `docs/ARCHITECTURE.md`：分层、数据流、同步策略。
- `docs/ADMIN.md`：管理后台怎么按服务器的界面描述生成页面，描述的结构、字段类型和控件、权限、分阶段计划。

## 目录

- `App/`：iOS 应用（SwiftUI）。工程由 `project.yml` 用 XcodeGen 生成，`.xcodeproj` 不进仓库。
- `KeelWidget/`：主屏和锁屏小组件（WidgetKit 扩展），只读 App 写进 App Group 的收件箱快照，不连服务器。做法和免签包里 App Group 的坑见 `docs/ARCHITECTURE.md`“小组件和快捷操作”。
- `KeelKit/`：Swift Package，逻辑尽量放这里，方便测试。
  - `JMAP`：协议层。会话、请求和回引、标准方法、RFC 8621 模型、EventSource 解析。不依赖 UIKit。
  - `KeelCore`：找服务器、登录（应用密码 / OAuth）、钥匙串、本地缓存、同步、邮件操作、HTML 正文处理。
  - `KeelAdmin`：管理后台引擎。解码服务器的 `/api/schema`、按权限过滤导航、通用的 `x:` 读写、值的格式化和补丁。只依赖 `JMAP`。
  - `Tests/KeelKitTests/Fixtures/`：从真实 Stalwart 抓下来的响应，解码测试用它，不要手写假数据。
  - `Tests/IntegrationTests/`：连真实 Stalwart 跑的测试，没设 `KEEL_STALWART_URL` 时自动跳过。
- `tempmail/`：临时邮箱的 REST API 和 MCP 服务（Node，零依赖），直连 Stalwart 的 JMAP，用法见 `tempmail/README.md`。规则跟着 App 走：地址描述“临时邮箱”、信移进“临时邮箱”文件夹、作废时信进废纸篓；验证码识别 `tempmail/src/code.js` 是 `VerificationCode` 的移植。改了 App 这几处，这里一起改（测试用例也一起加）。
- `scripts/dev-stalwart.sh`：在本机起一个临时 Stalwart（恢复模式，`127.0.0.1:18890`，账号 `admin` / `keel-dev-pass`，数据每次清空）。CI 和本地抓数据都用它。
- `scripts/capture-fixtures.py`：往临时 Stalwart 里灌测试邮件，再把真实响应写进 Fixtures。
- `scripts/demo-account.py`：在临时 Stalwart 里建演示账号 林晓 `lin@keel.test` / `keel-demo-pass`（普通用户，权限同 Stalwart 默认的 User 角色），灌一批像真实收件箱的邮件。截图用它，需要普通用户的集成测试也可以用（`--no-mail` 只建账号）。
- `KeelTests/`：App 自己的单测（`AccountModel` 等状态层，KeelKit 的 `swift test` 够不到的部分），以 App 为宿主在模拟器上跑；CI 在“Build for the simulator”之后用 `scripts/app-tests.sh` 跑。
- `KeelUITests/`：UI 测试，登录演示账号，逐页截图；`scripts/screenshots.sh` 在 iPhone 和 iPad 模拟器上跑它，把截图按名字导出来。

## 构建和测试

- 这台 Linux 服务器跑不了 Xcode 和 Swift。本地能做的：`scripts/dev-stalwart.sh start` 起临时服务器，`python3 scripts/capture-fixtures.py` 更新测试数据，用 `curl` 核实协议行为；`tempmail/` 整个能在本地测（`cd tempmail && KEEL_STALWART_URL=http://127.0.0.1:18890 npm test`，先跑 `demo-account.py --no-mail`）。
- `tempmail/` 的 CI 是单独的 Linux 工作流 `.github/workflows/tempmail.yml`（起临时 Stalwart 跑测试、构建镜像，合到 main 推 `ghcr.io/awe0io/keel-tempmail`），不占 mac；只改 `tempmail/` 的 PR 不触发 iOS 工作流。
- 本机可能跑着用户自己的线上 Stalwart。临时实例只用 18890 端口和自己的数据目录，别碰别的 Stalwart 进程和端口。
- Swift 全在 GitHub Actions 的 macOS 上跑（`.github/workflows/ios.yml`），只有一个任务「Build and test」，每次推送只占一台 mac（mac 机器才是瓶颈，活本身几分钟）：
  - 先跑 `KeelKit` 的 `swift test`，CI 先用 `dev-stalwart.sh` 起一个真实 Stalwart，集成测试连它。
  - 再用 XcodeGen 生成工程，PR 上给模拟器编译 App 和 UI 测试（`build-for-testing`，测试挂了也照样编译，一轮看全两边的错）；发版时打 IPA。
  - 先有一个 Linux 上的 Plan 任务决定这一轮干什么，没事干的那轮（晚上没有新改动、PR 上加了别的标签）不占 mac。
- 预览包（用户定的，2026-12-15 起合集打）：PR 加标签 `🚀 预览包`。所有带这个标签的 PR 合成**一个**合集预览包：`preview-batch.yml` 在 main 最新提交上按编号依次合进它们（叠在下面没打标签的 PR 会一起带上；冲突的、改了 `.github/workflows/` 的跳过并在 PR 下说明），推到分支 `preview-batch`，在那个分支上跑 iOS 工作流（`ios.yml`，带 `preview_batch`）打一个免签 IPA，发成预发布 `preview`（固定链接 `releases/tag/preview`，不算正式版、不占版本号），正文是每个 PR 的“要试”清单（摘自 PR 描述里的 `## 要试` 一节）。带标签的 PR 推新提交、关掉、去标签都会重打；PR 自己的 CI 不再打包。脚本是 `scripts/preview-batch.sh`，四个项目（Keel、Tempo、komari-ios、Beam）同一份，改了一起改。手动：`gh workflow run preview-batch.yml [-f force=true] [-f exclude="68"]`。
  - 动效、手感这类截图看不出的改动：PR 描述写好 `## 要试`（在哪个页面、做什么操作、应该看到什么），打上标签；包好了把链接和清单一起发给用户，用户回“#71 行、#68 不行”，行的再合并。旧的单个预览包 `pr-<编号>` 由 `preview-cleanup.yml` 在 PR 关掉时删掉。
- `pr-size.yml` 按改动行数（不算文档）给 PR 打 `size/XS`…`size/XL` 标签。
  - 截图单独一个工作流 `.github/workflows/screenshots.yml`：跑 `scripts/screenshots.sh`，起临时 Stalwart 和演示账号，在 iPhone、iPad 上各截一套浅色和深色，传成 artifact `screenshots`。一轮约 40 分钟，只手动跑（借鉴 T3 Code，合并后不再自动跑）：`gh workflow run screenshots.yml --ref <分支>`。
- 改了界面就看截图再合并：改完、审查处理完后对分支手动跑一次截图（别每推一次跑一次），`gh run download <run id> -n screenshots -D <目录>`，用读图工具逐张看。界面相关的测试代码只在 `#if DEBUG` 里（`App/Support/UITestLaunch.swift`），发布版不带。
- mac 任务跑在 `xcode-27` 镜像（Xcode 27，iOS 27 SDK）。原因：用 iOS 26 SDK 编的包在 iOS 27 上右滑返回时大标题一开始就消失（UIKit 按链接的 SDK 决定转场，#58 用 Xcode 27 编就好了）。中间一度退回 `macos-26`（Xcode 26.6）：那时的筛选是一块按位置挪动的染色玻璃，用 iOS 27 SDK 编时滑动时滑时跳、选中胶囊长按不鼓起，用户要原来的手感。后来筛选按参考录屏重做（#63：每个胶囊自带可交互玻璃，选中色是胶囊里的一层，由滑动的胶囊形遮罩露出来，滑动曲线逐帧量自参考，无回弹弹簧 0.25s），不再靠玻璃挪动，于是换回 Xcode 27 修标题；筛选和邮件列表的代码这次不动。以后换 Xcode 前先打预览包让用户试筛选。
- macOS runner 常排队：等 15 分钟没分到机器，GitHub 就把任务取消（一步没跑，注释里写 “not acquired by Runner”）。`.github/workflows/rerun-stranded.yml` 在 Linux 机器上盯着 iOS 和 Screenshots 两个工作流，碰到这种就自动重跑（`scripts/rerun-stranded.sh`，最多 6 次，同一分支上有更新一轮的就不重跑旧的，分支已删的也不跑，别的原因失败不管；main 上被卡的那轮若已不是 main 最新提交，就不重跑旧提交（它的发布会被 403 拒），改为在 main 上手动触发一轮，从最新提交构建并发布），不用手动。同一分支推了新提交，旧的那轮会被自动取消。

## 合并和发版

- squash 合并。CI 绿、Codex 审查意见处理完就合，不用问用户；合并后删分支。
- 攒着发版（借鉴 T3 Code），不是每合一个发一版：每天日本时间 21:00 自动跑一轮，main 上 `App/`、`KeelWidget/`、`KeelKit/`、`project.yml`、`VERSION` 自上一个正式版以来有改动才打免签 IPA、发 GitHub Release；用户要马上出一版就手动 `gh workflow run ios.yml --ref main`。合并本身不再打包。
- 版本号是 `x.y.z`，每一位只有一位数（用户定的）：在最新一个正式 Release 上加一，9 往前一位进位（`1.0.9` 之后是 `1.1.0`）；预览包（`preview`、旧的 `pr-*`）不算。`VERSION` 是起点（`1.0.0`），要跳版本就把它改大。`CFBundleVersion` 仍是 CI 运行编号。
- 免签 IPA 需要自签安装（AltStore / SideStore，或用自己的证书重签）。打包时用 ad-hoc 签名带上 App Group 权限（小组件靠它），AltStore / SideStore 从二进制里读到才会注册这个组；免费 Apple ID 每 7 天最多 10 个 App ID，App 加小组件占 2 个。
- Release 一出来就把版本号和下载链接发给用户。
