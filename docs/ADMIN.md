# 管理后台

目标：Stalwart 网页管理界面里有的功能，Keel 里都要有，管理员用手机就能管服务器。

## 做法：照服务器给的界面描述生成页面

- Stalwart 1.2 的官方 WebUI 不是逐页手写的：服务器在 `/api/schema` 给出一份完整的界面描述，WebUI 照着它画出所有页面。Keel 用同一份描述生成原生 SwiftUI 页面，也不逐页手写。
- 这样一次就覆盖 170 多个对象、近 3000 个字段。服务器升级后多出来的设置，Keel 不发新版也能显示和修改。
- 少数常用、值得做得更好用的地方单独写原生页面：休假回复、收信规则、应用密码已经有了，以后可能加域名的 DNS 记录和邮件队列。其余全部走通用页面。

## 数据来源（v1.2.4 实测）

- `GET /api/schema`
  - 要登录（Basic 或 Bearer 都行），普通用户也能拿到。
  - 先返回 302，跳到 `/api/schema/<哈希>`。那个地址返回 gzip 压缩的 JSON（约 200 KB，解压后 1.2 MB），带 `cache-control: immutable`。
  - 按哈希地址缓存到磁盘，地址不变就不用重新下载。
  - 社区版服务器给的也是完整版描述，含企业版字段。
- `GET /api/account`：返回 `{"permissions": [...], "edition": "community", "locale": "zh-CN"}`。
  - `permissions` 是小驼峰的权限名单。临时服务器上 admin 有 668 项，普通用户 260 项。
  - `locale` 是账号设置的语言。
- 读写全走 JMAP：方法是 `x:<对象>/get|set|query`，能力是 `urn:stalwart:jmap`。
  - 单例对象的 id 是 `singleton`。
  - `query` 支持 `filter`、`sort`、`position`、`limit`，返回 `ids`，可以和 `get` 用回引串在一个请求里。
- 值的约定：
  - 时长（`duration`）以毫秒存。
  - 大小（`size`）以字节存。
  - `List<T>` 是以序号字符串为键的对象（`{"0": …}`），集合是 `{"值": true}`。
  - 读到的密钥是 `****`。没改就不提交，原样提交会把真密钥覆盖掉。
- 补丁：
  - 支持 JSON 指针路径，比如 `"dkimManagement/selectorTemplate"`、`"rateLimit/count"`。值里带 `****` 时只提交改过的子路径。
  - **指向 `@type` 的路径会被悄悄忽略**。换了变体要把整个对象提交。
  - 列表（`{"0": …}`）的序号是位置：一次补丁里 `"列表/0": null` 删掉第一项，其他项不挪；存完后服务器重新从 0 编号。所以 Keel 改列表时保留各项原来的序号，新项用最大序号加一；每次存完重新读一遍，拿服务器的新编号。删了列表项马上保存；列表的序号只要有缺口（删掉的项还没存上，或存了还没读回新编号），这个列表就不能再改、也不能点进某一项（不然改动会落到错的序号上）。这个锁由列表页按自己的序号判断，不靠表单传下来的状态，保存失败、重新打开时也照样锁着（服务器读回的列表总是从 0 连续编号，所以缺口只会是自己删出来的）；一直存不上可以放弃修改。新建的对象整体提交，删项时直接重排序号，不上锁。删列表项的保存如果没收到回答（断网、服务器出错，不是明确拒绝），不知道服务器删没删，就不能重发同一个补丁（服务器已重排的话会删掉下一项）：先停下等重新读取，其他修改留着读回后再存，删除要重新做一次。存完读不回来（新编号、服务器生成的密钥都不知道）就停下，等重新读取，期间的修改留着，读回后再存。含密钥的列表不能调整顺序（换序要整个提交，会把 `****` 当成密钥存进去）。
- `x:Action` 只能新建（只有 `sysActionCreate`，没有读权限）。新建就是执行，返回结果。
- 应用密码和 API 密钥新建时返回一次 `secret`。
- 标准 JMAP 对象（Mailbox、Calendar、SieveScript 这些）也出现在描述里，但不走 `x:` 方法。Keel 只通用地画 `x:` 对象；标准对象要有原生页面才显示（自动回复、收信规则、应用密码已有原生页面）。

## 描述的结构

| 键 | 内容 |
| --- | --- |
| `layouts` | 三棵导航树：Management（服务器管理）、Settings（服务器设置）、Account（我的账号）。节点分 container 和 link，见下方说明 |
| `objects` | 174 个对象，`type` 分三种，见下方说明。`permissionPrefix` 加上 `Get`、`Create`、`Update`、`Destroy`、`Query` 就是对应操作要的权限 |
| `schemas` | 对象对应的字段表。`multiple` 类型的对象有多个变体，用 `@type` 区分，例如 Account 分 User / Group / Resource；新建时先选变体 |
| `fields` | 每个属性的类型、说明、`update` 和 `enterprise`。`update` 的取值见下方说明 |
| `forms` | 分节的表单：字段的显示名、占位符；map 类型字段还有 `keyLabel` 和 `valueLabel` |
| `lists` | 列表页的标题、列、过滤条件、固定过滤 `filtersStatic`、行标题字段 `labelProperty`、单条操作 `itemActions`、批量操作 `massActions` |
| `enums` | 枚举值和显示名 |
| `dashboards` | 11 页仪表盘，每一格写明指标、聚合方式和显示格式 |

- `layouts` 里 link 的 `viewName` 可以指向四种东西：
  - 管理对象，例如 `x:Domain`
  - 视图，例如 `x:Account/User`
  - 标准 JMAP 对象：`Mailbox`、`VacationResponse`、`SieveScript`
  - 自定义组件：`CustomComponent/Dashboard`、`LiveTracing`、`LiveDelivery`
- `objects` 的 `type`：
  - `object` 有列表页和详情页。
  - `singleton` 只有一张表单。
  - `view` 是另一个对象的子集：要么是列表加上固定过滤，要么是单例表单的一部分。
- `fields` 的 `update`：
  - `mutable` 随时可改。
  - `immutable` 只能新建时填。
  - `serverSet` 只读。

## 字段类型和控件

| 类型（格式） | 控件 |
| --- | --- |
| `string`：`string`、`uri`、`emailAddress`、`ipAddress`、`ipNetwork`、`socketAddress` | 单行输入，按格式选键盘、做校验 |
| `string`：`text`、`html`、`sieve` | 单独的多行编辑页，Sieve 用等宽字体 |
| `string`：`secret`、`secretText` | 密码输入框，显示“已设置”，只有改了才提交 |
| `string`：`color`、`image` | 颜色选择；图片用 `blobId` 上传 |
| `number`：`integer`、`unsignedInteger`、`float` | 数字输入 |
| `number`：`duration` | 数值加单位（秒、分、时、天），换算成毫秒 |
| `number`：`size` | 数值加单位（KB、MB、GB），换算成字节 |
| `boolean` | 开关 |
| `enum` | 选择器 |
| `set` | 可增删的标签列表 |
| `map` | 键值对列表 |
| `objectId` | 选另一个对象，按那个对象列表的 `labelProperty` 显示 |
| `object` | 进下一级表单；多变体的先选类型 |
| `objectList` | 有序列表，每一项是一张子表单 |
| `utcDateTime` | 日期时间 |
| `blobId` | 上传或下载 |

条件表达式（`x:Expression`，126 处）是普通的嵌套对象：`match` 是若干条 `if` → `then`，最后是 `else`，都是字符串。用通用控件就能编辑，以后可以再做成更直观的样子。

## 自定义组件

通用页面画不了下面这些，要单独写：

- **仪表盘**（`DashboardView`，后台首页“概况”和全部设置里的 `CustomComponent/Dashboard`，企业版）：格子全照 schema 的 `dashboards`。概览页用 `items`（stat、chart、headline、ranking），其余页只有 `cards`（当 stat）和 `charts`。历史数据 `x:Metric/query` + `get`，filter 是 `timestampIsGreaterThanOrEqual`、`timestampIsLessThanOrEqual`、`metric: [...]`、可选 `nodeId`；样本是 `{@type: Counter|Gauge|Histogram, metric, count, sum, nodeId, timestamp}`，生产上每小时一个，Histogram 的单位是毫秒。实时数据 `GET /api/live/metrics?interval=30&metrics=a,b`，直接带登录凭据，SSE `event: metrics`，没有 `nodeId`（来自应答的那个节点）。聚合（`MetricMath`）：Counter 相加（`avg` 取平均），Histogram 取 Σsum/Σcount，Gauge 每个节点取最后或平均，`node` 范围节点相加、`cluster` 取最大；按小时读数的 Gauge 落在更窄的桶里时沿用上一个值。权限：历史要 `sysMetricQuery` + `sysMetricGet`，实时要 `liveMetrics`，只有一种时另一种格子不显示。手机上：标题菜单分组切页，右上角选时段（24 小时 24 桶、7 天 56、30 天 60、90 天 90）和节点，数字两列，图表、比例、排行各占一行；没写 `polarity` 的环比用中性色。
- **实时追踪**（`LiveTracingView`，“排查问题”和 `CustomComponent/LiveTracing`，企业版，权限 `liveTracing`）：`GET /api/live/tracing?filter=<关键字>&<Key>=<值>`，直接带登录凭据；`event: ping` 是心跳，`event: trace` 的 data 是事件数组 `{event, timestamp, keyValues}`，`keyValues` 是以 "0"、"1"… 为键的对象（嵌套的 List、Event 也是），值带 `@type`（String、UnsignedInt、Integer、Boolean、Float、UTCDateTime、Duration、IpAddr、List、Event、Null）。很大的 UnsignedInt（spanId）可能是字符串。筛选键取 `Key` 枚举，事件名和说明取 `EventType` 枚举（中文说明来自网页后台的中文表）。最多留 1000 条，每 0.3 秒刷一次界面，能暂停滚动；进后台就停。样例见 `Fixtures/live_tracing.txt`。
- **投递测试**（`DeliveryTestView`，后台首页“排查问题”和全部设置里的 `CustomComponent/LiveDelivery`）：`GET /api/live/delivery/<域名或地址>?timeout=<秒>`，直接带登录凭据（`/api/token/delivery` 换来的临时令牌只是给不能带请求头的网页 EventSource 用的）。权限 `liveDeliveryTest`。返回 SSE，每帧 `data: [{"type": "mxLookupStart", …}]`，最后 `{"type":"completed"}`；`timeout` 是每次连接的超时，IPv4 的 25 端口不通时要等满它才换 IPv6。目标不合法时是 400 加 problem JSON。`DeliveryReport` 把 `…Start` 和随后的 `…Success / …Error / …NotFound` 合成一步；测地址要 `rcptToSuccess` 才算能投递，测域名到 `ehloSuccess`。真实数据见 `Fixtures/live_delivery.txt`。
- **域名的 DNS 记录**（`DomainDNSView`）：`x:Domain` 的只读字段 `dnsZoneFile` 是服务器按当前设置生成的整份区域文件（`name. IN TYPE data`，TXT 可能是多段引号）。`DNSZone.parse` 解析，按用途分组；域名详情页最上面一行和列表长按的“查看区域文件”（`x:Domain/DomainZone`）都进这一页。
- **非文字的列表筛选**（`AdminFilterBar`）：列表 `filters` 里 enum、objectId、date、integer 做成搜索栏下的一排胶囊。写法照网页后台（`listFilter.ts`）：enum、objectId 直接 `{字段: 值}`；date、integer 加后缀 `IsGreaterThan`、`IsGreaterThanOrEqual`、`IsLessThan`、`IsLessThanOrEqual`。列表已经固定的字段、没权限或企业版的对象（`memberTenantId` → `x:Tenant`）不出胶囊。
- **动作**（`x:Action`）：重载设置、重载证书、重载封禁列表、DMARC 排查、垃圾邮件分类测试、清缓存、暂停 / 恢复队列。`x:Action/set` 一创建就执行，结果在 `created` 里。这一项通用页面能画，结果展示要专门做。

接口细节动手时在临时服务器上核实，补进这份文档。

## 权限和版本

- 入口：账号的 `accountCapabilities` 里有 `urn:stalwart:jmap` 才显示管理后台。OAuth 登录的令牌要带 `urn:stalwart:oauth:scope:full` 才有这项（见 `docs/STALWART.md`）；旧版 Keel 登录、令牌只有邮件权限的，入口那一行先引导再授权一次。
- 每个链接看 `permissionPrefix + "Get"` 在不在 `/api/account` 的权限里。没有可见链接的分组整组隐藏。
  - 普通用户一般只剩“我的账号”这一棵：设置、密码、通行密钥、应用密码、API 密钥、已授权应用、收信规则、黑白名单、休假回复、Sieve、隐藏地址、归档、垃圾邮件样本、公钥。
- 新建、修改、删除按钮按对应权限显示。
- 社区版上隐藏 `enterprise: true` 的字段和对象。
- 不让管理员把自己锁在外面（`AdminSelf`）。Stalwart 自己不拦：1.2.4 上实测，管理员能删掉自己的账号，也能把自己的角色改成普通用户、把权限改成 `Inherit`，之后手机上就改不回来了。
  - 会话里的账号 id 就是 `x:Account` 的 id（`sharesItsIdWithItsAdminAccount` 测着）。打开后台时读自己的 `domainId`、`roles.roleIds`、`memberGroupIds`、`memberTenantId`（企业版；社区版上是 null），再读所在群组和租户的 `roles.roleIds`，再顺着角色的 `roleIds` 一层层往下读，直到没有新的（`AdminSelf.load`）。读不到（普通用户、恢复模式的管理员）就只护着账号本身。
  - 不能删：自己的账号、自己所在的群组、自己的域名、自己的租户、自己用着的自定义角色（直接给的、群组给的、租户给的、别的角色带进来的都算）。自己的租户的 `roles`、`permissions` 也锁着。列表里没有删除，详情页的删除按钮变灰，下面写原因；批量删除跳过它们，并说明留下了几项。
  - 只读：自己账号的 `roles`、`permissions`、`memberGroupIds`、`domainId`（换了域名，新域名要等重新打开后台才受保护，干脆不让改）；自己所在群组的 `roles`、`permissions`；自己用着的角色的 `enabledPermissions`、`disabledPermissions`、`roleIds`。分组下面写一句为什么。
- 改错就会连不上服务器的设置留给网页后台，Keel 里不显示（`AdminAccess.webOnly`）：
  - 网络设置、监听、网络服务；HTTP 和 HTTP 安全；JMAP 限制、推送、WebSocket。
  - 数据、文件、内存存储；登录、目录、OIDC；TLS 证书和 ACME；集群；自动封禁 IP。
  - 封禁和放行名单留着，被封的地址可以在手机上放出来。
  - 设置首页底部说明这些要去网页后台改。从别的页面跳到这几页时，显示同样的说明。

## 中文

描述只有英文。Keel 附一份中文对照表（`KeelKit/Sources/KeelAdmin/Resources/admin-zh.json`，约 4,500 条），按英文原文查，查不到就显示英文。

- 描述一读到就整体换成中文（`AdminSchema.inChinese()`，在 `AdminModel.load()` 里，不占主线程）：表单和分组标题、字段名、示例、列表标题和列、过滤、操作、枚举、变体。页面直接用，不再各自查表。
- 导航树不换，页面上用 `AdminText.navigation` 查：同一个词在导航里和字段里意思不同，比如顶层的 "Account" 是「我的账号」，字段里的 Account 是「账号」。
- 语言区域（`Locale`）用系统的中文名（zh-CN 是「中文（中国）」），时区保留 IANA 名字。说明文字（description、explanation）页面上不显示，没翻。
- 对照表里也收了中英相同的条目（型号、地址示例、数字），`coversEveryLabel` 拿真实描述检查每个会显示的词都在表里。Stalwart 升级加了新词，这个测试会列出来，补进表里就行。
- 用词：blob 统一叫 Blob（「文件存储」是网盘那一项）；mailbox 叫邮件夹；权限列表按「对象：查看 / 创建 / 修改 / 删除 / 查询」和「某某设置：查看 / 修改」。

## 分阶段

1. **引擎**（KeelKit）：
   - 解码描述，按哈希缓存，按权限过滤。
   - 通用的 `x:` 读写：分页、`patch` 更新、只提交改过的字段。
   - 值的格式化和校验。
   - 测试：用真实描述做测试数据；在临时服务器上跑集成测试，覆盖新建、修改、删除和单例。
2. **页面**：
   - 导航树。
   - 列表：搜索、过滤、分页、滑动删除、批量操作。
   - 详情表单，覆盖全部字段类型。
   - 单例表单。
   - 新建（先选变体）。
   - 截图测试覆盖几页有代表性的。
3. 自定义组件：动作结果、投递测试、域名 DNS 记录；企业版的仪表盘、实时追踪。
4. 中文对照表（已做）。
