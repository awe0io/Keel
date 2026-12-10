import Foundation

/// Chinese for the labels in the server's schema, which only has English.
/// Looked up by the English text; anything missing shows in English. So far
/// this covers the navigation; forms and fields come later (#6, #11).
public enum AdminText {
    public static func zh(_ english: String) -> String {
        table[english] ?? english
    }

    static let table: [String: String] = [
        // The three trees
        "Management": "管理", "Settings": "设置", "Account": "我的账号",
        // Management
        "Dashboard": "概览", "Directory": "目录", "Accounts": "账号", "Groups": "群组", "Resources": "资源",
        "Mailing Lists": "邮件列表", "Tenants": "租户", "Roles": "角色", "OAuth Clients": "OAuth 客户端",
        "Domains": "域名", "DKIM Signatures": "DKIM 签名", "Emails": "邮件", "Queued": "待发队列",
        "History": "历史", "Inbound Delivery": "收信记录", "Outbound Delivery": "发信记录",
        "Delivery tests": "投递测试", "Reports": "报告", "Inbox": "收到的", "Outbox": "发出的",
        "DMARC": "DMARC", "TLS": "TLS", "ARF": "ARF", "Observability": "监控", "Live Tracing": "实时追踪",
        "Logs": "日志", "Tasks": "任务", "Scheduled": "计划中", "Failed": "失败的", "Index Queue": "索引队列",
        "Cluster": "集群", "Actions": "操作",
        // Settings
        "Network": "网络", "General": "通用", "Listeners": "监听端口", "Services": "服务", "HTTP": "HTTP",
        "Security": "安全", "Contact Form": "联系表单", "JMAP": "JMAP", "Limits": "限额", "Push": "推送",
        "WebSocket": "WebSocket", "IMAP": "IMAP", "WebDAV": "WebDAV", "Exchange": "Exchange",
        "Metadata": "元数据", "ASN & GeoIP": "ASN 和地理位置", "DNS": "DNS", "DNS Providers": "DNS 服务商",
        "DNS Resolver": "DNS 解析", "Storage": "存储", "Data Store": "数据存储", "Blob Store": "文件存储",
        "Search Store": "搜索存储", "In-Memory Store": "内存存储", "Tracing Store": "追踪存储",
        "Metrics Store": "指标存储", "Data Retention": "数据保留", "Auto-Expunge": "自动清除",
        "Data Cleanup": "数据清理", "Backup": "备份", "Archiving": "归档", "Telemetry": "遥测", "Cache": "缓存",
        "Authentication": "身份验证", "Directories": "目录服务", "OIDC Provider": "OIDC 提供方",
        "Certificates": "证书", "ACME Providers": "ACME 服务商", "MTA": "MTA", "Session": "会话",
        "Connect Stage": "连接阶段", "EHLO Stage": "EHLO 阶段", "AUTH Stage": "AUTH 阶段",
        "MAIL FROM Stage": "MAIL FROM 阶段", "RCPT TO Stage": "RCPT TO 阶段", "DATA Stage": "DATA 阶段",
        "Extensions": "扩展", "Inbound": "收信", "Sender Authentication": "发件人验证", "MTA-STS": "MTA-STS",
        "Outbound": "发信", "Strategy": "策略", "Routes": "路由", "Connection Strategies": "连接策略",
        "TLS Strategies": "TLS 策略", "Delivery Schedules": "投递计划", "Virtual Queues": "虚拟队列",
        "Rates & Quotas": "速率和配额", "Inbound Rate Limits": "收信限速", "Outbound Rate Limits": "发信限速",
        "Queue Quotas": "队列配额", "DKIM": "DKIM", "SPF": "SPF", "DSN": "退信通知", "Filters": "过滤",
        "Milters": "Milter", "MTA Hooks": "MTA 钩子", "Coordinator": "协调器", "Spam Filter": "反垃圾",
        "Classifier": "分类器", "AI Classifier": "AI 分类器", "Pyzor": "Pyzor", "Rules": "规则",
        "Scores": "分值", "DNSBL": "DNS 黑名单", "Servers": "服务器", "Lists": "名单", "Spam Traps": "垃圾陷阱",
        "Trusted Domains": "可信域名", "URL Redirectors": "链接跳转服务", "Blocked Domains": "屏蔽的域名",
        "File Extensions": "文件扩展名", "Email": "邮件", "Defaults": "默认值",
        "Calendar & Contacts": "日历和通讯录", "Calendar": "日历", "Scheduling": "日程邀请", "Alarms": "提醒",
        "Address Book": "通讯录", "Files & Sharing": "文件和共享", "File Storage": "文件存储",
        "Sharing": "共享", "Sieve": "Sieve", "System Interpreter": "系统解释器", "User Interpreter": "用户解释器",
        "System Scripts": "系统脚本", "User Scripts": "用户脚本", "Blocked IPs": "封禁的 IP",
        "Allowed IPs": "放行的 IP", "Encryption": "加密", "Encryption at Rest": "静态加密", "Gateway": "网关",
        "Key Discovery": "公钥发现", "S/MIME Trust": "S/MIME 信任", "External Public Keys": "外部公钥",
        "Pending Key Changes": "待确认的公钥变更", "Trust Anchors": "信任锚", "Symmetric Keys": "对称密钥",
        "Lookups": "查找表", "HTTP Lists": "HTTP 名单", "Store Lookups": "存储查找",
        "In-Memory Keys": "内存键", "In-Memory Key-Values": "内存键值", "Search": "搜索", "Tracers": "追踪器",
        "Metrics": "指标", "OpenTelemetry": "OpenTelemetry", "Prometheus": "Prometheus", "Webhooks": "Webhook",
        "Alerts": "告警", "Messaging Gateways": "消息网关", "Event Levels": "事件级别",
        "Task Manager": "任务管理", "AI": "AI", "Web Applications": "网页应用", "Branding": "品牌外观",
        "Enterprise": "企业版",
        // Account
        "Credentials": "登录凭据", "Password": "密码", "Passkeys": "通行密钥", "App Passwords": "应用密码",
        "API Keys": "API 密钥", "Connected Applications": "已授权的应用", "Mailboxes": "邮箱",
        "Calendars": "日历", "Address Books": "通讯录", "Filters & Auto-Replies": "过滤和自动回复",
        "Mail Rules": "收信规则", "Blocked Senders": "屏蔽的发件人", "Safe Senders": "信任的发件人",
        "Vacation Response": "自动回复", "Sieve Scripts": "Sieve 脚本", "Masked Addresses": "隐藏地址",
        "Archived Items": "已归档", "Spam Samples": "垃圾邮件样本", "Public Keys": "公钥",
    ]
}
