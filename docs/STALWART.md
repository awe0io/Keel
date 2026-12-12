# Stalwart 接口笔记

针对 Stalwart 1.2.x 实测和文档整理。改协议相关代码前先看；发现新的行为，补在对应小节里，写清版本。

## 会话

- 会话资源在 `/jmap/session`。`/.well-known/jmap` 返回 `307` 跳到 `/jmap/session`。客户端先试 `/jmap/session`，失败再试 `/.well-known/jmap`。
- **不带凭据**请求 `/jmap/session` 也返回 200：有能力列表（含服务器版本），但 `accounts` 为空、`username` 为 `""`。找服务器、确认是不是 Stalwart 就用它，不需要先登录。
- 凭据错误时返回 401，`Content-Type: application/problem+json`，同时给出 `WWW-Authenticate: Bearer …, resource_metadata=…` 和 `Basic realm="Stalwart Server"`。带了凭据但拿到的会话 `accounts` 为空，也按登录失败处理。
- Stalwart 会封禁反复认证失败的 IP。凭据错了就停下来让用户改，**不要自动重试**。
- 会话里的地址都是**相对路径**，要按会话地址解析：
  - `apiUrl`: `/jmap/`
  - `downloadUrl`: `/jmap/download/{accountId}/{blobId}/{name}?accept={type}`
  - `uploadUrl`: `/jmap/upload/{accountId}/`
  - `eventSourceUrl`: `/jmap/eventsource/?types={types}&closeafter={closeafter}&ping={ping}`
  - WebSocket（`urn:ietf:params:jmap:websocket`）的 `url` 在恢复模式下是 `ws/jmap/ws`，既不是绝对地址也不以 `/` 开头，暂时不用 WebSocket。
- `urn:ietf:params:jmap:sieve` 的 `implementation` 带服务器版本，例如 `"Stalwart v1.0.0"`，可以用来显示服务器信息。
- 能力按权限和 OAuth scope 过滤：没权限的能力不会出现在会话里，代码要按会话里实际有的能力决定显示哪些功能。

## 限额（默认值，以会话里 `urn:ietf:params:jmap:core` 为准）

| 项 | 默认 |
| --- | --- |
| `maxCallsInRequest` | 16 |
| `maxObjectsInGet` | 500 |
| `maxObjectsInSet` | 500 |
| `maxConcurrentRequests` | 4（每个账号） |
| `maxSizeRequest` | 10 MB |
| `maxSizeUpload` | 50 MB |

超过 `maxObjectsInGet` / `maxObjectsInSet` 的单个调用整条报 `requestTooLarge`（方法级错误，不是 `notUpdated`）。超长线程、批量操作要按限额拆开。

## 登录

### 应用密码（HTTP Basic）

- JMAP 接受 Basic：用户名是账号名（通常也能用邮箱地址），密码是账号密码或应用密码。开了两步验证的账号只能用应用密码。
- Bearer 只在 TLS 上被接受；Basic 在明文 HTTP 上也能用（只在本地开发服务器上这样用）。

### OAuth

- 元数据：`/.well-known/oauth-authorization-server`（也有 `/.well-known/openid-configuration`）。
- 端点：授权 `/login`，令牌 `/auth/token`，设备码 `/auth/device`，注册 `/auth/register`，撤销 `/auth/revoke`。
- **动态注册**：匿名 `POST /auth/register`，服务器不存任何东西，注册信息编码在返回的 `client_id`（`swc1.` 开头）里。每台服务器注册一次，把 `client_id` 存下来复用即可。
- **回调地址规则**：公共客户端只能用回环地址（`http://127.0.0.1/<path>`）或**带点的私有 scheme**。`keel://oauth` 会被拒（`invalid_redirect_uri`），Keel 用 `one.darker.keel:/oauth/callback`。
  - `http://localhost:<端口>/…` 和任何 `https://…` 回调也会被拒（1.2.4 实测），所以 MCP 客户端（Claude Code 用 localhost 回调，claude.ai 用 https）没法直接拿 Stalwart 走 OAuth，`tempmail/` 的 MCP 只认请求头里的凭据。
- PKCE 只支持 `S256`，公共客户端必须带。
- scope：邮件用 `urn:ietf:params:oauth:scope:mail`，加 `openid`。通讯录、日历以后再加 `…:contacts`、`…:calendars`。`offline_access` 可带可不带，刷新令牌总会给。
- **还要 `urn:stalwart:oauth:scope:full`**（元数据的 `scopes_supported` 里有才带）。没有它，Stalwart 把 `urn:stalwart:jmap` 从会话里删掉，令牌的权限也只剩各 scope 列出的那些（1.2.3 实测：普通用户 132 项，带上后 260 项，和密码登录一样）。结果是收信规则、应用密码、管理后台全都不显示。
  - 匿名动态注册（`swc1.` 无状态客户端）可以申请 `full`；只有存进服务器的注册客户端才要超级用户。
  - 令牌的 `scope` 照申请的写回来。刷新令牌沿用原来的授权，补 scope 只能重新授权，Keel 每次登录都重新注册客户端。
  - 密码登录没有 scope 限制，所以只用密码的测试测不出来；`offersTheSettingsAfterAnOAuthSignIn` 用登录页的 JSON 接口（`POST /api/auth`，`{"type":"authCode","accountName","accountSecret","query","consent":true}`，返回 `location`）代替浏览器走一遍。
- 令牌：访问令牌默认 1 小时；刷新令牌默认 30 天**空闲**过期，每次刷新都换新的。**重复使用旧的刷新令牌会让整个授权作废**（`invalid_grant`），所以刷新必须串行，新令牌先存进钥匙串再用。
- 授权响应带 `iss` 参数（`authorization_response_iss_parameter_supported: true`），要校验。

## 邮箱

- 转发附件、重新保存草稿时，`Email/set` 新建可以直接用原邮件附件的 `blobId`（`textBody` + `attachments`，服务器自己拼 multipart/mixed），不用重新上传。
- 新账号默认有：Inbox（`inbox`）、Drafts（`drafts`）、Junk Mail（`junk`）、Sent Items（`sent`）、Deleted Items（`trash`）。**没有归档邮箱**，第一次归档时创建一个 `role: "archive"` 的 Archive。
- 所有默认邮箱的 `sortOrder` 都是 0，排序要按 role 自己排。
- `Mailbox/set` 新建邮箱时会忽略 `isSubscribed`，总是 `false`。JMAP 客户端不看订阅状态，所有邮箱都显示。
- 服务器会给邮件加 `$hasattachment` / `$hasnoattachment` 关键字，界面上不显示它们。
- `Identity/get` 可能是空的（例如没有邮箱地址的账号）。发信前没有身份时，用账号的邮箱地址 `Identity/set` 建一个。

## 邮件

- 纯文本邮件的 `htmlBody` 里放的是那个 `text/plain` 部分（RFC 8621 的回退规则），渲染时按部分的 `type` 处理，不能假设 `htmlBody` 一定是 HTML。
- 内嵌图片出现在 `attachments` 里，`disposition: "inline"` 且有 `cid`。附件列表要排除正文里用 `cid:` 引用到的部分。
- `Email/changes` 传无效的 `sinceState` 时**不报** `cannotCalculateChanges`，而是从头返回所有邮件作为 `created`（`oldState: "n"`）。两种情况都要处理。
- `Email/query` 不传 `limit` 时默认最多 5000 条，一定要自己传 `limit`。

## 垃圾邮件训练

Stalwart 根据客户端的操作自动训练，不需要额外接口：

- **记为垃圾**：移进 Junk，或加 `$junk`。
- **记为正常**：从 Junk 移出（移到 Trash 除外），或加 `$notjunk`、去掉 `$junk`。
- 删除、移到 Trash 不产生样本。

Keel 的“标记为垃圾邮件”= 移进 Junk 并加 `$junk`；“不是垃圾邮件”= 移回收件箱、加 `$notjunk`、去掉 `$junk`。

## 推送

- EventSource：`types=*&closeafter=no&ping=60`（`ping` 最小 30）。事件 `state` 的 data 是 `StateChange`；还有 `ping` 事件。
  - 连上后不发初始 `state`。第一个变化或第一次 `ping`（要等满一个间隔）之前，正文一个字节都没有；响应头是立刻回的。
  - URLSession 的 `bytes(for:)` 要等到第一批正文才返回（CI 上实测挂满 60 秒），所以 `stateChanges()` 会一直等到那时。订阅在请求到达服务器时就登记了（`subscribe_push_manager` 在返回响应之前），期间的变化不会丢。
  - 状态变化有节流（`event_source_throttle`），短时间内的多个变化合成一个 `state` 事件。
- PushSubscription（RFC 8620）的推送地址必须是公网 https，并且要验证。APNs 不是 Web Push 端点，后台推送需要一个中转服务，暂不做；前台用 EventSource，后台靠后台刷新。
- `maxSubscriptions` 默认 15，`maxPushSize` 默认 4 KiB。

## 管理接口

- 能力 `urn:stalwart:jmap`（只在账号的 `accountCapabilities` 里，会话顶层的 `capabilities` 里没有），方法名 `x:<对象>/get|set|query`，例如 `x:AppPassword/get`、`x:AppPassword/set`、`x:SpamTrainingSample/query`。
- 以下都在 v1.2.4 的临时服务器上用普通用户（`scripts/demo-account.py` 建的 `lin@keel.test`）核实过。
- 列表类型 `List<T>` 序列化成以序号字符串为键的对象：`{"0": {…}, "1": {…}}`，传数组会报 `Invalid value`。集合（`Map<Id>`）是 `{"<id>": true}`。
- `x:Domain/set` 建域名：`{"name": "keel.test"}`。`x:Account/set` 建用户：`"@type": "User"`、`name`、`domainId`、`description`、`credentials: {"0": {"@type": "Password", "secret": …}}`；`permissions: {"@type": "Merge", "enabledPermissions": {"authenticate": true, …}, "disabledPermissions": {}}`，权限名是小驼峰（`jmapEmailGet`、`sysAppPasswordCreate`）。恢复模式没有角色，不显式给权限的用户登录会 403 `authenticate`；默认 User 角色的权限表在源码 `crates/common/src/auth/permissions.rs`，脚本里抄了一份。
- `x:MailRule`：收信规则，管理它们时服务器生成一个叫 `managed` 的 Sieve 脚本。属性 `name`、`isEnabled`、`position`（小的先跑）、`conditions`、`actions`：
  - `conditions: {"matchAll": {"0": {"@type": "From", "operator": "contains", "values": {"billing@": true}}}, "matchAny": {}, "matchNone": {}}`。条件类型有 `From`、`To`、`Cc`、`ToOrCc`、`Subject`、`Body`、`HasAttachment` 等；地址类运算符 `is`、`contains`、`domain`、`matches`，文本类 `contains`、`is`、`matches`。
  - `actions` 的键：`addKeywords`、`removeKeywords`、`clearKeywords`、`setImportance`、`redirect`、`reply`、`copyTo`、`moveTo`（`{"<邮箱 id>": true}`）、`discard`、`reject`、`stopProcessing`。Keel 保存时每个键都写上，不留旧值。
  - Keel 只编辑“一个条件 + 移动 / 标为已读 / 加旗标”的规则（`SimpleRule`），别的规则只能启用、停用和删除，内容原样保留。
- `x:AppPassword`：创建只传 `{"description": …}`，服务器生成密码，在 `created` 里返回 `{"id", "secret": "app_…"}`，只此一次，之后读到的是 `****`。用 `地址:密码` 做 HTTP Basic 能登录；销毁后马上 401。恢复模式的 `admin` 建不了（`notFound`）。
- 普通用户还能用 `x:AccountSettings`（`description`、`locale`）和 `x:AccountPassword`（改密码，含两步验证 `otpAuth`），Keel 暂时没用。
- 自动回复用标准的 `VacationResponse`（RFC 8621 §8），单例 id `singleton`，`toDate` 不含当时：选“到 12 月 20 日结束”就存 21 日 0 点。

## 隐藏地址（`x:MaskedEmail`，1.2.4 实测）

- 普通用户的默认角色就能增删改查自己的。每人能建几个由 `x:Email` 单例的 `maxMaskedAddresses` 决定（默认 5），超了 `notCreated` 的 `type` 是 `overQuota`。
- 地址由服务器生成：不给 `emailPrefix` 是 `16 位随机.24 位随机@域名`；给了是 `前缀.24 位随机@域名`，后面那段去不掉。前缀只收小写字母、数字和 `_`（带 `.`、`-` 或大写报 `invalidProperties`）。
- `create` 的回应只有 `id` 和 `email`；`get` 把没设的字段写成 `null`。`expiresAt` 建了就不能改。
- 过期的地址服务器不删，还占名额，客户端自己清。
- 投到隐藏地址的邮件进收件人自己的邮箱，`To` 是隐藏地址。按 `to` 过滤的 `Email/query` 走全文索引，刚收到的信要过一阵才搜得到；要马上看到，按 `after`（收信时间）查再在本地比对收件人。

## 本地临时服务器

`scripts/dev-stalwart.sh start` 用恢复模式起一个 Stalwart：

- 只配置数据存储（`{"@type":"RocksDb","path":…}`），环境变量 `STALWART_RECOVERY_MODE=true`、`STALWART_RECOVERY_MODE_PORT`、`STALWART_RECOVERY_MODE_BIND`、`STALWART_RECOVERY_ADMIN=user:pass`。
- 只开一个明文 HTTP 端口，JMAP、OAuth 元数据、动态注册、EventSource 都能用；没有 SMTP。
- `admin` 账号没有邮箱地址，`Identity/get` 为空；`Identity/set` 会返回 `invalidProperties`（“E-mail address not configured for this account.”），所以临时服务器上测不到 `EmailSubmission`。
- `python3 scripts/demo-account.py` 建演示用户 `lin@keel.test` / `keel-demo-pass` 并导入一批邮件（截图用）；`--no-mail` 只建用户（集成测试的 `KEEL_STALWART_USER`）。
- 恢复模式下后台的全文索引不跑，`Email/query` 的 `text`、`from`、`subject` 过滤全部返回空，搜索只能在真实服务器上测。
