"""Single-approver Focus service. Expose application through a TLS reverse proxy."""
import hashlib
import hmac
import json
import os
import re
import secrets
import smtplib
import sqlite3
import ssl
import time
from contextlib import closing
from email.message import EmailMessage
from urllib.parse import parse_qs, urlsplit


TICKET_LIFETIME = 48 * 3600
EMAIL_WINDOW = 24 * 3600
ID = re.compile(r"[0-9a-f]{32}")
REVIEW_TOKEN = re.compile(r"[0-9a-f]{64}")


class RequestError(Exception):
    def __init__(self, status, message):
        self.status = status
        self.message = message


def respond(start, status, body, media_type="application/json"):
    start(status, [
        ("Content-Type", media_type + "; charset=utf-8"),
        ("Cache-Control", "no-store"),
        ("Referrer-Policy", "no-referrer"),
        ("X-Content-Type-Options", "nosniff"),
        ("Content-Security-Policy", "default-src 'none'; form-action 'self'; frame-ancestors 'none'"),
    ])
    return [body.encode()]


def page(start, text, status="200 OK"):
    return respond(start, status, """<!doctype html><html lang="en">
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Focus stop request</title><main>""" + text + "</main>", "text/html")


def send_email(review_token):
    origin = os.environ["FOCUS_APPROVAL_ORIGIN"].rstrip("/")
    parsed = urlsplit(origin)
    if parsed.scheme != "https" or not parsed.netloc or parsed.path or parsed.query or parsed.fragment:
        raise ValueError("FOCUS_APPROVAL_ORIGIN must be an HTTPS origin")
    message = EmailMessage()
    message["Subject"] = "Focus is asking to end a block"
    message["From"] = os.environ["FOCUS_SMTP_FROM"]
    message["To"] = os.environ["FOCUS_APPROVER_EMAIL"]
    message.set_content(
        "Someone using your paired Focus app asked to stop their current block. "
        "Open this private link to approve or deny it.\n\n"
        f"{origin}/review/{review_token}\n\n"
        "Keep the link private. You can decide once."
    )
    with smtplib.SMTP_SSL(os.environ["FOCUS_SMTP_HOST"], int(os.environ.get("FOCUS_SMTP_PORT", "465")),
                          timeout=10, context=ssl.create_default_context()) as smtp:
        smtp.login(os.environ["FOCUS_SMTP_USER"], os.environ["FOCUS_SMTP_PASSWORD"])
        smtp.send_message(message)


def database():
    db = sqlite3.connect(os.environ["FOCUS_APPROVAL_DB"], timeout=10, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute("""CREATE TABLE IF NOT EXISTS tickets (
        id TEXT PRIMARY KEY, proof TEXT NOT NULL, review_hash TEXT UNIQUE,
        created INTEGER NOT NULL, mailed INTEGER, state TEXT NOT NULL
    )""")
    return db


def digest(secret):
    return hashlib.sha256(secret.encode()).hexdigest()


def read_decision(env):
    length = int(env.get("CONTENT_LENGTH") or 0)
    if env.get("CONTENT_TYPE") != "application/x-www-form-urlencoded" or not 0 < length <= 128:
        raise RequestError("400 Bad Request", "Invalid decision.")
    values = parse_qs(env["wsgi.input"].read(length).decode("ascii")).get("decision")
    if values not in (["approve"], ["deny"]):
        raise RequestError("400 Bad Request", "Invalid decision.")
    return "approved" if values == ["approve"] else "denied"


def review(db, env, start, secret, now):
    hashed = digest(secret)
    row = db.execute("SELECT state, mailed FROM tickets WHERE review_hash = ?", (hashed,)).fetchone()
    if not row or row["mailed"] < now - EMAIL_WINDOW:
        return page(start, "<h1>This request has expired</h1>", "404 Not Found")
    if row["state"] not in ("pending", "sending"):
        title = "Request approved" if row["state"] == "approved" else "Request denied"
        return page(start, f"<h1>{title}</h1><p>You can close this page.</p>")
    if env["REQUEST_METHOD"] == "GET":
        return page(start, """<h1>End this Focus block?</h1>
<p>Approve to let the paired Mac end its active block early.</p>
<form method="post">
<button name="decision" value="approve">Approve</button>
<button name="decision" value="deny">Deny</button>
</form>""")
    if env["REQUEST_METHOD"] != "POST":
        raise RequestError("405 Method Not Allowed", "Use the approval form.")
    state = read_decision(env)
    db.execute("""UPDATE tickets SET state = ? WHERE review_hash = ?
                  AND state IN ('sending', 'pending') AND mailed >= ?""",
               (state, hashed, now - EMAIL_WINDOW))
    return review(db, {**env, "REQUEST_METHOD": "GET"}, start, secret, now)


def device_api(db, env, path, now):
    expected = os.environ["FOCUS_DEVICE_TOKEN"]
    supplied = env.get("HTTP_AUTHORIZATION", "").encode()
    if len(expected) < 32 or not hmac.compare_digest(supplied, ("Bearer " + expected).encode()):
        raise RequestError("401 Unauthorized", "The Mac is not paired.")
    method = env["REQUEST_METHOD"]
    if path == ["tickets"] and method == "POST":
        identifier = secrets.token_hex(16)
        proof = secrets.token_hex(32)
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM tickets WHERE created < ?", (now - TICKET_LIFETIME,))
        count = db.execute("SELECT count(*) FROM tickets WHERE created >= ?", (now - EMAIL_WINDOW,)).fetchone()[0]
        if count >= 200:
            raise RequestError("429 Too Many Requests", "Too many tickets. Try again later.")
        db.execute("INSERT INTO tickets (id, proof, created, state) VALUES (?, ?, ?, 'ready')",
                   (identifier, proof, now))
        db.commit()
        return {"id": identifier, "commitment": digest(proof)}
    if len(path) not in (2, 3) or path[0] != "tickets" or not ID.fullmatch(path[1]):
        raise RequestError("404 Not Found", "Ticket not found.")
    identifier = path[1]
    if len(path) == 2 and method == "GET":
        row = db.execute("SELECT state, proof, mailed FROM tickets WHERE id = ? AND created >= ?",
                         (identifier, now - TICKET_LIFETIME)).fetchone()
        if not row:
            raise RequestError("404 Not Found", "This approval ticket has expired.")
        state = row["state"]
        if state in ("sending", "pending"):
            state = "failed" if row["mailed"] < now - EMAIL_WINDOW else "pending"
        return {"state": state, **({"proof": row["proof"]} if state == "approved" else {})}
    if len(path) != 3 or path[2] != "request" or method != "POST":
        raise RequestError("404 Not Found", "Ticket not found.")
    db.execute("BEGIN IMMEDIATE")
    row = db.execute("SELECT state FROM tickets WHERE id = ? AND created >= ?",
                     (identifier, now - TICKET_LIFETIME)).fetchone()
    if not row:
        raise RequestError("404 Not Found", "This approval ticket has expired.")
    if row["state"] != "ready":
        db.commit()
        return {"state": "pending" if row["state"] == "sending" else row["state"]}
    count, last = db.execute("SELECT count(*), max(mailed) FROM tickets WHERE mailed >= ?",
                             (now - EMAIL_WINDOW,)).fetchone()
    if count >= 10 or (last is not None and now - last < 60):
        raise RequestError("429 Too Many Requests", "The email limit was reached. Try again later.")
    token = secrets.token_hex(32)
    db.execute("UPDATE tickets SET state = 'sending', mailed = ?, review_hash = ? WHERE id = ?",
               (now, digest(token), identifier))
    db.commit()
    try:
        send_email(token)
    except (KeyError, OSError, ValueError, smtplib.SMTPException):
        db.execute("""UPDATE tickets SET state = 'failed', review_hash = NULL
                      WHERE id = ? AND state = 'sending'""", (identifier,))
        raise RequestError("502 Bad Gateway", "The approval service could not send the email.") from None
    db.execute("UPDATE tickets SET state = 'pending' WHERE id = ? AND state = 'sending'", (identifier,))
    return {"state": "pending"}


def application(env, start):
    now = int(time.time())
    path = env["PATH_INFO"].strip("/").split("/")
    try:
        with closing(database()) as db:
            if len(path) == 2 and path[0] == "review" and REVIEW_TOKEN.fullmatch(path[1]):
                return review(db, env, start, path[1], now)
            if path[:1] == ["v1"]:
                return respond(start, "200 OK", json.dumps(device_api(db, env, path[1:], now)))
            return respond(start, "404 Not Found", '{"error":"Not found."}')
    except RequestError as error:
        return respond(start, error.status, json.dumps({"error": error.message}))
    except (KeyError, OSError, sqlite3.Error, ValueError):
        return respond(start, "503 Service Unavailable", '{"error":"The approval service is unavailable."}')


if __name__ == "__main__":
    from wsgiref.simple_server import WSGIRequestHandler, make_server

    class PrivateRequestHandler(WSGIRequestHandler):
        def log_request(self, *args):
            pass  # Review URLs contain a private capability.

    os.umask(0o077)
    with make_server("127.0.0.1", int(os.environ.get("PORT", "8080")), application,
                     handler_class=PrivateRequestHandler) as server:
        server.serve_forever()
