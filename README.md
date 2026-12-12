# Keel

专门适配 [Stalwart](https://stalw.art) 邮件服务器的 iOS 邮件客户端。原生 SwiftUI，只走 JMAP。

> 非官方项目，与 Stalwart Labs 无关。

## 为什么只做 Stalwart

通用客户端只能按最低公约数来：IMAP 轮询、手填 SMTP、没有服务器端能力。Stalwart 原生支持 JMAP，Keel 直接用它：

- **JMAP 同步**：按状态增量同步，打开就是最新的，省电省流量。
- **实时推送**：前台用 EventSource 收服务器推送，新邮件马上出现。
- **OAuth 登录**：用 Stalwart 自己的登录页和两步验证，不用在应用里存密码；也支持应用密码。
- **垃圾邮件训练**：在 Keel 里标记垃圾 / 不是垃圾，Stalwart 的分类器会跟着学。
- **服务器端功能**：配额、休假回复、过滤规则（Sieve）、应用密码管理（陆续加入）。

## 临时邮箱 API 和 MCP

App 里的临时邮箱也能给脚本和 AI 智能体用：[`tempmail/`](tempmail/README.md) 提供 REST API 和 MCP 服务，建地址、等验证码、作废，一条命令接进 Claude Code、Codex 等。

## 要求

- iOS 18 或更新（iOS 26 上有液态玻璃）。
- Stalwart 1.x，开启 HTTPS。

## 安装

在 [Releases](../../releases) 下载最新的免签 IPA，用 AltStore / SideStore 或自己的证书签名后安装。

## 开发

见 [AGENTS.md](AGENTS.md)。iOS 的编译和测试都在 GitHub Actions 的 macOS runner 上跑。

## 许可

GPL-3.0
