# Keel 临时邮箱 API 和 MCP

把 Keel 的临时邮箱开放给 App 以外用：脚本、自动化测试、AI 智能体都能随手建一个会过期的地址，收验证码，用完作废。一个服务同时提供：

- **REST API**：`/v1/…`，JSON。
- **MCP**：HTTP（`/mcp`，Streamable HTTP，无状态）和 stdio 两种接法。

它直连 Stalwart 的 JMAP，不存邮件、不建数据库。规则和 App 完全一样（同一批地址、同一个“临时邮箱”文件夹）：在这里建的地址 App 里也看得到，反过来也一样。

- 地址是 Stalwart 的隐藏地址（`x:MaskedEmail`），带过期时间，描述是“临时邮箱”。服务器生成，形如 `calm_otter27.a7tfuufyk12wqdhc0f3zbpfp@example.com`。
- 收到的信从收件箱移进“临时邮箱”文件夹，不挤占正常邮件。
- 作废地址时，它收到的信一起进废纸篓。过期超过一小时的地址在下次新建地址时清掉（它们还占名额，默认每人 5 个）；只读的请求不删东西。
- **只能读发给临时邮箱的信**。账号里别的邮件，这个接口读不到。

要求：Node 20 以上，Stalwart 1.2 以上，账号有隐藏地址权限（Stalwart 默认的 User 角色就有）。

## 先建一个应用密码

在 Keel 的“设置 → 应用密码”（或 Stalwart 网页后台）新建一个，比如叫“临时邮箱 API”。下面的“密码”都指它；开了两步验证的账号只能用应用密码。不用了就在那里吊销，马上失效。

## 运行

### 直接用 Node（没有依赖，不用 `npm install`）

```sh
cd tempmail
KEEL_STALWART_URL=https://mail.example.com node bin/keel-tempmail.js serve
```

### Docker

```sh
docker run -d --name keel-tempmail -p 127.0.0.1:8787:8787 \
  -e KEEL_STALWART_URL=https://mail.example.com \
  ghcr.io/awe0io/keel-tempmail
```

镜像在每次合到 main 且改到 `tempmail/` 时发布（amd64 和 arm64）。

对外开放时放在 HTTPS 反向代理后面（Caddy、Nginx 都行），凭据在请求头里，不要走明文。等验证码的请求最长挂 5 分钟，代理的读超时要放到 310 秒以上（Nginx 的 `proxy_read_timeout` 默认只有 60 秒）。

### 设置（环境变量）

| 变量 | 说明 |
| --- | --- |
| `KEEL_STALWART_URL` | 必填。Stalwart 的地址，例如 `https://mail.example.com` |
| `HOST`、`PORT` | 监听地址，默认 `127.0.0.1:8787`（Docker 镜像里是 `0.0.0.0`） |
| `KEEL_USER`、`KEEL_PASSWORD` | 账号和应用密码。stdio 模式必填；HTTP 模式只在配了 `KEEL_API_TOKEN` 时用 |
| `KEEL_API_TOKEN` | 可选。设了以后，`Authorization: Bearer <这个值>` 就代表上面那个账号，调用方拿不到真正的密码。至少 24 个字符，例如 `openssl rand -hex 24` |
| `KEEL_ALLOWED_ORIGINS` | 可选。允许从浏览器网页调用的来源，逗号分隔，例如 `https://app.example.com`。不设时带 `Origin` 头的请求（网页发的）一律 403，脚本和智能体不带这个头，不受影响 |

## 鉴权

每个请求带自己的凭据，服务原样转给 Stalwart，所以一个服务可以给很多账号用：

- `Authorization: Basic base64(账号:应用密码)`（curl 里就是 `-u 账号:应用密码`）
- `Authorization: Bearer <Stalwart 的 OAuth 访问令牌>`（要带 `urn:stalwart:oauth:scope:full`，否则管不了隐藏地址）
- `Authorization: Bearer <KEEL_API_TOKEN>`（配了固定令牌时）

配了 `KEEL_API_TOKEN` 后，这台服务只给那一个账号用：别的凭据（包括对不上的令牌）直接回 401，不转给 Stalwart。

Stalwart 会封禁反复登录失败的 IP，而所有调用方共用这台服务的 IP。所以被拒过的凭据 15 分钟内不再转给 Stalwart（直接回 401），10 分钟里失败满 5 次就暂停尝试新凭据（回 429），24 小时内登录成功过的凭据（包括会话 10 分钟到期后续期）不受影响。

## REST API

成功返回 JSON；出错返回 `{"error": {"code": "…", "message": "…"}}` 和对应的状态码。地址可以用 `id`，也可以直接用邮箱地址（记得 URL 编码）。

| 请求 | 作用 |
| --- | --- |
| `POST /v1/addresses` `{"minutes": 15}` | 新建，有效期 1–1440 分钟，默认 15。返回 201 |
| `GET /v1/addresses` | 列出（新的在前）；`?expired=false` 不要已过期的 |
| `GET /v1/addresses/{地址}` | 一个地址 |
| `DELETE /v1/addresses/{地址}` | 作废，收到的信进废纸篓 |
| `GET /v1/addresses/{地址}/messages` | 收到的信（新的在前），每封带识别出的 `code`；`?since=ISO 时间` 只看之后的 |
| `GET /v1/addresses/{地址}/code?wait=60` | 最新的验证码。`wait` 最多等几秒（0–300，默认 0 不等），等不到返回 `{"code": null}`；`since` 同上 |
| `GET /v1/messages/{邮件 id}` | 一封信的全文：`text`（HTML 信会转成文本）、`html`、`attachments`、`code` |
| `GET /health` | 不用鉴权，看服务在不在 |

地址的样子：

```json
{
  "id": "b",
  "email": "calm_otter27.a7tfuufyk12wqdhc0f3zbpfp@example.com",
  "createdAt": "2026-12-12T09:30:00Z",
  "expiresAt": "2026-12-12T09:45:00Z",
  "expired": false
}
```

一次注册的完整流程：

```sh
API=https://tempmail.example.com
AUTH="lin@example.com:app_xxxxxxxx"

# 建地址
ADDR=$(curl -s -u "$AUTH" -X POST "$API/v1/addresses" -d '{"minutes":10}' | jq -r .email)
echo "$ADDR"                        # 填进要注册的网站

# 等验证码，最多 2 分钟
curl -s -u "$AUTH" "$API/v1/addresses/$ADDR/code?wait=120" | jq -r .code

# 用完作废
curl -s -u "$AUTH" -X DELETE "$API/v1/addresses/$ADDR"
```

验证码识别和 App 用的是同一套规则（中英日韩的“验证码 / code / OTP”等，4–8 位数字或字母数字混合，`123 456`、`9921-3345` 会去掉分隔），预览里没有时会读全文再找。

## MCP

工具：

| 工具 | 作用 |
| --- | --- |
| `create_temp_address` | 新建（`minutes`，默认 15） |
| `list_temp_addresses` | 列出 |
| `list_temp_messages` | 一个地址收到的信（`address`，可选 `since`） |
| `read_temp_message` | 读一封信的全文（`message_id`） |
| `wait_for_temp_code` | 等验证码（`address`，`timeout_seconds` 默认 60、最多 300，可选 `since`） |
| `discard_temp_address` | 作废（`address`） |

`address` 填 id 或邮箱地址都行。要等“重新发送”的新码，把 `since` 设成点重发之前的时间，不然会拿到旧码。

### stdio（本机的 MCP 客户端，推荐）

不用起服务，客户端自己拉起进程。Claude Code：

```sh
claude mcp add keel-tempmail \
  -e KEEL_STALWART_URL=https://mail.example.com \
  -e KEEL_USER=lin@example.com \
  -e KEEL_PASSWORD=app_xxxxxxxx \
  -- node /path/to/Keel/tempmail/bin/keel-tempmail.js mcp
```

Codex（`~/.codex/config.toml`）：

```toml
[mcp_servers.keel-tempmail]
command = "node"
args = ["/path/to/Keel/tempmail/bin/keel-tempmail.js", "mcp"]
env = { KEEL_STALWART_URL = "https://mail.example.com", KEEL_USER = "lin@example.com", KEEL_PASSWORD = "app_xxxxxxxx" }
```

用 `mcpServers` JSON 的客户端（Claude Desktop、Cursor、Gemini CLI 等）：

```json
{
  "mcpServers": {
    "keel-tempmail": {
      "command": "node",
      "args": ["/path/to/Keel/tempmail/bin/keel-tempmail.js", "mcp"],
      "env": {
        "KEEL_STALWART_URL": "https://mail.example.com",
        "KEEL_USER": "lin@example.com",
        "KEEL_PASSWORD": "app_xxxxxxxx"
      }
    }
  }
}
```

也可以用镜像：`"command": "docker", "args": ["run", "-i", "--rm", "-e", "KEEL_STALWART_URL", "-e", "KEEL_USER", "-e", "KEEL_PASSWORD", "ghcr.io/awe0io/keel-tempmail", "mcp"]`。

### HTTP（服务跑在服务器上）

地址是 `https://tempmail.example.com/mcp`，请求头带凭据。Claude Code：

```sh
claude mcp add --transport http keel-tempmail https://tempmail.example.com/mcp \
  --header "Authorization: Bearer <KEEL_API_TOKEN>"
```

（或 `Authorization: Basic …`，同 REST。）

暂不支持在 MCP 客户端里弹浏览器走 OAuth 登录：Stalwart 的匿名动态注册只收 `http://127.0.0.1/…` 这种回环回调，客户端常用的 `http://localhost:…` 和 `https://…` 回调都会被拒。所以只认请求头的连接（例如 claude.ai 网页版的自定义连接器）现在接不上。

## 开发

```sh
npm test                         # 单元测试；没设 KEEL_STALWART_URL 时跳过连服务器的测试

../scripts/dev-stalwart.sh start
python3 ../scripts/demo-account.py --no-mail
KEEL_STALWART_URL=http://127.0.0.1:18890 npm test   # 加上连真实 Stalwart 的测试
```

- `src/code.js` 是 `KeelKit/Sources/KeelCore/TempMail.swift` 里 `VerificationCode` 的移植，两边一起改，测试用例也一样（`test/code.test.js` ↔ `TempMailTests.findsTheCode`）。
- 地址、文件夹、清理的规则跟着 App（`App/Views/TempMailViews.swift`、`App/Models/AccountModel.swift`）。改了 App 那边，这里也要跟上。
- CI：`.github/workflows/tempmail.yml`，Linux 上起临时 Stalwart 跑全部测试，再构建镜像；合到 main 时推到 GHCR。
