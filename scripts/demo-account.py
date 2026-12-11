#!/usr/bin/env python3
"""Add a demo user with sample mail to the throwaway Stalwart.

    scripts/dev-stalwart.sh start
    python3 scripts/demo-account.py            # the user and the mail
    python3 scripts/demo-account.py --no-mail  # just the user

The user is 林晓, lin@keel.test / keel-demo-pass, an ordinary account (not the
recovery admin) with the permissions Stalwart gives the default "User" role.
CI signs in with it to take screenshots, so the mail is meant to look like a
real inbox: dates are relative to now, senders and subjects in Chinese, one
HTML newsletter with a remote image, attachments, a thread, folders.

Only the standard library is used, so it runs anywhere Python 3.9+ does.
"""

import base64
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from email.header import Header
from email.utils import format_datetime

BASE = os.environ.get("KEEL_STALWART_URL", "http://127.0.0.1:18890")
ADMIN = os.environ.get("KEEL_STALWART_ADMIN", "admin:keel-dev-pass")
DOMAIN = "keel.test"
NAME, PASSWORD, DISPLAY = "lin", "keel-demo-pass", "林晓"
EMAIL = f"{NAME}@{DOMAIN}"

# Stalwart's default "User" role (crates/common/src/auth/permissions.rs,
# v1.2.4). Recovery mode has no roles configured, so the demo user gets the
# same set directly; then it can do exactly what a real account can.
USER_PERMISSIONS = """
    authenticate authenticateWithAlias interactAi emailSend emailReceive calendarAlarmsSend
    calendarSchedulingSend calendarSchedulingReceive jmapPushSubscriptionGet
    jmapPushSubscriptionCreate jmapPushSubscriptionUpdate jmapPushSubscriptionDestroy
    jmapMailboxGet jmapMailboxChanges jmapMailboxQuery jmapMailboxQueryChanges jmapMailboxCreate
    jmapMailboxUpdate jmapMailboxDestroy jmapThreadGet jmapThreadChanges jmapEmailGet
    jmapEmailChanges jmapEmailQuery jmapEmailQueryChanges jmapEmailCreate jmapEmailUpdate
    jmapEmailDestroy jmapEmailCopy jmapEmailImport jmapEmailParse jmapSearchSnippetGet
    jmapIdentityGet jmapIdentityChanges jmapIdentityCreate jmapIdentityUpdate
    jmapIdentityDestroy jmapEmailSubmissionGet jmapEmailSubmissionChanges
    jmapEmailSubmissionQuery jmapEmailSubmissionQueryChanges jmapEmailSubmissionCreate
    jmapEmailSubmissionUpdate jmapEmailSubmissionDestroy jmapVacationResponseGet
    jmapVacationResponseCreate jmapVacationResponseUpdate jmapVacationResponseDestroy
    jmapSieveScriptGet jmapSieveScriptQuery jmapSieveScriptValidate jmapSieveScriptCreate
    jmapSieveScriptUpdate jmapSieveScriptDestroy jmapPrincipalGet jmapPrincipalQuery
    jmapPrincipalChanges jmapPrincipalQueryChanges jmapPrincipalGetAvailability jmapQuotaGet
    jmapQuotaChanges jmapQuotaQuery jmapQuotaQueryChanges jmapBlobGet jmapBlobCopy
    jmapBlobLookup jmapBlobUpload jmapAddressBookGet jmapAddressBookChanges
    jmapAddressBookCreate jmapAddressBookUpdate jmapAddressBookDestroy jmapContactCardGet
    jmapContactCardChanges jmapContactCardQuery jmapContactCardQueryChanges
    jmapContactCardCreate jmapContactCardUpdate jmapContactCardDestroy jmapContactCardCopy
    jmapContactCardParse jmapFileNodeGet jmapFileNodeChanges jmapFileNodeQuery
    jmapFileNodeQueryChanges jmapFileNodeCreate jmapFileNodeUpdate jmapFileNodeDestroy
    jmapFileNodeCopy jmapShareNotificationGet jmapShareNotificationChanges
    jmapShareNotificationQuery jmapShareNotificationQueryChanges jmapShareNotificationCreate
    jmapShareNotificationUpdate jmapShareNotificationDestroy jmapCalendarGet jmapCalendarChanges
    jmapCalendarCreate jmapCalendarUpdate jmapCalendarDestroy jmapCalendarEventGet
    jmapCalendarEventChanges jmapCalendarEventQuery jmapCalendarEventQueryChanges
    jmapCalendarEventCreate jmapCalendarEventUpdate jmapCalendarEventDestroy
    jmapCalendarEventCopy jmapCalendarEventParse jmapCalendarEventNotificationGet
    jmapCalendarEventNotificationQuery jmapParticipantIdentityGet jmapParticipantIdentityChanges
    jmapParticipantIdentityCreate jmapParticipantIdentityUpdate jmapParticipantIdentityDestroy
    jmapCoreEcho jmapMetadataGet jmapMetadataSet jmapMetadataPrivate imapAuthenticate imapAclGet
    imapAclSet imapMyRights imapListRights imapAppend imapCapability imapId imapCopy imapMove
    imapCreate imapDelete imapEnable imapExpunge imapFetch imapIdle imapList imapLsub
    imapNamespace imapRename imapSearch imapSort imapSelect imapExamine imapStatus imapStore
    imapSubscribe imapThread imapMetadataGet imapMetadataSet imapMetadataPrivate
    pop3Authenticate pop3List pop3Uidl pop3Stat pop3Retr pop3Dele sieveAuthenticate
    sieveListScripts sieveSetActive sieveGetScript sievePutScript sieveDeleteScript
    sieveRenameScript sieveCheckScript sieveHaveSpace davSyncCollection davExpandProperty
    davPrincipalAcl davPrincipalList davPrincipalMatch davPrincipalSearch
    davPrincipalSearchPropSet davFilePropFind davFilePropPatch davFileGet davFileMkCol
    davFileDelete davFilePut davFileCopy davFileMove davFileLock davFileAcl davCardPropFind
    davCardPropPatch davCardGet davCardMkCol davCardDelete davCardPut davCardCopy davCardMove
    davCardLock davCardAcl davCardQuery davCardMultiGet davCalPropFind davCalPropPatch davCalGet
    davCalMkCol davCalDelete davCalPut davCalCopy davCalMove davCalLock davCalAcl davCalQuery
    davCalMultiGet davCalFreeBusyQuery sysAccountPasswordGet sysAccountPasswordUpdate
    sysAccountSettingsGet sysAccountSettingsUpdate sysApiKeyGet sysApiKeyCreate sysApiKeyUpdate
    sysApiKeyDestroy sysApiKeyQuery sysAppPasswordGet sysAppPasswordCreate sysAppPasswordUpdate
    sysAppPasswordDestroy sysAppPasswordQuery sysArchivedItemGet sysArchivedItemUpdate
    sysArchivedItemDestroy sysArchivedItemQuery sysBlockedSenderGet sysBlockedSenderCreate
    sysBlockedSenderDestroy sysBlockedSenderQuery sysCalendarSettingsGet
    sysCalendarSettingsUpdate sysMailRuleGet sysMailRuleCreate sysMailRuleUpdate
    sysMailRuleDestroy sysMailRuleQuery sysMaskedEmailGet sysMaskedEmailCreate
    sysMaskedEmailUpdate sysMaskedEmailDestroy sysMaskedEmailQuery sysOAuthGrantGet
    sysOAuthGrantDestroy sysOAuthGrantQuery sysPasskeyGet sysPasskeyCreate sysPasskeyUpdate
    sysPasskeyDestroy sysPasskeyQuery sysPublicKeyGet sysPublicKeyCreate sysPublicKeyUpdate
    sysPublicKeyDestroy sysPublicKeyQuery sysSafeSenderGet sysSafeSenderCreate
    sysSafeSenderDestroy sysSafeSenderQuery sysSpamTrainingSampleGet
    sysSpamTrainingSampleDestroy sysSpamTrainingSampleQuery
""".split()

NOW = datetime.now(timezone.utc).replace(second=0, microsecond=0)
ME = f"{DISPLAY} <{EMAIL}>"
CHEN = "陈默 <chen.mo@example.org>"
ZHOU = "周宁 <zhou.ning@example.org>"
WANG = "王芳 <wang.fang@example.org>"


def auth(credentials):
    return "Basic " + base64.b64encode(credentials.encode()).decode()


def http(method, path, body=None, credentials=ADMIN, content_type="application/json"):
    data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
    req = urllib.request.Request(BASE + path, data=data, method=method)
    req.add_header("Authorization", auth(credentials))
    if data is not None:
        req.add_header("Content-Type", content_type)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as err:
        return err.code, err.read()


def jmap(calls, credentials=ADMIN, using=("urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail")):
    status, raw = http("POST", "/jmap/", {"using": list(using), "methodCalls": calls}, credentials)
    if status != 200:
        sys.exit(f"JMAP request failed ({status}): {raw.decode(errors='replace')}")
    responses = json.loads(raw)["methodResponses"]
    for name, args, _ in responses:
        if name == "error" or args.get("notCreated") or args.get("notUpdated"):
            sys.exit(f"{calls[0][0]} failed: {json.dumps(args, ensure_ascii=False)}")
    return [args for _, args, _ in responses]


def admin(calls):
    return jmap(calls, using=("urn:ietf:params:jmap:core", "urn:stalwart:jmap"))


def admin_account():
    status, raw = http("GET", "/jmap/session")
    if status != 200:
        sys.exit(f"No Stalwart at {BASE} ({status}). Run scripts/dev-stalwart.sh start first.")
    return next(iter(json.loads(raw)["accounts"]))


def ensure_user():
    account = admin_account()
    domains = admin([["x:Domain/get", {"accountId": account, "ids": None, "properties": ["name"]}, "d"]])[0]
    domain = next((d["id"] for d in domains["list"] if d["name"] == DOMAIN), None)
    if domain is None:
        created = admin([["x:Domain/set", {"accountId": account, "create": {"d": {"name": DOMAIN}}}, "d"]])
        domain = created[0]["created"]["d"]["id"]
    users = admin([["x:Account/get", {"accountId": account, "ids": None, "properties": ["name"]}, "a"]])[0]
    if any(u["name"] == NAME for u in users["list"]):
        return False
    user = {
        "@type": "User",
        "name": NAME,
        "domainId": domain,
        "description": DISPLAY,
        "locale": "zh-CN",
        "credentials": {"0": {"@type": "Password", "secret": PASSWORD}},
        "permissions": {
            "@type": "Merge",
            "enabledPermissions": {p: True for p in USER_PERMISSIONS},
            "disabledPermissions": {},
        },
    }
    admin([["x:Account/set", {"accountId": account, "create": {"u": user}}, "u"]])
    return True


# --- Sample mail -----------------------------------------------------------


def png(width, height, rgb):
    """A plain-colour PNG, small enough to inline."""
    import struct
    import zlib

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    row = b"\x00" + bytes(rgb) * width
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(row * height))
        + chunk(b"IEND", b"")
    )


def message(sender, subject, when, text, to=ME, cc=None, html=None, attachments=(), msgid=None, replying=None):
    from email import policy
    from email.message import EmailMessage

    m = EmailMessage(policy=policy.SMTP)
    m["From"] = sender
    m["To"] = to
    if cc:
        m["Cc"] = cc
    m["Subject"] = subject
    m["Date"] = format_datetime(when)
    m["Message-ID"] = f"<{msgid or abs(hash((sender, subject, when)))}@demo.keel.test>"
    if replying:
        m["In-Reply-To"] = f"<{replying[-1]}@demo.keel.test>"
        m["References"] = " ".join(f"<{r}@demo.keel.test>" for r in replying)
    m.set_content(text)
    if html:
        m.add_alternative(html, subtype="html")
    for name, content_type, data in attachments:
        maintype, subtype = content_type.split("/")
        m.add_attachment(data, maintype=maintype, subtype=subtype, filename=name)
    return m.as_bytes()


NEWSLETTER_HTML = """\
<html><body style="margin:0;font-family:-apple-system,Helvetica,sans-serif;color:#1c1c1e">
<table width="100%" cellpadding="0" cellspacing="0"><tr><td align="center">
<table width="560" cellpadding="0" cellspacing="0" style="max-width:560px">
<tr><td><img src="https://example.com/keel/weekly-12.png" width="560" height="200" alt="Keel 周报"
 style="display:block;width:100%;height:auto;background:#e5f1ff"></td></tr>
<tr><td style="padding:24px 20px 8px"><h1 style="font-size:24px;margin:0">Keel 周报 · 第 12 期</h1></td></tr>
<tr><td style="padding:0 20px;font-size:16px;line-height:1.6">
<p>这周发生了三件事：</p>
<ol>
<li><b>推送更省电。</b>前台用 EventSource，状态变化合并成一次刷新。</li>
<li><b>草稿不丢。</b>连不上服务器时先存在设备上，连上后自动补传。</li>
<li><b>远程图片默认不加载。</b>就像你现在看到的这封。</li>
</ol>
<p><a href="https://example.com/keel/weekly-12">在浏览器里看</a> · <a href="https://example.com/unsubscribe">退订</a></p>
</td></tr></table></td></tr></table></body></html>
"""


def sample_mail():
    """(key, rfc822, mailbox role or folder, keywords, received)."""
    thread = ["plan-1", "plan-2", "plan-3"]
    yield "plan-1", message(
        CHEN, "周五的发布计划", NOW - timedelta(hours=26),
        "晓，\n\n周五下午三点发 1.2。发之前我们再过一遍回归测试，重点看草稿补传和推送重连。\n\n"
        "有问题今天之内告诉我。\n\n陈默\n",
        cc=ZHOU, msgid=thread[0],
    ), "inbox", {"$seen": True}, NOW - timedelta(hours=26)
    yield "plan-2", message(
        ME, "Re: 周五的发布计划", NOW - timedelta(hours=25),
        "好的。回归测试我明天上午跑完，结果发群里。\n\n> 周五下午三点发 1.2。\n",
        to=CHEN, cc=ZHOU, msgid=thread[1], replying=thread[:1],
    ), "sent", {"$seen": True}, NOW - timedelta(hours=25)
    yield "plan-3", message(
        ZHOU, "Re: 周五的发布计划", NOW - timedelta(minutes=35),
        "测试都过了。发布说明我写好了，放在共享文件夹里，你们看一眼有没有要改的。\n\n周宁\n",
        to=f"{ME}, {CHEN}", msgid=thread[2], replying=thread[:2],
    ), "inbox", {}, NOW - timedelta(minutes=35)
    yield "weekly", message(
        "Keel 周报 <weekly@example.com>", "Keel 周报 · 第 12 期", NOW - timedelta(hours=2),
        "这周发生了三件事：推送更省电、草稿不丢、远程图片默认不加载。\n", html=NEWSLETTER_HTML,
    ), "inbox", {}, NOW - timedelta(hours=2)
    yield "bill", message(
        "账单中心 <billing@example.net>", "你的 12 月账单", NOW - timedelta(hours=5),
        "你好，\n\n12 月账单已出，共 ¥128.00，详见附件。\n",
        attachments=[("12月账单.pdf", "application/pdf", b"%PDF-1.4\n% demo bill\n")],
    ), "inbox", {"$seen": True, "$flagged": True}, NOW - timedelta(hours=5)
    yield "hike", message(
        WANG, "周末去爬山吗？", NOW - timedelta(days=1, hours=3),
        "周六早上八点，香山东门见？天气预报说是晴天。\n\n芳\n", msgid="hike-1",
    ), "inbox", {"$seen": True}, NOW - timedelta(days=1, hours=3)
    yield "hike-re", message(
        ME, "Re: 周末去爬山吗？", NOW - timedelta(days=1, hours=2),
        "去！我带水和三明治。\n", to=WANG, msgid="hike-2", replying=["hike-1"],
    ), "sent", {"$seen": True}, NOW - timedelta(days=1, hours=2)
    yield "design", message(
        CHEN, "设计稿第二版", NOW - timedelta(days=2, hours=1),
        "第二版改了邮件列表的行高和未读圆点的位置，截图在附件里。\n",
        attachments=[("邮件列表-v2.png", "image/png", png(120, 80, (0, 122, 255)))],
    ), "inbox", {"$seen": True}, NOW - timedelta(days=2, hours=1)
    yield "build", message(
        "构建机器人 <ci@example.dev>", "构建通过：keel #128", NOW - timedelta(days=3, hours=4),
        "main 分支的第 128 次构建通过，用时 6 分 12 秒。\n",
    ), "inbox", {"$seen": True}, NOW - timedelta(days=3, hours=4)
    yield "parcel", message(
        "快递助手 <notice@example.cn>", "你的包裹已签收", NOW - timedelta(days=5, hours=6),
        "你的包裹已由前台代收。如有疑问请回复这封邮件。\n",
    ), "inbox", {"$seen": True}, NOW - timedelta(days=5, hours=6)
    yield "books", message(
        "李雷 <li.lei@example.org>", "读书会 12 月书单", NOW - timedelta(days=9),
        "这个月读《设计心理学》，月底周日下午一起聊。\n",
    ), "inbox", {"$seen": True}, NOW - timedelta(days=9)
    yield "review", message(
        ZHOU, "接口文档评审", NOW - timedelta(days=4, hours=2),
        "JMAP 推送那一节我加了重连的时序图，评审放在周四上午。\n",
    ), "Keel", {}, NOW - timedelta(days=4, hours=2)
    yield "onboarding", message(
        "人事 <hr@example.org>", "入职资料", NOW - timedelta(days=20),
        "欢迎加入。入职资料见附件，签好后发回给我。\n",
        attachments=[("入职须知.pdf", "application/pdf", b"%PDF-1.4\n% demo\n")],
    ), "archive", {"$seen": True}, NOW - timedelta(days=20)
    yield "draft", message(
        ME, "Q1 规划", NOW - timedelta(hours=4),
        "周宁，\n\nQ1 想先做三件事：多账号、休假回复、英文界面。\n", to=ZHOU,
    ), "drafts", {"$seen": True, "$draft": True}, NOW - timedelta(hours=4)
    yield "spam", message(
        "幸运抽奖 <winner@spam.example>", "恭喜你获得 iPhone 一台", NOW - timedelta(days=1),
        "点击链接领取。\n",
    ), "junk", {}, NOW - timedelta(days=1)


def seed_mail():
    me = f"{EMAIL}:{PASSWORD}"
    status, raw = http("GET", "/jmap/session", credentials=me)
    if status != 200:
        sys.exit(f"Could not sign in as {EMAIL} ({status}): {raw.decode(errors='replace')}")
    account = next(iter(json.loads(raw)["accounts"]))
    mailboxes = jmap([["Mailbox/get", {"accountId": account, "ids": None}, "m"]], me)[0]["list"]
    if any(m.get("totalEmails") for m in mailboxes):
        print("The demo mailbox already has mail; leaving it as it is.")
        return
    boxes = {m["role"]: m["id"] for m in mailboxes if m.get("role")}
    created = jmap([[
        "Mailbox/set",
        {"accountId": account, "create": {
            "archive": {"name": "Archive", "role": "archive"},
            "projects": {"name": "项目"},
        }},
        "c",
    ], [
        "Mailbox/set",
        {"accountId": account, "create": {"keel": {"name": "Keel", "parentId": "#projects"}}},
        "k",
    ]], me)
    boxes["archive"] = created[0]["created"]["archive"]["id"]
    boxes["Keel"] = created[1]["created"]["keel"]["id"]

    emails = {}
    for key, data, box, keywords, received in sample_mail():
        status, raw = http("POST", f"/jmap/upload/{account}/", data, me, "message/rfc822")
        if status not in (200, 201):
            sys.exit(f"Upload failed ({status}): {raw!r}")
        emails[key] = {
            "blobId": json.loads(raw)["blobId"],
            "mailboxIds": {boxes[box]: True},
            "keywords": keywords,
            "receivedAt": received.strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
    jmap([["Email/import", {"accountId": account, "emails": emails}, "i"]], me)
    print(f"Imported {len(emails)} messages for {EMAIL}.")
    seed_masked(account, me, boxes["inbox"])


def seed_masked(account, me, inbox):
    """Two lasting masked addresses, and a temporary one (a day, so it
    outlasts a screenshot run) with a sign-up code sent to it."""
    using = ("urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail", "urn:stalwart:jmap")
    expires = (datetime.now(timezone.utc) + timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
    created = jmap([["x:MaskedEmail/set", {"accountId": account, "create": {
        "forum": {"description": "论坛注册", "emailPrefix": "forum"},
        "shop": {"description": "网购", "emailPrefix": "shop"},
        "temp": {"description": "临时邮箱", "emailPrefix": "calm_otter27", "expiresAt": expires},
    }}, "c"]], me, using)[0]["created"]
    temp = created["temp"]["email"]
    code = message(
        "Notion <notify@mail.notion.example>", "Your Notion signup code", datetime.now(timezone.utc),
        "Here is your login code: 482913\n\nIt expires in 10 minutes.\n", to=temp)
    status, raw = http("POST", f"/jmap/upload/{account}/", code, me, "message/rfc822")
    if status not in (200, 201):
        sys.exit(f"Upload failed ({status}): {raw!r}")
    jmap([["Email/import", {"accountId": account, "emails": {"code": {
        "blobId": json.loads(raw)["blobId"], "mailboxIds": {inbox: True}, "keywords": {},
    }}}, "i"]], me)
    print(f"Made masked addresses for {EMAIL}; the temporary one is {temp}.")


def main():
    created = ensure_user()
    print(f"{'Created' if created else 'Found'} {DISPLAY} <{EMAIL}> / {PASSWORD} at {BASE}.")
    if "--no-mail" not in sys.argv[1:]:
        seed_mail()


if __name__ == "__main__":
    main()
