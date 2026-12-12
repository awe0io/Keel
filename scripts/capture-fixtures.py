#!/usr/bin/env python3
"""Seed the throwaway Stalwart with sample mail and record real responses.

Run `scripts/dev-stalwart.sh start` first. The script writes JSON (and one raw
EventSource capture) into KeelKit/Tests/JMAPTests/Fixtures/. Decoding tests
read those files, so the models are checked against what Stalwart really
sends rather than against hand-written guesses.

Only the standard library is used, so it runs anywhere Python 3.9+ does.
"""

import base64
import gzip
import json
import os
import socket
import sys
import threading
import time
import urllib.error
import urllib.request
from email.utils import format_datetime
from datetime import datetime, timedelta, timezone

BASE = os.environ.get("KEEL_STALWART_URL", "http://127.0.0.1:18890")
USER, PASSWORD = os.environ.get("KEEL_STALWART_ADMIN", "admin:keel-dev-pass").split(":", 1)
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "KeelKit", "Tests", "KeelKitTests", "Fixtures")

AUTH = "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()
USING = [
    "urn:ietf:params:jmap:core",
    "urn:ietf:params:jmap:mail",
    "urn:ietf:params:jmap:submission",
    "urn:ietf:params:jmap:vacationresponse",
    "urn:ietf:params:jmap:quota",
]
NOW = datetime(2026, 12, 10, 9, 30, tzinfo=timezone.utc)


def http(method, path, body=None, content_type="application/json", auth=True):
    url = path if path.startswith("http") else BASE + path
    data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method)
    if auth:
        req.add_header("Authorization", AUTH)
    if data is not None:
        req.add_header("Content-Type", content_type)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as err:
        return err.code, err.read()


def jmap(*calls, using=USING):
    status, raw = http("POST", "/jmap/", {"using": using, "methodCalls": list(calls)})
    if status != 200:
        sys.exit(f"JMAP request failed ({status}): {raw.decode(errors='replace')}")
    return json.loads(raw)


HOSTNAME = socket.gethostname()


def scrub(text):
    """Keep the capturing machine's name out of the committed fixtures."""
    return text.replace(HOSTNAME, "keel-dev") if HOSTNAME else text


def save(name, value):
    path = os.path.join(OUT, name)
    with open(path, "w", encoding="utf-8") as fh:
        if isinstance(value, (bytes, str)):
            fh.write(scrub(value.decode() if isinstance(value, bytes) else value))
        else:
            fh.write(scrub(json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True)) + "\n")
    print("wrote", os.path.relpath(path, ROOT))


def rfc822(headers, body):
    lines = [f"{k}: {v}" for k, v in headers]
    return ("\r\n".join(lines) + "\r\n\r\n" + body.replace("\n", "\r\n")).encode()


def date(hours_ago):
    return format_datetime(NOW - timedelta(hours=hours_ago))


PNG_1PX = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
)


def sample_messages():
    plan = rfc822(
        [
            ("From", "Alice Chen <alice@example.org>"),
            ("To", "Keel Tester <tester@example.org>"),
            ("Subject", "=?UTF-8?B?" + base64.b64encode("周五的发布计划".encode()).decode() + "?="),
            ("Date", date(30)),
            ("Message-ID", "<plan-1@example.org>"),
            ("MIME-Version", "1.0"),
            ("Content-Type", "text/plain; charset=utf-8"),
            ("Content-Transfer-Encoding", "8bit"),
        ],
        "你好，\n\n周五下午三点发布 1.2，记得先跑一遍回归测试。\n\nAlice\n",
    )
    reply = rfc822(
        [
            ("From", "Bob Li <bob@example.net>"),
            ("To", "Alice Chen <alice@example.org>"),
            ("Cc", "Keel Tester <tester@example.org>"),
            ("Subject", "=?UTF-8?B?" + base64.b64encode("Re: 周五的发布计划".encode()).decode() + "?="),
            ("Date", date(26)),
            ("Message-ID", "<plan-2@example.net>"),
            ("In-Reply-To", "<plan-1@example.org>"),
            ("References", "<plan-1@example.org>"),
            ("MIME-Version", "1.0"),
            ("Content-Type", "text/plain; charset=utf-8"),
        ],
        "收到，回归测试我来跑。\n\n> 周五下午三点发布 1.2，记得先跑一遍回归测试。\n",
    )
    newsletter = rfc822(
        [
            ("From", "Stalwart Labs <news@example.com>"),
            ("To", "tester@example.org"),
            ("Subject", "Stalwart 1.2 is out"),
            ("Date", date(5)),
            ("Message-ID", "<news-1@example.com>"),
            ("List-Unsubscribe", "<https://example.com/unsubscribe>"),
            ("MIME-Version", "1.0"),
            ("Content-Type", 'multipart/alternative; boundary="alt"'),
        ],
        "--alt\n"
        "Content-Type: text/plain; charset=utf-8\n\n"
        "Stalwart 1.2 brings faster search.\n\n"
        "--alt\n"
        'Content-Type: multipart/related; boundary="rel"\n\n'
        "--rel\n"
        "Content-Type: text/html; charset=utf-8\n\n"
        '<html><body style="font-family:sans-serif"><h1>Stalwart 1.2</h1>'
        '<p><img src="cid:logo@example.com" alt="logo"> Faster search.</p>'
        '<p><img src="https://example.com/track.png" width="1" height="1"></p>'
        '<p><a href="https://example.com/notes">Release notes</a></p>'
        "<script>alert(1)</script></body></html>\n\n"
        "--rel\n"
        "Content-Type: image/png\n"
        "Content-ID: <logo@example.com>\n"
        "Content-Disposition: inline; filename=logo.png\n"
        "Content-Transfer-Encoding: base64\n\n"
        f"{PNG_1PX}\n\n"
        "--rel--\n\n"
        "--alt--\n",
    )
    invoice = rfc822(
        [
            ("From", "Billing <billing@example.net>"),
            ("To", "tester@example.org"),
            ("Subject", "Invoice for December"),
            ("Date", date(2)),
            ("Message-ID", "<invoice-12@example.net>"),
            ("MIME-Version", "1.0"),
            ("Content-Type", 'multipart/mixed; boundary="mix"'),
        ],
        "--mix\n"
        "Content-Type: text/plain; charset=utf-8\n\n"
        "Your invoice is attached.\n\n"
        "--mix\n"
        'Content-Type: application/pdf; name="invoice-december.pdf"\n'
        'Content-Disposition: attachment; filename="invoice-december.pdf"\n'
        "Content-Transfer-Encoding: base64\n\n"
        + base64.b64encode(b"%PDF-1.4\n% fake invoice\n").decode()
        + "\n\n--mix--\n",
    )
    spam = rfc822(
        [
            ("From", "Prize Team <winner@spam.example>"),
            ("To", "tester@example.org"),
            ("Subject", "You have won"),
            ("Date", date(1)),
            ("Message-ID", "<spam-1@spam.example>"),
            ("Content-Type", "text/plain; charset=utf-8"),
        ],
        "Click here to claim.\n",
    )
    return plan, reply, newsletter, invoice, spam


def upload(account, data, content_type="message/rfc822"):
    status, raw = http("POST", f"/jmap/upload/{account}/", data, content_type)
    if status not in (200, 201):
        sys.exit(f"upload failed ({status}): {raw!r}")
    return json.loads(raw)


def capture_eventsource(account, seconds, trigger):
    """Read the raw EventSource stream while `trigger` changes something."""
    url = f"{BASE}/jmap/eventsource/?types=*&closeafter=no&ping=30"
    req = urllib.request.Request(url, headers={"Authorization": AUTH, "Accept": "text/event-stream"})
    chunks = []

    def reader():
        try:
            with urllib.request.urlopen(req, timeout=seconds + 5) as resp:
                end = time.time() + seconds
                while time.time() < end:
                    line = resp.readline()
                    if not line:
                        break
                    chunks.append(line)
        except Exception as err:  # the timeout ends the capture
            chunks.append(f": capture ended ({type(err).__name__})\n".encode())

    t = threading.Thread(target=reader, daemon=True)
    t.start()
    time.sleep(1)
    trigger()
    t.join(seconds + 6)
    return b"".join(chunks)


def main():
    os.makedirs(OUT, exist_ok=True)

    status, raw = http("GET", "/jmap/session")
    if status != 200:
        sys.exit(f"No Stalwart at {BASE} ({status}). Run scripts/dev-stalwart.sh start first.")
    session = json.loads(raw)
    save("session.json", session)
    account = session["primaryAccounts"]["urn:ietf:params:jmap:mail"]

    # Without credentials Stalwart still answers with a session: capabilities
    # (including the Stalwart version) but no accounts. Discovery uses it.
    save("session_anonymous.json", json.loads(http("GET", "/jmap/session", auth=False)[1]))
    bad = urllib.request.Request(BASE + "/jmap/session", headers={"Authorization": "Basic YWRtaW46d3Jvbmc="})
    try:
        urllib.request.urlopen(bad, timeout=10)
    except urllib.error.HTTPError as err:
        save("problem_unauthorized.json", json.loads(err.read()))
    save("oauth_metadata.json", json.loads(http("GET", "/.well-known/oauth-authorization-server", auth=False)[1]))
    status, raw = http(
        "POST",
        "/auth/register",
        {
            "client_name": "Keel",
            "redirect_uris": ["one.darker.keel:/oauth/callback"],
            "token_endpoint_auth_method": "none",
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "scope": "openid urn:ietf:params:oauth:scope:mail",
        },
        auth=False,
    )
    save("oauth_register.json", json.loads(raw))
    status, raw = http(
        "POST",
        "/auth/register",
        {"client_name": "Keel", "redirect_uris": ["keel://oauth"], "token_endpoint_auth_method": "none"},
        auth=False,
    )
    save("oauth_register_error.json", json.loads(raw))

    mailboxes = jmap(["Mailbox/get", {"accountId": account, "ids": None}, "m"])
    save("mailbox_get.json", mailboxes)
    by_role = {m["role"]: m["id"] for m in mailboxes["methodResponses"][0][1]["list"] if m.get("role")}
    mailbox_state = mailboxes["methodResponses"][0][1]["state"]

    # Seed: create an Archive mailbox the way the app does on first archive.
    created = jmap(
        ["Mailbox/set", {"accountId": account, "create": {"archive": {"name": "Archive", "role": "archive"}}}, "c"]
    )
    save("mailbox_set_create.json", created)
    by_role["archive"] = created["methodResponses"][0][1]["created"]["archive"]["id"]

    plan, reply, newsletter, invoice, spam = sample_messages()
    blob = upload(account, plan)
    save("upload.json", blob)
    imports = {}
    for key, data, role, keywords, hours in [
        ("plan", plan, "inbox", {"$seen": True}, 30),
        ("reply", reply, "inbox", {}, 26),
        ("newsletter", newsletter, "inbox", {}, 5),
        ("invoice", invoice, "inbox", {"$flagged": True}, 2),
        ("spam", spam, "junk", {}, 1),
    ]:
        b = blob if key == "plan" else upload(account, data)
        imports[key] = {
            "blobId": b["blobId"],
            "mailboxIds": {by_role[role]: True},
            "keywords": keywords,
            "receivedAt": (NOW - timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
    imported = jmap(["Email/import", {"accountId": account, "emails": imports}, "i"])
    save("email_import.json", imported)
    ids = {k: v["id"] for k, v in imported["methodResponses"][0][1]["created"].items()}

    list_properties = [
        "id", "blobId", "threadId", "mailboxIds", "keywords", "size", "receivedAt",
        "from", "to", "cc", "subject", "preview", "hasAttachment", "sentAt",
    ]
    listing = jmap(
        [
            "Email/query",
            {
                "accountId": account,
                "filter": {"inMailbox": by_role["inbox"]},
                "sort": [{"property": "receivedAt", "isAscending": False}],
                "collapseThreads": True,
                "position": 0,
                "limit": 50,
                "calculateTotal": True,
            },
            "q",
        ],
        [
            "Email/get",
            {
                "accountId": account,
                "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                "properties": list_properties,
            },
            "g",
        ],
        [
            "Thread/get",
            {"accountId": account, "#ids": {"resultOf": "g", "name": "Email/get", "path": "/list/*/threadId"}},
            "t",
        ],
    )
    save("email_query_list.json", listing)
    email_state = listing["methodResponses"][1][1]["state"]

    body_properties = [
        "id", "blobId", "threadId", "mailboxIds", "keywords", "size", "receivedAt", "messageId",
        "inReplyTo", "references", "sender", "from", "to", "cc", "bcc", "replyTo", "subject",
        "sentAt", "hasAttachment", "preview", "bodyValues", "textBody", "htmlBody", "attachments",
    ]
    full = jmap(
        [
            "Email/get",
            {
                "accountId": account,
                "ids": [ids["newsletter"], ids["invoice"], ids["plan"]],
                "properties": body_properties,
                "bodyProperties": ["partId", "blobId", "size", "name", "type", "charset", "disposition", "cid"],
                "fetchHTMLBodyValues": True,
                "fetchTextBodyValues": True,
                "maxBodyValueBytes": 262144,
            },
            "b",
        ]
    )
    save("email_get_body.json", full)

    thread_id = next(
        e["threadId"] for e in listing["methodResponses"][1][1]["list"] if e["id"] in (ids["plan"], ids["reply"])
    )
    save("thread_get.json", jmap(["Thread/get", {"accountId": account, "ids": [thread_id]}, "t"]))

    # Updates: read, flag, move, and one that fails.
    updated = jmap(
        [
            "Email/set",
            {
                "accountId": account,
                "update": {
                    ids["reply"]: {"keywords/$seen": True},
                    ids["newsletter"]: {
                        f"mailboxIds/{by_role['inbox']}": None,
                        f"mailboxIds/{by_role['archive']}": True,
                    },
                    "zzzzzz": {"keywords/$flagged": True},
                },
            },
            "s",
        ]
    )
    save("email_set_update.json", updated)
    save(
        "email_changes.json",
        jmap(["Email/changes", {"accountId": account, "sinceState": email_state, "maxChanges": 256}, "c"]),
    )
    save(
        "mailbox_changes.json",
        jmap(["Mailbox/changes", {"accountId": account, "sinceState": mailbox_state, "maxChanges": 256}, "c"]),
    )
    save(
        "email_changes_bad_state.json",
        jmap(["Email/changes", {"accountId": account, "sinceState": "not-a-state", "maxChanges": 256}, "c"]),
    )

    # Spam training the Stalwart way: into Junk with $junk.
    save(
        "email_set_junk.json",
        jmap(
            [
                "Email/set",
                {
                    "accountId": account,
                    "update": {
                        ids["invoice"]: {
                            "mailboxIds": {by_role["junk"]: True},
                            "keywords/$junk": True,
                            "keywords/$notjunk": None,
                        }
                    },
                },
                "s",
            ]
        ),
    )

    # Search.
    save(
        "email_search.json",
        jmap(
            [
                "Email/query",
                {
                    "accountId": account,
                    "filter": {"text": "回归测试"},
                    "sort": [{"property": "receivedAt", "isAscending": False}],
                    "collapseThreads": True,
                    "limit": 50,
                },
                "q",
            ],
            [
                "SearchSnippet/get",
                {
                    "accountId": account,
                    "filter": {"text": "回归测试"},
                    "#emailIds": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                },
                "s",
            ],
        ),
    )

    # Identities and sending.
    save("identity_get.json", jmap(["Identity/get", {"accountId": account, "ids": None}, "i"]))
    identity = jmap(
        [
            "Identity/set",
            {"accountId": account, "create": {"me": {"name": "Keel Tester", "email": "tester@example.org"}}},
            "i",
        ]
    )
    save("identity_set.json", identity)
    identity_id = (identity["methodResponses"][0][1].get("created") or {}).get("me", {}).get("id")
    draft = {
        "mailboxIds": {by_role["drafts"]: True},
        "keywords": {"$draft": True, "$seen": True},
        "from": [{"name": "Keel Tester", "email": "tester@example.org"}],
        "to": [{"name": "Alice Chen", "email": "alice@example.org"}],
        "subject": "Re: 周五的发布计划",
        "inReplyTo": ["plan-1@example.org"],
        "references": ["plan-1@example.org"],
        "textBody": [{"partId": "text", "type": "text/plain"}],
        "bodyValues": {"text": {"value": "好的，周五见。\n\n> 周五下午三点发布 1.2"}},
    }
    calls = [["Email/set", {"accountId": account, "create": {"draft": draft}}, "d"]]
    if identity_id:
        calls.append(
            [
                "EmailSubmission/set",
                {
                    "accountId": account,
                    "create": {"send": {"identityId": identity_id, "emailId": "#draft"}},
                    "onSuccessUpdateEmail": {
                        "#send": {
                            f"mailboxIds/{by_role['drafts']}": None,
                            f"mailboxIds/{by_role['sent']}": True,
                            "keywords/$draft": None,
                        }
                    },
                },
                "s",
            ]
        )
    save("email_send.json", jmap(*calls))

    save("quota_get.json", jmap(["Quota/get", {"accountId": account, "ids": None}, "q"]))
    save("vacation_get.json", jmap(["VacationResponse/get", {"accountId": account, "ids": None}, "v"]))
    save("error_unknown_method.json", jmap(["Nope/get", {"accountId": account}, "x"]))

    def trigger():
        jmap(["Email/set", {"accountId": account, "update": {ids["plan"]: {"keywords/$flagged": True}}}, "f"])

    save("eventsource.txt", capture_eventsource(account, 4, trigger))

    capture_admin()
    capture_mail_rules()
    capture_masked_emails()
    capture_sent_lookup()
    capture_admin_self()


def capture_admin():
    """The admin schema and what an admin and an ordinary user may do.

    /api/schema redirects to a content-addressed URL serving gzip; urllib
    follows the redirect (keeping the Authorization header) but does not
    unzip. The schema is written compact: it is 1.2 MB as it is.
    """
    status, raw = http("GET", "/api/schema")
    if status != 200:
        sys.exit(f"/api/schema failed ({status})")
    if raw[:2] == b"\x1f\x8b":
        raw = gzip.decompress(raw)
    save("admin_schema.json", json.dumps(json.loads(raw), ensure_ascii=False, separators=(",", ":"), sort_keys=True))
    save("admin_account.json", json.loads(http("GET", "/api/account")[1]))
    user = os.environ.get("KEEL_STALWART_USER", "lin@keel.test:keel-demo-pass")
    req = urllib.request.Request(BASE + "/api/account")
    req.add_header("Authorization", "Basic " + base64.b64encode(user.encode()).decode())
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            save("admin_account_user.json", json.loads(resp.read()))
    except urllib.error.HTTPError as err:
        print(f"skipped admin_account_user.json ({err.code}): run scripts/demo-account.py --no-mail first")


def capture_mail_rules():
    """x:MailRule/get as the demo user returns it: one rule Keel can edit
    and three it can only switch on and off (a forward, two tests, another
    keyword). The rules are removed again afterwards."""
    user = os.environ.get("KEEL_STALWART_USER", "lin@keel.test:keel-demo-pass")
    auth = "Basic " + base64.b64encode(user.encode()).decode()

    def call(*calls):
        req = urllib.request.Request(
            BASE + "/jmap/",
            data=json.dumps({"using": USING + ["urn:stalwart:jmap"], "methodCalls": list(calls)}).encode(),
            method="POST")
        req.add_header("Authorization", auth)
        req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read())

    req = urllib.request.Request(BASE + "/jmap/session")
    req.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            session = json.loads(resp.read())
    except urllib.error.HTTPError as err:
        print(f"skipped mail_rules.json ({err.code}): run scripts/demo-account.py --no-mail first")
        return
    account = session["primaryAccounts"]["urn:ietf:params:jmap:mail"]
    boxes = call(["Mailbox/get", {"accountId": account, "ids": None, "properties": ["role"]}, "m"])
    archive = next((b["id"] for b in boxes["methodResponses"][0][1]["list"] if b.get("role") == "archive"), None)
    archive = archive or boxes["methodResponses"][0][1]["list"][0]["id"]

    def rule(name, position, match_any=None, actions=None):
        base_actions = {"addKeywords": {"$seen": True}, "moveTo": {archive: True}}
        base_actions.update(actions or {})
        return {
            "name": name, "isEnabled": True, "position": position,
            "conditions": {
                "matchAll": {"0": {"@type": "From", "operator": "contains", "values": {"billing@example.net": True}}},
                "matchAny": match_any or {}, "matchNone": {},
            },
            "actions": base_actions,
        }

    created = call(["x:MailRule/set", {"accountId": account, "create": {
        "simple": rule("账单进归档", 0),
        "forward": rule("账单转给会计", 1, actions={"redirect": {"addresses": {"accounts@example.net": True}}}),
        "twoTests": rule("带附件的账单", 2, match_any={"0": {"@type": "HasAttachment"}}),
        "keyword": rule("账单标为重要", 3, actions={"addKeywords": {"$important": True}}),
    }}, "c"])["methodResponses"][0][1]
    if created.get("notCreated"):
        sys.exit(f"could not make the sample rules: {created['notCreated']}")
    ids = [created["created"][key]["id"] for key in ("simple", "forward", "twoTests", "keyword")]
    got = call(["x:MailRule/get", {"accountId": account, "ids": ids}, "g"])
    save("mail_rules.json", got)
    call(["x:MailRule/set", {"accountId": account, "destroy": ids}, "d"])


def capture_masked_emails():
    """x:MaskedEmail/get as the demo user reads it: one lasting address made
    with only a description, one temporary address made disabled, and one
    made with nothing at all, to see what the server leaves out. The
    addresses are removed again afterwards."""
    user = os.environ.get("KEEL_STALWART_USER", "lin@keel.test:keel-demo-pass")
    auth = "Basic " + base64.b64encode(user.encode()).decode()

    def call(*calls):
        req = urllib.request.Request(
            BASE + "/jmap/",
            data=json.dumps({"using": USING + ["urn:stalwart:jmap"], "methodCalls": list(calls)}).encode(),
            method="POST")
        req.add_header("Authorization", auth)
        req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read())

    req = urllib.request.Request(BASE + "/jmap/session")
    req.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            session = json.loads(resp.read())
    except urllib.error.HTTPError as err:
        print(f"skipped masked_emails.json ({err.code}): run scripts/demo-account.py --no-mail first")
        return
    account = session["primaryAccounts"]["urn:ietf:params:jmap:mail"]
    expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 86_400))
    created = call(["x:MaskedEmail/set", {"accountId": account, "create": {
        "lasting": {"description": "论坛注册"},
        "temporary": {"description": "收验证码", "expiresAt": expires, "enable": False},
        "bare": {},
    }}, "c"])["methodResponses"][0][1]
    if created.get("notCreated"):
        sys.exit(f"could not make the sample addresses: {created['notCreated']}")
    save("masked_email_set.json", {"methodResponses": [["x:MaskedEmail/set", created, "c"]]})
    ids = [created["created"][key]["id"] for key in ("lasting", "temporary", "bare")]
    got = call(["x:MaskedEmail/get", {"accountId": account, "ids": ids}, "g"])
    save("masked_emails.json", got)
    call(["x:MaskedEmail/set", {"accountId": account, "destroy": ids}, "d"])


def capture_sent_lookup():
    """How a retry finds a message whose send got no answer, read the way
    Keel reads it: the newest of Sent and Drafts with their Message-IDs.
    The demo user sends one message with a Message-ID of its own; a copy
    with the same Message-ID stays in Drafts (an earlier try that was saved
    but not submitted), next to an unrelated draft. Removed afterwards."""
    user = os.environ.get("KEEL_STALWART_USER", "lin@keel.test:keel-demo-pass")
    auth = "Basic " + base64.b64encode(user.encode()).decode()

    def call(*calls):
        req = urllib.request.Request(
            BASE + "/jmap/", data=json.dumps({"using": USING, "methodCalls": list(calls)}).encode(), method="POST")
        req.add_header("Authorization", auth)
        req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read())

    req = urllib.request.Request(BASE + "/jmap/session")
    req.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            session = json.loads(resp.read())
    except urllib.error.HTTPError as err:
        print(f"skipped email_sent_lookup.json ({err.code}): run scripts/demo-account.py --no-mail first")
        return
    account = session["primaryAccounts"]["urn:ietf:params:jmap:mail"]
    boxes = call(["Mailbox/get", {"accountId": account, "ids": None}, "m"])["methodResponses"][0][1]["list"]
    role = {box.get("role"): box["id"] for box in boxes}
    identity = call(["Identity/get", {"accountId": account, "ids": None}, "i"])["methodResponses"][0][1]["list"][0]

    def draft(subject, message_id=None):
        email = {
            "mailboxIds": {role["drafts"]: True},
            "keywords": {"$draft": True, "$seen": True},
            "from": [{"email": identity["email"]}],
            "to": [{"email": identity["email"]}],
            "subject": subject,
            "textBody": [{"partId": "text", "type": "text/plain"}],
            "bodyValues": {"text": {"value": subject}},
        }
        if message_id:
            email["messageId"] = [message_id]
        return email

    made = call(
        ["Email/set", {"accountId": account, "create": {
            "leftover": draft("重试前存下的副本", "retry-1@keel.test"),
            "other": draft("别的草稿"),
        }}, "d"],
        ["Email/set", {"accountId": account, "create": {"sent": dict(
            draft("重试", "retry-1@keel.test"),
            cc=[{"name": "Alice Chen", "email": "alice@example.org"}],
            bodyValues={"text": {"value": "第一行\n第二行\n"}},
        )}}, "e"],
        ["EmailSubmission/set", {
            "accountId": account,
            "create": {"send": {"identityId": identity["id"], "emailId": "#sent"}},
            "onSuccessUpdateEmail": {"#send": {
                f"mailboxIds/{role['drafts']}": None, f"mailboxIds/{role['sent']}": True, "keywords/$draft": None,
            }},
        }, "s"],
    )["methodResponses"]
    ids = [made[0][1]["created"][key]["id"] for key in ("leftover", "other")] + [made[1][1]["created"]["sent"]["id"]]
    found = call(
        ["Email/query", {
            "accountId": account,
            "filter": {"operator": "OR", "conditions": [{"inMailbox": role["sent"]}, {"inMailbox": role["drafts"]}]},
            "sort": [{"property": "receivedAt", "isAscending": False}],
            "limit": 50,
        }, "c0"],
        ["Email/get", {
            "accountId": account,
            "#ids": {"resultOf": "c0", "name": "Email/query", "path": "/ids"},
            "properties": ["id", "mailboxIds", "messageId"],
        }, "c1"],
    )
    found["mailboxes"] = {"sent": role["sent"], "drafts": role["drafts"]}
    found["made"] = dict(zip(("leftover", "other", "sent"), ids))
    save("email_sent_lookup.json", found)
    # The sent copy as Keel reads it back to tell whether it is the message
    # as written (`MailService.isSame`): Email.fullProperties and bodies.
    full = [
        "id", "blobId", "threadId", "mailboxIds", "keywords", "size", "receivedAt", "messageId", "inReplyTo",
        "references", "sender", "from", "to", "cc", "bcc", "replyTo", "subject", "sentAt", "hasAttachment",
        "preview", "bodyValues", "textBody", "htmlBody", "attachments",
    ]
    save("email_sent_copy.json", call(["Email/get", {
        "accountId": account, "ids": [ids[2]], "properties": full,
        "bodyProperties": ["partId", "blobId", "size", "name", "type", "charset", "disposition", "cid"],
        "fetchHTMLBodyValues": True, "fetchTextBodyValues": True, "maxBodyValueBytes": 1_000_000,
    }, "c0"]))
    call(["Email/set", {"accountId": account, "destroy": ids}, "x"])


def capture_admin_forbidden():
    """An account without admin rights reading the account list, as the
    admin reads what an account stands on: Stalwart answers with a
    `forbidden` method error. Needs scripts/demo-account.py --no-mail."""
    user = os.environ.get("KEEL_STALWART_USER", "lin@keel.test:keel-demo-pass")
    auth = "Basic " + base64.b64encode(user.encode()).decode()
    req = urllib.request.Request(BASE + "/jmap/session")
    req.add_header("Authorization", auth)
    with urllib.request.urlopen(req, timeout=30) as resp:
        account = json.loads(resp.read())["primaryAccounts"]["urn:ietf:params:jmap:mail"]
    body = {"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"], "methodCalls": [
        ["x:Account/get", {"accountId": account, "ids": [account], "properties": ["domainId", "id"]}, "a"]]}
    req = urllib.request.Request(BASE + "/jmap/", data=json.dumps(body).encode(), method="POST")
    req.add_header("Authorization", auth)
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as resp:
        save("admin_forbidden.json", json.loads(resp.read()))


def capture_admin_self():
    """What an account's rights stand on, as the admin reads it: a user with
    a role of its own, in a group whose role extends another role. Read the
    way Keel reads them (account, then groups, then roles), then removed."""
    using = ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"]
    account = next(iter(json.loads(http("GET", "/jmap/session")[1])["accounts"]))

    def call(*calls):
        responses = jmap(*calls, using=using)
        for name, args, _ in responses["methodResponses"]:
            if name == "error" or args.get("notCreated") or args.get("notDestroyed"):
                sys.exit(f"admin_self: {json.dumps(args, ensure_ascii=False)}")
        return responses

    def created(response, key):
        return response["methodResponses"][0][1]["created"][key]["id"]

    domains = call(["x:Domain/get", {"accountId": account, "ids": None, "properties": ["name"]}, "d"])
    domain = domains["methodResponses"][0][1]["list"][0]["id"]
    # Accounts with a built-in role (the demo user): no role objects.
    builtin = call(["x:Account/get", {"accountId": account, "ids": None,
                    "properties": ["domainId", "roles", "memberGroupIds"]}, "a"])
    audit = created(call(["x:Role/set", {"accountId": account, "create": {"r": {
        "description": "审计", "enabledPermissions": {"sysDomainGet": True}}}}, "r"]), "r")
    ops = created(call(["x:Role/set", {"accountId": account, "create": {"r": {
        "description": "运维", "roleIds": {audit: True}}}}, "r"]), "r")
    duty = created(call(["x:Role/set", {"accountId": account, "create": {"r": {
        "description": "值班", "enabledPermissions": {"sysAccountGet": True}}}}, "r"]), "r")
    group = created(call(["x:Account/set", {"accountId": account, "create": {"g": {
        "@type": "Group", "name": "ops", "domainId": domain,
        "roles": {"@type": "Custom", "roleIds": {ops: True}}}}}, "g"]), "g")
    user = created(call(["x:Account/set", {"accountId": account, "create": {"u": {
        "@type": "User", "name": "chief", "domainId": domain,
        "roles": {"@type": "Custom", "roleIds": {duty: True}}, "memberGroupIds": {group: True}}}}, "u"]), "u")
    save("admin_self.json", {
        "builtin": builtin,
        "account": call(["x:Account/get", {"accountId": account, "ids": [user],
                         "properties": ["domainId", "roles", "memberGroupIds"]}, "a"]),
        "groups": call(["x:Account/get", {"accountId": account, "ids": [group], "properties": ["roles"]}, "g"]),
        "roles": call(["x:Role/get", {"accountId": account, "ids": [ops, duty], "properties": ["roleIds"]}, "r"]),
        "extended": call(["x:Role/get", {"accountId": account, "ids": [audit], "properties": ["roleIds"]}, "r"]),
    })
    call(["x:Account/set", {"accountId": account, "destroy": [user, group]}, "d"])
    call(["x:Role/set", {"accountId": account, "destroy": [duty, ops, audit]}, "d"])


if __name__ == "__main__":
    # `capture-fixtures.py mail_rules` captures only that part.
    if len(sys.argv) > 1:
        globals()["capture_" + sys.argv[1]]()
    else:
        main()
