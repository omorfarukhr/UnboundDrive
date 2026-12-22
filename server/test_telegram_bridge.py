"""Run with: python -m unittest server/test_telegram_bridge.py

Uses a fake Telegram client in a temporary folder. Never touches real sessions.
"""
import contextlib
import datetime
import io
import json
import os
import sys
import tempfile
import unittest
from types import SimpleNamespace

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import telegram_bridge as bridge
from aiohttp.test_utils import TestClient, TestServer
from telethon import errors
from telethon.crypto import AuthKey
from telethon.sessions import MemorySession, SQLiteSession
from telethon.tl import types

VAULT = -1001
OLD_VAULT = -1002


def message(chat, mid, caption, name="", data=b"data"):
    return SimpleNamespace(
        id=mid, chat_id=chat, message=caption, media=True, data=data,
        file=SimpleNamespace(name=name, size=len(data)),
        date=datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc) + datetime.timedelta(minutes=mid),
    )


class FakeTelegram:
    """One account. Like Telegram, IDs restart in every channel, while all private
    chats share one sequence and are deleted from by bare ID."""

    def __init__(self, user_id):
        self.user_id = user_id
        self.channels = {VAULT: {}}
        self.private = {}
        self.other_dialogs = 0

    def box(self, chat):
        return self.channels[chat] if chat in self.channels else self.private

    def add(self, msg):
        self.box(msg.chat_id)[msg.id] = msg

    def is_connected(self):
        return True

    async def is_user_authorized(self):
        return self.authorized

    async def get_me(self):
        return SimpleNamespace(id=self.user_id, first_name="A", last_name=None, username=None, phone=None)

    async def iter_dialogs(self, limit=None):
        dialogs = [SimpleNamespace(is_channel=False, name="friend", id=i) for i in range(self.other_dialogs)]
        dialogs += [SimpleNamespace(is_channel=True, name="UnboundDrive Personal Vault", id=c) for c in self.channels]
        for dialog in dialogs[:limit]:
            yield dialog

    async def iter_messages(self, chat, limit=None, wait_time=None, search=None):
        found = [m for m in self.box(chat).values() if m.chat_id == chat and (search or "") in m.message]
        for msg in sorted(found, key=lambda m: -m.id)[:limit]:
            yield msg

    async def get_messages(self, chat, ids):
        msg = self.box(chat).get(ids)
        return msg if msg and msg.chat_id == chat else None

    async def send_file(self, chat, file, caption, force_document, parse_mode="md"):
        assert parse_mode is None, "captions must not be parsed as Markdown"
        box = self.box(chat)
        msg = message(chat, max(box, default=0) + 1, caption, file.name, file.read())
        self.add(msg)
        return msg

    async def download_media(self, msg, file):
        file.write(msg.data)

    async def delete_messages(self, chat, ids):
        for mid in ids:
            self.box(chat).pop(mid, None)

    authorized = True

    async def send_code_request(self, phone):
        return SimpleNamespace(phone_code_hash="telegram-secret-hash")

    async def sign_in(self, **credentials):
        """Like Telethon: a client that is already logged in accepts anything."""
        return await self.get_me()

    async def log_out(self):
        self.authorized = False

    async def disconnect(self):
        pass


class FakeLogin:
    """A client that is not logged in yet."""

    CODE, PASSWORD = "12345", "hunter2"

    def __init__(self, account, has_password=False, kind=None):
        self.account, self.has_password = account, has_password
        self.kind = kind or types.auth.SentCodeTypeApp(length=5)
        self.session = MemorySession()
        self.authorized = self.closed = False

    def is_connected(self):
        return True

    async def send_code_request(self, phone):
        return SimpleNamespace(phone_code_hash="telegram-secret-hash", type=self.kind)

    async def __call__(self, request):
        """auth.signIn with a code that was sent by email."""
        assert request.phone_code is None and request.phone_code_hash == "telegram-secret-hash"
        if request.email_verification.code != self.CODE:
            raise errors.CodeInvalidError(None)
        return SimpleNamespace(user=SimpleNamespace(id=self.account.user_id, first_name="A", last_name=None, username=None))

    async def _on_login(self, user):
        self.authorized = True
        return user

    async def sign_in(self, phone=None, code=None, phone_code_hash=None, password=None):
        if not self.authorized:
            if password is not None:
                if password != self.PASSWORD:
                    raise errors.PasswordHashInvalidError(None)
            elif code != self.CODE or phone_code_hash != "telegram-secret-hash":
                raise errors.PhoneCodeInvalidError(None)
            elif self.has_password:
                raise errors.SessionPasswordNeededError(None)
        self.authorized = True
        return SimpleNamespace(id=self.account.user_id, first_name="A", last_name=None, username=None)

    async def log_out(self):
        self.authorized = False
        self.closed = True

    async def disconnect(self):
        self.closed = True


class BridgeTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        folder = tempfile.TemporaryDirectory()
        previous = os.getcwd()
        os.chdir(folder.name)
        self.addCleanup(folder.cleanup)
        self.addCleanup(os.chdir, previous)

        self.alice, self.bob = FakeTelegram(111), FakeTelegram(222)
        bridge.active_clients.clear()
        bridge.pending_logins.clear()
        bridge.tokens = bridge.TokenStore(os.path.join(folder.name, "tokens.json"))
        self.addCleanup(setattr, bridge, "SHARES_FILE", bridge.SHARES_FILE)
        bridge.SHARES_FILE = os.path.join(folder.name, "shares.json")
        self.folder = folder.name
        for phone, client in (("+1", self.alice), ("+2", self.bob)):
            bridge.active_clients[phone] = {"client": client, "vault_channel_id": None}
        self.token = {phone: bridge.tokens.issue(phone) for phone in ("+1", "+2")}
        self.http = TestClient(TestServer(bridge.create_app()))
        await self.http.start_server()
        self.addAsyncCleanup(self.http.close)

    def auth(self, phone="+1"):
        return {"Authorization": f"Bearer {self.token[phone]}"}

    async def delete(self, *messages):
        response = await self.http.post("/api/drive/delete", headers=self.auth(), json={"messages": list(messages)})
        return response.status, await response.json()

    async def download(self, phone="+1", **params):
        response = await self.http.get("/api/drive/download_chunk", params=params, headers=self.auth(phone))
        return response.status, await response.read()

    async def test_delete_leaves_private_messages_with_the_same_id_alone(self):
        self.alice.add(message(VAULT, 25, "#unbound_vault a.pdf"))
        self.alice.add(message(999, 25, "hello from a friend"))
        for chat_id in (VAULT, None):
            self.alice.add(message(VAULT, 25, "#unbound_vault a.pdf"))
            _, body = await self.delete({"message_id": 25, "chat_id": chat_id, "file_name": "a.pdf"})
            self.assertEqual(body["deleted"], 1)
            self.assertEqual(self.alice.channels[VAULT], {})
            self.assertIn(25, self.alice.private)

    async def test_delete_leaves_unrelated_saved_messages_alone(self):
        self.alice.add(message(111, 25, "my passport", "passport.jpg"))
        _, body = await self.delete({"message_id": 25, "chat_id": None, "file_name": "a.pdf"})
        self.assertEqual(body["deleted"], 0)
        self.assertIn(25, self.alice.private)

    async def test_delete_removes_a_file_kept_in_saved_messages(self):
        self.alice.add(message(111, 7, "#unbound_chunk v.mp4 [part 2/2] #uid_x1"))
        _, body = await self.delete({"message_id": 7, "chat_id": 111, "file_name": "v.mp4"})
        self.assertEqual((body["deleted"], self.alice.private), (1, {}))

    async def test_delete_refuses_bare_ids(self):
        self.alice.add(message(VAULT, 25, "#unbound_vault a.pdf"))
        response = await self.http.post("/api/drive/delete", headers=self.auth(), json={"message_ids": [25]})
        self.assertEqual(response.status, 400)
        self.assertIn(25, self.alice.channels[VAULT])

    async def test_exists_reports_only_the_named_files_messages(self):
        self.alice.add(message(VAULT, 1, "#unbound_chunk v.mp4 [part 1/3] #uid_a"))
        self.alice.add(message(111, 2, "private note", "note.txt"))
        refs = [
            {"message_id": 1, "chat_id": VAULT, "file_name": "v.mp4"},
            {"message_id": 1, "chat_id": 111, "file_name": "v.mp4"},
            {"message_id": 2, "chat_id": None, "file_name": "v.mp4"},
            {"message_id": 9, "chat_id": VAULT, "file_name": "v.mp4"},
        ]
        response = await self.http.post("/api/drive/exists", headers=self.auth(), json={"messages": refs})
        self.assertEqual((await response.json())["exists"], [True, False, False, False])

    async def test_download_picks_the_right_chat(self):
        self.alice.add(message(VAULT, 25, "#unbound_vault a.pdf", data=b"A"))
        self.alice.add(message(111, 25, "#unbound_vault b.pdf", data=b"B"))
        self.assertEqual(await self.download(message_id=25, file_name="b.pdf"), (200, b"B"))
        self.assertEqual(await self.download(message_id=25, file_name="b.pdf", chat_id=111), (200, b"B"))
        self.assertEqual(await self.download(message_id=25, file_name="a.pdf", chat_id=VAULT), (200, b"A"))
        self.assertEqual((await self.download(message_id=25, file_name="c.pdf"))[0], 404)

    async def test_download_refuses_a_file_with_missing_parts(self):
        self.alice.add(message(VAULT, 1, "#unbound_chunk v.mp4 [part 1/3]"))
        self.assertEqual((await self.download(message_id=1, file_name="v.mp4", part_count=2))[0], 404)
        self.assertEqual((await self.download(message_id=1, file_name="v.mp4", part_count=3))[0], 200)

    async def test_cache_is_not_shared_between_accounts(self):
        self.alice.add(message(VAULT, 25, "#unbound_vault a.pdf", data=b"alice"))
        self.bob.add(message(VAULT, 25, "#unbound_vault a.pdf", data=b"bob"))
        for _ in range(2):  # second round is served from the cache
            self.assertEqual(await self.download("+1", message_id=25, file_name="a.pdf"), (200, b"alice"))
            self.assertEqual(await self.download("+2", message_id=25, file_name="a.pdf"), (200, b"bob"))

    async def test_upload_then_sync_keeps_name_chat_and_upload_id(self):
        name = "my__trip__50%20off.mp4"
        response = await self.http.post(
            "/api/drive/upload_chunk", data=b"x", headers=self.auth(),
            params={"fileName": name, "chunkIndex": "1", "totalChunks": "2", "uploadId": "k3x"},
        )
        sent = await response.json()
        self.assertEqual(sent["chat_id"], VAULT)
        synced = await (await self.http.get("/api/drive/sync", headers=self.auth())).json()
        self.assertEqual(synced["messages"][0]["caption"], f"#unbound_chunk {name} [part 2/2] #uid_k3x")
        self.assertEqual((synced["messages"][0]["id"], synced["messages"][0]["chat_id"]), (sent["telegram_message_id"], VAULT))

    async def test_sync_reads_every_vault_past_the_latest_messages(self):
        self.alice.channels[OLD_VAULT] = {}
        self.alice.add(message(OLD_VAULT, 1, "#unbound_vault old.pdf"))
        for i in range(1, 402):
            self.alice.add(message(VAULT, i, f"#unbound_vault {i}.pdf"))
        synced = await (await self.http.get("/api/drive/sync", headers=self.auth())).json()
        self.assertEqual(len(synced["messages"]), 402)

    async def test_vault_is_found_behind_many_other_chats(self):
        self.alice.other_dialogs = 300
        self.assertEqual(await bridge.ensure_vault_channel(self.alice), VAULT)

    async def test_sync_reports_every_message_so_deletions_are_noticed(self):
        self.alice.add(message(VAULT, 1, "#unbound_vault a.pdf"))
        self.alice.add(message(VAULT, 2, "a voice note", "note.ogg"))
        for i in range(1, 502):
            self.alice.add(message(111, i, "chat"))
        body = await (await self.http.get("/api/drive/sync", headers=self.auth())).json()
        vault, saved = body["chats"]
        self.assertEqual((vault["chat_id"], sorted(vault["message_ids"]), vault["complete"]), (VAULT, [1, 2], True))
        self.assertEqual((saved["chat_id"], saved["complete"]), (111, False))

    async def test_a_failed_lookup_is_not_reported_as_deleted(self):
        async def broken(chat, ids):
            raise ConnectionError("offline")
        self.alice.get_messages = broken
        ref = {"message_id": 1, "chat_id": VAULT, "file_name": "a.pdf"}
        response = await self.http.post("/api/drive/exists", headers=self.auth(), json={"messages": [ref]})
        self.assertEqual(response.status, 500)

    async def test_file_lists_are_kept_for_a_while_but_do_not_pile_up(self):
        self.alice.add(message(VAULT, 1, "#unbound_vault a.pdf"))
        self.alice.add(message(VAULT, 2, "my notes about #unbound_manifest_v1"))
        for i in range(8):
            response = await self.http.post("/api/drive/sync_manifest", headers=self.auth(), data=f"list {i}".encode())
            self.assertEqual(response.status, 200)
        read = []
        for skip in range(6):
            response = await self.http.get("/api/drive/get_manifest", headers=self.auth(), params={"skip": str(skip)})
            read.append((await response.read()).decode() if response.status == 200 else response.status)
        self.assertEqual(read, ["list 7", "list 6", "list 5", "list 4", "list 3", 404])
        self.assertLessEqual({1, 2}, set(self.alice.channels[VAULT]))

    # --- access control ---

    async def test_every_private_route_needs_a_token(self):
        app = self.http.app
        public = bridge.SHARE_HANDLERS | bridge.LOGIN_HANDLERS | {bridge.handle_options}
        private = [r for r in app.router.routes() if r.method != "HEAD" and r.handler not in public]
        self.assertGreaterEqual(len(private), 11)
        for route in private:
            for headers in (
                {}, {"X-Phone": "+1"}, {"Authorization": "Bearer "}, {"Authorization": "Bearer wrong"},
                {"Authorization": self.token["+1"]},  # no scheme
            ):
                response = await self.http.request(route.method, route.resource.canonical, params={"phone": "+1"}, headers=headers)
                self.assertEqual(response.status, 401, (route.resource.canonical, headers))

    async def test_a_token_only_opens_its_own_account(self):
        self.alice.add(message(VAULT, 1, "#unbound_vault secret.pdf"))
        own = await self.http.get("/api/drive/sync", headers=self.auth("+2"))
        self.assertEqual((await own.json())["messages"], [])
        for claim in ({"params": {"phone": "+1"}, "headers": self.auth("+2")}, {"headers": {**self.auth("+2"), "X-Phone": "+1"}}):
            self.assertEqual((await self.http.get("/api/drive/sync", **claim)).status, 401)

    async def test_logout_ends_every_token_of_that_account_only(self):
        second_device = bridge.tokens.issue("+1")
        self.assertEqual((await self.http.post("/api/auth/logout", headers=self.auth())).status, 200)
        for token in (self.token["+1"], second_device):
            response = await self.http.get("/api/auth/me", headers={"Authorization": f"Bearer {token}"})
            self.assertEqual(response.status, 401)
        self.assertFalse(self.alice.authorized)
        self.assertEqual((await self.http.get("/api/auth/me", headers=self.auth("+2"))).status, 200)

    async def test_tokens_survive_a_restart_but_are_not_stored(self):
        path = bridge.tokens.path
        self.assertEqual(bridge.TokenStore(path).phone_for(self.token["+1"]), "+1")
        with open(path, encoding="utf-8") as f:
            self.assertNotIn(self.token["+1"], f.read())

    async def test_tokens_expire_when_they_are_not_used(self):
        def used(days_ago):
            entry = bridge.tokens._tokens[bridge.tokens._hash(self.token["+1"])]
            entry["last_used"] = (datetime.date.today() - datetime.timedelta(days=days_ago)).isoformat()
        used(bridge.TOKEN_IDLE_DAYS)
        self.assertEqual((await self.http.get("/api/auth/me", headers=self.auth())).status, 200)
        used(1)  # using it counts from today again
        self.assertEqual((await self.http.get("/api/auth/me", headers=self.auth())).status, 200)
        self.assertEqual(bridge.TokenStore(bridge.tokens.path)._load()[bridge.tokens._hash(self.token["+1"])]["last_used"],
                         datetime.date.today().isoformat())
        used(bridge.TOKEN_IDLE_DAYS + 1)
        self.assertEqual((await self.http.get("/api/auth/me", headers=self.auth())).status, 401)

    async def test_only_known_pages_may_call_the_bridge(self):
        for origin, status in (("http://localhost:8085", 200), ("http://127.0.0.1:5000", 200),
                               ("https://evil.example", 403), ("http://localhost.evil.example", 403), ("null", 403)):
            response = await self.http.get("/api/auth/me", headers={**self.auth(), "Origin": origin})
            self.assertEqual(response.status, status, origin)
            self.assertEqual(response.headers.get("Access-Control-Allow-Origin"), origin if status == 200 else None)
        # The page has to be able to read a 401, or it cannot ask the user to log in
        response = await self.http.get("/api/auth/me", headers={"Origin": "http://localhost:8085"})
        self.assertEqual((response.status, response.headers["Access-Control-Allow-Origin"]), (401, "http://localhost:8085"))
        preflight = await self.http.options("/api/drive/sync", headers={"Origin": "http://localhost:8085"})
        self.assertIn("Authorization", preflight.headers["Access-Control-Allow-Headers"])

    # --- login ---

    async def login_step(self, step, **data):
        response = await self.http.post(f"/api/auth/{step}", json={"phone_number": "+1", **data})
        return response.status, await response.json()

    def use_login(self, **options):
        clients = []
        def make(session):
            clients.append(FakeLogin(self.alice, **options))
            return clients[-1]
        self.addCleanup(setattr, bridge, "make_client", bridge.make_client)
        bridge.make_client = make
        return clients

    async def test_login_returns_a_working_token_and_keeps_the_running_session(self):
        clients = self.use_login()
        _, sent = await self.login_step("send_code")
        self.assertTrue(self.alice.authorized, "asking for a code must not end the running session")
        self.assertNotIn("telegram-secret-hash", json.dumps(sent))
        status, body = await self.login_step("verify_code", phone_code_hash=sent["phone_code_hash"], code="12345")
        self.assertEqual(status, 200)
        me = await self.http.get("/api/auth/me", headers={"Authorization": f"Bearer {body['token']}"})
        self.assertEqual((await me.json())["user"]["id"], 111)
        self.assertIs(bridge.active_clients["+1"]["client"], self.alice)
        self.assertTrue(clients[0].closed)
        self.assertEqual((await self.http.get("/api/auth/me", headers=self.auth())).status, 200)

    async def test_the_app_learns_how_long_the_code_is(self):
        auth = types.auth
        for kind, length, sent_to in (
            (auth.SentCodeTypeApp(length=5), 5, "Telegram app"),
            (auth.SentCodeTypeSms(length=6), 6, "SMS"),
            (auth.SentCodeTypeEmailCode(email_pattern="a***@b.c", length=6), 6, "a***@b.c"),
            (auth.SentCodeTypeSmsWord(beginning="a"), None, "words"),
        ):
            self.use_login(kind=kind)
            _, sent = await self.login_step("send_code")
            self.assertEqual(sent["code"]["length"], length)
            self.assertIn(sent_to, sent["code"]["sent_to"])

    async def test_a_code_sent_by_email_logs_in(self):
        self.use_login(kind=types.auth.SentCodeTypeEmailCode(email_pattern="a***@b.c", length=6))
        _, sent = await self.login_step("send_code")
        status, _ = await self.login_step("verify_code", phone_code_hash=sent["phone_code_hash"], code="00000")
        self.assertEqual(status, 400)
        status, body = await self.login_step("verify_code", phone_code_hash=sent["phone_code_hash"], code="12345")
        self.assertEqual((status, "token" in body), (200, True))

    async def test_a_wrong_code_gives_no_token_even_while_logged_in(self):
        self.use_login()
        _, sent = await self.login_step("send_code")
        for data in (
            {"phone_code_hash": sent["phone_code_hash"], "code": "00000"},
            {"phone_code_hash": "", "code": "12345"},
            {"code": "12345"},
            {"phone_code_hash": sent["phone_code_hash"], "code": "12345", "phone_number": "+2"},
        ):
            status, body = await self.login_step("verify_code", **data)
            self.assertEqual((status, "token" in body), (400, False), data)

    async def test_two_step_password(self):
        self.use_login(has_password=True)
        _, sent = await self.login_step("send_code")
        login = {"phone_code_hash": sent["phone_code_hash"]}
        status, _ = await self.login_step("verify_2fa", password="hunter2", **login)
        self.assertEqual(status, 400, "the password alone must not be enough")
        _, body = await self.login_step("verify_code", code="12345", **login)
        self.assertEqual((body["status"], "token" in body), ("2fa_required", False))
        status, body = await self.login_step("verify_2fa", password="wrong", **login)
        self.assertEqual((status, "token" in body), (400, False))
        _, body = await self.login_step("verify_2fa", password="hunter2", **login)
        self.assertEqual(bridge.tokens.phone_for(body["token"]), "+1")
        status, _ = await self.login_step("verify_2fa", password="hunter2", **login)
        self.assertEqual(status, 400, "a login can only be used once")

    async def test_login_attempts_expire_and_are_limited(self):
        clients = self.use_login()
        for _ in range(8):
            _, sent = await self.login_step("send_code")
        self.assertEqual(len(bridge.pending_logins), bridge.MAX_LOGINS_PER_PHONE)
        self.assertEqual([c.closed for c in clients], [True] * 3 + [False] * 5)
        bridge.pending_logins[sent["phone_code_hash"]]["started"] -= bridge.LOGIN_TTL_SECONDS + 1
        status, _ = await self.login_step("verify_code", phone_code_hash=sent["phone_code_hash"], code="12345")
        self.assertEqual(status, 400)

    async def test_secrets_stay_out_of_the_log(self):
        self.use_login(has_password=True)
        log = io.StringIO()
        with contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
            _, sent = await self.login_step("send_code")
            login = {"phone_code_hash": sent["phone_code_hash"]}
            await self.login_step("verify_code", code="12345", **login)
            _, body = await self.login_step("verify_2fa", password="hunter2", **login)
        self.assertIn("logged in", log.getvalue())
        for secret in ("12345", "hunter2", "telegram-secret-hash", sent["phone_code_hash"], body["token"]):
            self.assertNotIn(secret, log.getvalue())

    async def test_a_new_login_is_saved_to_the_accounts_session_file(self):
        """Real Telethon classes, no network."""
        source = MemorySession()
        source.set_dc(4, "149.154.167.91", 443)
        source.auth_key = AuthKey(bytes(range(256)))
        path = bridge.session_path_for("+1")
        stale = bridge.make_client(path)
        await bridge.close_quietly(stale)
        client = bridge.make_client(bridge.copy_session(source, path))
        self.assertEqual(client._sender.auth_key.key, source.auth_key.key)
        await bridge.close_quietly(client)
        saved = SQLiteSession(path)
        self.assertEqual((saved.dc_id, saved.auth_key.key), (4, source.auth_key.key))
        saved.close()

    # --- shares ---

    async def share(self, share_id="abc", phone="+1"):
        return await self.http.post("/api/drive/create_share_chunk", data=b"sealed", headers=self.auth(phone),
                                    params={"shareId": share_id, "chunkIndex": "0", "totalChunks": "1", "fileName": "a.pdf"})

    async def test_shares_are_public_to_read_but_only_their_owner_can_change_them(self):
        self.assertEqual((await self.share()).status, 200)
        chunk = await self.http.get("/api/share/abc/chunk/0", headers={"Origin": "https://anywhere.example"})
        self.assertEqual((chunk.status, await chunk.read()), (200, b"sealed"))
        self.assertEqual((await self.share(phone="+2")).status, 403)
        for phone, status in (("+2", 403), ("+1", 200)):
            response = await self.http.post("/api/drive/revoke_share", headers=self.auth(phone), json={"share_id": "abc"})
            self.assertEqual(response.status, status)
        self.assertEqual((await self.http.get("/api/share/abc/info")).status, 404)

    async def test_share_chunk_index_cannot_leave_the_cache_folder(self):
        await self.share()
        with open("server/cache/private.ubd", "wb") as f:
            f.write(b"private")
        response = await self.http.get("/api/share/abc/chunk/..%2Fprivate")
        self.assertEqual(response.status, 404)


if __name__ == "__main__":
    unittest.main()
