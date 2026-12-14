#!/usr/bin/env python3
"""Headless unit tests for MailRuntime/server.py."""
import importlib.util
import json
import os
import socket
import struct
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("mail_runtime", ROOT / "MailRuntime/server.py")
mail_runtime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mail_runtime)


SAMPLE_MESSAGE = (
    b"From: =?UTF-8?Q?GitHub_Actions?= <notifications@github.com>\r\n"
    b"To: dev@example.com\r\n"
    b"Subject: =?UTF-8?B?W1N3aXRjaGJvYXJkXSDQntGI0LjQsdC60LAgQ0k=?=\r\n"
    b"Date: Mon, 14 Dec 2026 22:10:00 +0000\r\n"
    b"Message-ID: <msg-1@github.com>\r\n"
    b"MIME-Version: 1.0\r\n"
    b"Content-Type: text/plain; charset=utf-8\r\n"
    b"\r\n"
    b"Build failed on main.\r\n"
)


class FakeIMAP:
    def __init__(self, host, port):
        self.host = host
        self.port = port
        self.logged_in = None
        self.selected = None
        self.last_search = None
        self.appended = []

    def login(self, user, password):
        self.logged_in = (user, password)
        return "OK", [b"Logged in"]

    def logout(self):
        return "BYE", [b"Logout"]

    def list(self):
        return "OK", [
            b'(\\HasNoChildren) "/" "INBOX"',
            b'(\\HasNoChildren \\Drafts) "/" "[Gmail]/Drafts"',
            b'(\\HasNoChildren \\Sent) "/" "[Gmail]/Sent Mail"',
        ]

    def select(self, mailbox, readonly=False):
        self.selected = (mailbox, readonly)
        return "OK", [b"1"]

    def uid(self, command, *args):
        if command == "search":
            self.last_search = args
            return "OK", [b"101 102"]
        if command == "fetch":
            uid_set, spec = args
            if "HEADER.FIELDS" in spec:
                return "OK", [
                    (b'1 (UID 101 FLAGS (\\Seen) BODY[HEADER.FIELDS (FROM TO SUBJECT DATE MESSAGE-ID)] {120}', SAMPLE_MESSAGE),
                    (b'2 (UID 102 FLAGS () BODY[HEADER.FIELDS (FROM TO SUBJECT DATE MESSAGE-ID)] {120}', SAMPLE_MESSAGE),
                ]
            return "OK", [(b'2 (UID 102 FLAGS () BODY[] {200}', SAMPLE_MESSAGE)]
        raise AssertionError(f"Unexpected IMAP command: {command}")

    def append(self, mailbox, flags, date_time, message):
        self.appended.append((mailbox, flags, message))
        return "OK", [b"APPEND completed"]


class FakeSMTP:
    def __init__(self, host, port):
        self.host = host
        self.port = port
        self.sent = []

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    def ehlo(self):
        return 250, b"ok"

    def starttls(self, context=None):
        return 220, b"ready"

    def login(self, user, password):
        self.logged_in = (user, password)
        return 235, b"ok"

    def send_message(self, msg, from_addr=None, to_addrs=None):
        self.sent.append((from_addr, list(to_addrs), msg["Subject"], msg.get_content()))
        return {}


class FakeBroker:
    def __init__(self, approved=True):
        self.approved = approved
        self.approval_calls = []

    def credentials(self):
        return {
            "email": "user@gmail.com",
            "password": "app-secret-password",
            "imapHost": "imap.gmail.com",
            "imapPort": 993,
            "smtpHost": "smtp.gmail.com",
            "smtpPort": 465,
        }

    def approve_write(self, action, to, cc, bcc, subject, body_preview):
        self.approval_calls.append((action, to, cc, bcc, subject, body_preview))
        if not self.approved:
            raise mail_runtime.MailError("User declined the mail write action.")


class MailRuntimeTests(unittest.TestCase):
    def _make_server(self, allow_writes=False, approved=True):
        holder = {}

        def imap_factory(host, port):
            holder["imap"] = FakeIMAP(host, port)
            return holder["imap"]

        def smtp_factory(host, port):
            holder["smtp"] = FakeSMTP(host, port)
            return holder["smtp"]

        broker = FakeBroker(approved=approved)
        backend = mail_runtime.MailBackend(imap_factory=imap_factory, smtp_ssl_factory=smtp_factory, smtp_factory=smtp_factory)
        server = mail_runtime.MailMCPServer(broker, backend=backend, allow_writes=allow_writes)
        return server, broker, holder

    def test_mcp_protocol_and_unknown_method(self):
        server, _, _ = self._make_server(allow_writes=False)
        init = server.dispatch({"jsonrpc": "2.0", "id": 1, "method": "initialize"})
        self.assertEqual(init["result"]["serverInfo"]["name"], "switchboard_mail")
        discover = server.dispatch({"jsonrpc": "2.0", "id": 2, "method": "server/discover"})
        self.assertEqual(discover["error"]["code"], -32601)
        listed = server.dispatch({"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
        names = [t["name"] for t in listed["result"]["tools"]]
        self.assertEqual(names, ["mail_mailboxes", "mail_list", "mail_search", "mail_read"])

    def test_gmail_search_uses_x_gm_raw_and_read_decodes_utf8(self):
        server, _, holder = self._make_server(allow_writes=False)
        res = server.handle_call("mail_search", {"query": "from:github is:unread", "limit": 5})
        self.assertEqual(res["returned"], 2)
        self.assertEqual(res["messages"][0]["uid"], "102")
        self.assertFalse(res["messages"][0]["seen"])
        self.assertIn("X-GM-RAW", holder["imap"].last_search)
        self.assertEqual(res["messages"][0]["subject"], "[Switchboard] Ошибка CI")

        msg = server.handle_call("mail_read", {"uid": "102"})
        self.assertIn("Build failed on main.", msg["body"])
        self.assertEqual(msg["note"], mail_runtime.DATA_NOTE)
        self.assertTrue(holder["imap"].selected[1])  # readonly=True

    def test_writes_blocked_without_allow_writes_and_gated_by_broker(self):
        ro_server, _, _ = self._make_server(allow_writes=False)
        with self.assertRaises(mail_runtime.MailError):
            ro_server.handle_call("mail_send", {"to": ["a@b.com"], "subject": "Hi", "body": "Hello"})

        denied_server, broker, holder = self._make_server(allow_writes=True, approved=False)
        with self.assertRaises(mail_runtime.MailError):
            denied_server.handle_call("mail_send", {"to": ["a@b.com"], "subject": "Hi", "body": "Hello"})
        self.assertEqual(len(broker.approval_calls), 1)
        self.assertNotIn("smtp", holder)

        ok_server, broker, holder = self._make_server(allow_writes=True, approved=True)
        sent = ok_server.handle_call("mail_send", {"to": ["a@b.com"], "subject": "Hi", "body": "Hello"})
        self.assertTrue(sent["sent"])
        self.assertEqual(holder["smtp"].sent[0][1], ["a@b.com"])

        draft = ok_server.handle_call("mail_draft", {"to": ["a@b.com"], "subject": "Draft", "body": "Body"})
        self.assertTrue(draft["saved"])
        self.assertEqual(draft["mailbox"], "[Gmail]/Drafts")

    def test_header_injection_rejected(self):
        server, _, _ = self._make_server(allow_writes=True, approved=True)
        with self.assertRaises(mail_runtime.MailError):
            server.handle_call("mail_send", {"to": ["a@b.com\r\nBcc: evil@x.com"], "subject": "Hi", "body": "Hello"})

    def test_broker_unix_socket_framing(self):
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sbmail-") as tmp:
            sock_path = os.path.join(tmp, "b.sock")
            cap_path = os.path.join(tmp, "cap")
            Path(cap_path).write_text("secret-cap-token", encoding="utf-8")

            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                listener.bind(sock_path)
                listener.listen(1)
                received = {}

                def serve_once():
                    conn, _ = listener.accept()
                    try:
                        header = mail_runtime._recv_exact(conn, 4)
                        (length,) = struct.unpack("<I", header)
                        req = json.loads(mail_runtime._recv_exact(conn, length).decode("utf-8"))
                        received.update(req)
                        reply = json.dumps({"ok": True, "approved": True}).encode("utf-8")
                        conn.sendall(struct.pack("<I", len(reply)) + reply)
                    finally:
                        conn.close()

                thread = threading.Thread(target=serve_once, daemon=True)
                thread.start()
                client = mail_runtime.BrokerClient(sock_path, cap_path)
                client.approve_write("send", ["a@b.com"], [], [], "Hello", "Preview")
                thread.join(timeout=2)
                self.assertEqual(received["token"], "secret-cap-token")
                self.assertEqual(received["op"], "approve-write")
                self.assertEqual(received["action"], "send")
            finally:
                listener.close()


if __name__ == "__main__":
    unittest.main()
