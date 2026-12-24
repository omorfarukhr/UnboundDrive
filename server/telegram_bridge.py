import os
import sys
import re
import ssl
import io
import json
import time
import asyncio
import hashlib
import secrets
import argparse
import urllib.parse
from datetime import date, datetime

# Ensure UTF-8 output on Windows console so emojis in user names never cause UnicodeEncodeError
if sys.platform == "win32":
    try:
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
        sys.stderr.reconfigure(encoding='utf-8', errors='replace')
    except Exception:
        sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='utf-8', errors='replace')
        sys.stderr = io.TextIOWrapper(sys.stderr.buffer, encoding='utf-8', errors='replace')

from aiohttp import web
from telethon import TelegramClient, errors, utils
from telethon.sessions import MemorySession, SQLiteSession
from telethon.tl import functions, types
from telethon.tl.functions.channels import CreateChannelRequest

# Telegram API credentials (official desktop client fallback or .env)
API_ID = int(os.environ.get("TELEGRAM_API_ID", "2040"))
API_HASH = os.environ.get("TELEGRAM_API_HASH", "b18441a1ff607e10a989891a5462e627")

# Logged-in clients: phone -> {"client": TelegramClient, "vault_channel_id": int, "vault_chat_ids": list}
active_clients = {}

# Active concurrency limiter: max 8 concurrent MTProto file uploads to prevent rate limit starvation
UPLOAD_SEMAPHORE = asyncio.Semaphore(8)

TOKENS_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bridge_tokens.json")

TOKEN_IDLE_DAYS = 90

class TokenStore:
    """Login tokens handed to the app. Only their hashes are stored, so a leaked file cannot be used to log in."""

    def __init__(self, path: str):
        self.path = path
        self._tokens = None  # sha256(token) -> {"phone", "last_used"}

    @staticmethod
    def _hash(token: str) -> str:
        return hashlib.sha256(token.encode()).hexdigest()

    def _load(self) -> dict:
        if self._tokens is None:
            try:
                with open(self.path, "r", encoding="utf-8") as f:
                    self._tokens = json.load(f)
            except FileNotFoundError:
                self._tokens = {}
            except ValueError as e:
                print(f"[Telegram Bridge] {self.path} is unreadable, everyone has to log in again: {e}", flush=True)
                self._tokens = {}
        return self._tokens

    def _save(self):
        temp = f"{self.path}.tmp"
        with open(temp, "w", encoding="utf-8") as f:
            json.dump(self._tokens, f, indent=2)
        os.replace(temp, self.path)

    def issue(self, phone: str) -> str:
        token = secrets.token_urlsafe(32)
        self._load()[self._hash(token)] = {"phone": phone, "last_used": date.today().isoformat()}
        self._save()
        return token

    def phone_for(self, token: str):
        # Looked up by hash, so response times reveal nothing about valid tokens
        key = self._hash(token) if token else None
        entry = self._load().get(key)
        if not entry:
            return None
        today = date.today()
        last_used = date.fromisoformat(entry.get("last_used") or entry["created_at"][:10])
        if (today - last_used).days > TOKEN_IDLE_DAYS:
            del self._tokens[key]
            self._save()
            return None
        if entry.get("last_used") != today.isoformat():
            entry["last_used"] = today.isoformat()
            self._save()
        return entry["phone"]

    def revoke_all(self, phone: str):
        self._tokens = {h: e for h, e in self._load().items() if e["phone"] != phone}
        self._save()

tokens = TokenStore(TOKENS_FILE)

def clean_phone(phone: str) -> str:
    """One spelling per account: tokens, clients and session files are all keyed by it."""
    digits = re.sub(r'\D', '', phone or "")
    return f"+{digits}" if digits else ""

def get_session_name(phone: str) -> str:
    digits = re.sub(r'\D', '', phone)
    return f"session_{digits}"

def get_cors_headers():
    """Which origins may read a response is decided in the guard middleware."""
    return {
        "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
        "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Phone, X-Chunk-Index, X-Total-Chunks, X-File-Name, X-File-Size",
    }

async def handle_options(request):
    return web.Response(headers=get_cors_headers())

def make_client(session) -> TelegramClient:
    return TelegramClient(
        session,
        API_ID,
        API_HASH,
        device_model="UnboundDrive Mobile",
        system_version="Android 14",
        app_version="2.4.0",
        connection_retries=5,
        retry_delay=1,
        auto_reconnect=True,
    )

def session_path_for(phone: str) -> str:
    os.makedirs("server", exist_ok=True)
    return os.path.join("server", get_session_name(phone))

def create_fresh_client(phone: str) -> TelegramClient:
    return make_client(session_path_for(phone))

def get_or_create_client(phone: str):
    phone = clean_phone(phone)
    if phone in active_clients and active_clients[phone].get("client"):
        c = active_clients[phone]["client"]
        is_dead = False
        try:
            if getattr(c, '_sender', None) is None and getattr(c, '_authorized', None) is False:
                is_dead = True
        except Exception:
            pass
        if not is_dead:
            return phone, c

    client = create_fresh_client(phone)
    if phone not in active_clients:
        active_clients[phone] = {
            "client": client,
            "vault_channel_id": None,
        }
    else:
        active_clients[phone]["client"] = client

    return phone, client

async def ensure_connected(client: TelegramClient):
    if not client.is_connected():
        await client.connect()

def get_client_for_request(request):
    """The account the caller's token belongs to, as established by the guard middleware."""
    return request["phone"], request["client"]

# ---------------------------------------------------------------------------
# Login
#
# Every attempt runs on its own throwaway client. The account's active client must
# not be used: asking for a code would let anyone end a running session, and
# Telethon's sign_in() accepts any code on a client that is already logged in.
# ---------------------------------------------------------------------------

LOGIN_TTL_SECONDS = 600
MAX_LOGINS_PER_PHONE = 5

# login_id -> {"phone", "client", "phone_code_hash", "needs_password", "started"}
pending_logins = {}

async def drop_login(login_id: str):
    login = pending_logins.pop(login_id, None)
    if login:
        await close_quietly(login["client"])

async def close_quietly(client):
    try:
        await client.disconnect()
    except Exception as e:
        print(f"[Telegram Bridge] Disconnect notice: {e}", flush=True)

async def drop_old_logins(phone: str):
    expired = time.monotonic() - LOGIN_TTL_SECONDS
    for login_id in [i for i, l in pending_logins.items() if l["started"] < expired]:
        await drop_login(login_id)
    same_phone = [i for i, l in pending_logins.items() if l["phone"] == phone]  # oldest first
    for login_id in same_phone[:max(0, len(same_phone) - MAX_LOGINS_PER_PHONE + 1)]:
        await drop_login(login_id)

def find_login(data):
    login_id = data.get("phone_code_hash") or ""
    login = pending_logins.get(login_id)
    if not login or login["phone"] != clean_phone(data.get("phone_number", "")):
        return login_id, None
    if time.monotonic() - login["started"] > LOGIN_TTL_SECONDS:
        return login_id, None
    return login_id, login

def error_response(message: str, status: int, **extra):
    return web.json_response({"status": "error", "message": message, **extra}, status=status, headers=get_cors_headers())

LOGIN_EXPIRED = "Login expired. Please request a new code."

def describe_code(sent):
    """How long the login code is and where Telegram sent it, for the app to show."""
    kind = getattr(sent, "type", None)
    auth = types.auth
    if isinstance(kind, auth.SentCodeTypeApp):
        sent_to = "to the Telegram app on your other devices"
    elif isinstance(kind, auth.SentCodeTypeEmailCode):
        sent_to = f"by email to {kind.email_pattern}"
    elif isinstance(kind, auth.SentCodeTypeCall):
        sent_to = "in a phone call"
    elif isinstance(kind, auth.SentCodeTypeMissedCall):
        sent_to = "as the last digits of the number that calls you"
    elif isinstance(kind, auth.SentCodeTypeFragmentSms):
        sent_to = f"to {kind.url}"
    elif isinstance(kind, (auth.SentCodeTypeSmsWord, auth.SentCodeTypeSmsPhrase)):
        return {"length": None, "sent_to": "by SMS. It is made of words", "is_text": True}
    elif isinstance(kind, (auth.SentCodeTypeSms, auth.SentCodeTypeFirebaseSms)):
        sent_to = "by SMS"
    else:
        sent_to = ""
    return {"length": getattr(kind, "length", None) or None, "sent_to": sent_to, "is_text": False}

async def sign_in_with_email_code(client, phone, code_hash, code):
    """Telethon's sign_in only knows codes that are sent to the phone."""
    result = await client(functions.auth.SignInRequest(
        phone, code_hash, email_verification=types.EmailVerificationCode(code)))
    if isinstance(result, types.auth.AuthorizationSignUpRequired):
        raise RuntimeError("This phone number is not registered on Telegram yet.")
    return await client._on_login(result.user)

async def handle_send_code(request):
    client = None
    login_id = None
    try:
        phone = clean_phone((await request.json()).get("phone_number", ""))
        if not phone:
            return error_response("Phone number is required.", 400)

        await drop_old_logins(phone)
        client = make_client(MemorySession())

        result = None
        last_error = None
        for attempt in range(3):
            try:
                await ensure_connected(client)
                print(f"[Telegram Bridge] Sending OTP request to {phone} (attempt {attempt+1})...", flush=True)
                result = await client.send_code_request(phone)
                break
            except (errors.AuthRestartError, ConnectionError, OSError) as e:
                print(f"[Telegram Bridge] send_code will retry: {type(e).__name__} {e}", flush=True)
                last_error = e
                await asyncio.sleep(1.0)

        if not result:
            return error_response(str(last_error) or "Connection to Telegram timed out. Please tap Continue again.", 500)

        if isinstance(getattr(result, "type", None), types.auth.SentCodeTypeSetUpEmailRequired):
            return error_response(
                "Telegram wants an email address for this account first. Set a login email in the official "
                "Telegram app under Settings > Privacy and Security, then try again.", 400)

        login_id = secrets.token_urlsafe(24)
        pending_logins[login_id] = {
            "phone": phone,
            "client": client,
            "phone_code_hash": result.phone_code_hash,
            "by_email": isinstance(getattr(result, "type", None), types.auth.SentCodeTypeEmailCode),
            "needs_password": False,
            "started": time.monotonic(),
        }
        print(f"[Telegram Bridge] Telegram OTP dispatched to {phone}", flush=True)

        # The app treats this value as opaque. It gets our login ID instead of Telegram's
        # hash, so an attempt can only be continued by whoever started it.
        return web.json_response(
            {"status": "ok", "phone_code_hash": login_id, "code": describe_code(result)}, headers=get_cors_headers())

    except errors.PhoneNumberInvalidError:
        return error_response("Invalid phone number format for Telegram.", 400)
    except errors.FloodWaitError as e:
        print(f"[Telegram Bridge] Flood wait: wait {e.seconds} seconds.", flush=True)
        return error_response(f"Telegram rate limit: Wait {e.seconds} seconds before requesting another code.", 429, wait_seconds=e.seconds)
    except Exception as e:
        print(f"[Error send_code] {type(e).__name__} {e}", flush=True)
        return error_response(str(e), 500)
    finally:
        if client and not login_id:
            await close_quietly(client)

async def complete_login(login_id: str, user):
    """Telegram confirmed the owner. Makes sure the account has a working client and issues a token."""
    login = pending_logins.pop(login_id)
    phone, login_client = login["phone"], login["client"]

    _, client = get_or_create_client(phone)
    try:
        await ensure_connected(client)
        still_valid = await client.is_user_authorized() and (await client.get_me()).id == user.id
    except Exception as e:
        print(f"[Telegram Bridge] Saved session of {phone} is unusable: {type(e).__name__} {e}", flush=True)
        still_valid = False

    if still_valid:
        # Another device is using this session. Keep it and drop the extra login.
        try:
            await login_client.log_out()
        except Exception as e:
            print(f"[Telegram Bridge] log_out notice: {e}", flush=True)
            await close_quietly(login_client)
    else:
        await close_quietly(client)
        await close_quietly(login_client)
        client = make_client(copy_session(login_client.session, session_path_for(phone)))
        await client.connect()
        active_clients[phone] = {"client": client, "vault_channel_id": None}

    channel_id = await resolve_vault_channel(phone, client)
    print(f"[Telegram Bridge] {phone} logged in", flush=True)
    return web.json_response({
        "status": "authenticated",
        "token": tokens.issue(phone),
        "user": {
            "id": user.id,
            "first_name": user.first_name or "",
            "last_name": user.last_name or "",
            "username": user.username or "",
            "phone": phone,
            "vault_channel_id": channel_id,
        }
    }, headers=get_cors_headers())

def copy_session(source, path: str) -> SQLiteSession:
    """Saves an in-memory login to the account's session file."""
    session = SQLiteSession(path)
    session.set_dc(source.dc_id, source.server_address, source.port)
    session.auth_key = source.auth_key
    session.save()
    return session

async def handle_verify_code(request):
    try:
        data = await request.json()
        login_id, login = find_login(data)
        if not login:
            return error_response(LOGIN_EXPIRED, 400)

        await ensure_connected(login["client"])
        try:
            code = data.get("code", "").strip()
            if login["by_email"]:
                user = await sign_in_with_email_code(login["client"], login["phone"], login["phone_code_hash"], code)
            else:
                user = await login["client"].sign_in(
                    phone=login["phone"],
                    code=code,
                    phone_code_hash=login["phone_code_hash"],
                )
        except errors.SessionPasswordNeededError:
            login["needs_password"] = True
            print(f"[Telegram Bridge] 2FA Password needed for {login['phone']}", flush=True)
            return web.json_response({"status": "2fa_required"}, headers=get_cors_headers())
        return await complete_login(login_id, user)
    except (errors.PhoneCodeInvalidError, errors.PhoneCodeEmptyError,
            errors.CodeInvalidError, errors.CodeEmptyError):
        return error_response("Invalid verification code.", 400)
    except errors.PhoneCodeExpiredError:
        await drop_login(login_id)
        return error_response("Verification code expired. Please request a new one.", 400)
    except errors.FloodWaitError as e:
        return error_response(f"Telegram rate limit: Wait {e.seconds} seconds.", 429, wait_seconds=e.seconds)
    except Exception as e:
        print(f"[Error verify_code] {type(e).__name__} {e}", flush=True)
        return error_response(str(e), 500)

async def handle_verify_2fa(request):
    try:
        data = await request.json()
        login_id, login = find_login(data)
        if not login or not login["needs_password"]:
            return error_response(LOGIN_EXPIRED, 400)

        await ensure_connected(login["client"])
        user = await login["client"].sign_in(password=data.get("password", ""))
        return await complete_login(login_id, user)
    except errors.PasswordHashInvalidError:
        return error_response("Incorrect 2FA password.", 400)
    except errors.FloodWaitError as e:
        return error_response(f"Telegram rate limit: Wait {e.seconds} seconds.", 429, wait_seconds=e.seconds)
    except Exception as e:
        print(f"[Error verify_2fa] {type(e).__name__} {e}", flush=True)
        return error_response(str(e), 500)

async def handle_get_me(request):
    phone, client = get_client_for_request(request)
    try:
        await ensure_connected(client)
        if await client.is_user_authorized():
            me = await client.get_me()
            channel_id = active_clients.get(phone, {}).get("vault_channel_id")
            return web.json_response({
                "status": "authenticated",
                "user": {
                    "id": me.id,
                    "first_name": me.first_name or "",
                    "last_name": me.last_name or "",
                    "username": me.username or "",
                    "phone": me.phone or phone,
                    "vault_channel_id": channel_id,
                }
            }, headers=get_cors_headers())
        else:
            return web.json_response({"status": "unauthorized"}, status=401, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_logout(request):
    try:
        phone, client = get_client_for_request(request)
        tokens.revoke_all(phone)  # first, so they stop working even if Telegram is unreachable
        try:
            await ensure_connected(client)
            if await client.is_user_authorized():
                await client.log_out()
                print(f"[Telegram Bridge] client.log_out() succeeded for {phone}", flush=True)
        except Exception as e:
            print(f"[Telegram Bridge] log_out notice: {e}", flush=True)
        await close_quietly(client)

        session_path = session_path_for(phone)
        for ext in [".session", ".session-journal"]:
            f = session_path + ext
            if os.path.exists(f):
                try:
                    os.remove(f)
                    print(f"[Telegram Bridge] Removed session file {f}", flush=True)
                except Exception as e:
                    print(f"[Telegram Bridge] Error removing {f}: {e}", flush=True)

        active_clients.pop(phone, None)

        print(f"[Telegram Bridge] Fully purged session and logged out {phone}", flush=True)
        return web.json_response({"status": "ok", "message": "Logged out successfully."}, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def find_vault_channels(client):
    """All vault channels of the account. Older versions sometimes created more than one."""
    # The whole dialog list is scanned: with a limit, a vault that dropped down the
    # list was missed and replaced by a new empty one.
    return [
        dialog.id
        async for dialog in client.iter_dialogs(limit=None)
        if dialog.is_channel and "UnboundDrive Personal Vault" in dialog.name
    ]

async def ensure_vault_channel(client):
    """Finds existing UnboundDrive Vault channel or creates a new strictly private channel."""
    try:
        await ensure_connected(client)
        existing = await find_vault_channels(client)
        if existing:
            return existing[0]

        created = await client(CreateChannelRequest(
            title="UnboundDrive Personal Vault",
            about="Strictly Private Zero-Knowledge Vault Storage for UnboundDrive. Do not delete.",
            megagroup=False,
        ))
        channel_id = utils.get_peer_id(created.chats[0])
        print(f"[Telegram Bridge] Created private vault channel: {channel_id}")
        return channel_id
    except Exception as e:
        print(f"[Telegram Bridge] Vault channel notice: {e}")
        return None

async def vault_chat_ids(phone, client):
    """Chats that can hold vault files: every vault channel, then Saved Messages."""
    entry = active_clients.setdefault(phone, {})
    if not entry.get("vault_chat_ids"):
        primary = await resolve_vault_channel(phone, client)
        chats = [primary] if primary else []
        chats += [c for c in await find_vault_channels(client) if c not in chats]
        chats.append((await client.get_me()).id)
        if not primary:
            return chats  # vault lookup failed: try again next time
        entry["vault_chat_ids"] = chats
    return entry["vault_chat_ids"]

def loose_name(name: str) -> str:
    """Older uploads lost Markdown characters in captions (my__file became myfile)."""
    return re.sub(r"[\s*_`~]+", "", name).lower()

# Same rules as lib/core/telegram/vault_messages.dart
VAULT_TAG = re.compile(r"#unbound_vault\s+(.+)$", re.S)
CHUNK_TAG = re.compile(r"#unbound_chunk\s+(.+?)\s*\[part\s+(\d+)\s*/\s*(\d+)\](?:\s+#uid_([0-9a-z]+))?\s*$", re.S)

def is_vault_file(msg) -> bool:
    caption = (msg.message or "") if msg else ""
    return bool(msg and msg.media) and "#unbound_manifest_v1" not in caption and "#unbound_share" not in caption

def message_holds_file(msg, file_name: str) -> bool:
    """Whether a message really is (a part of) the named vault file."""
    if not is_vault_file(msg):
        return False
    caption = (msg.message or "").strip()
    names = {f"Photo_{msg.id}.jpg"}
    if msg.file and msg.file.name:
        names |= {msg.file.name, msg.file.name.replace(".ubd", "")}
    tagged = CHUNK_TAG.search(caption) or VAULT_TAG.search(caption)
    if tagged:
        names.add(tagged.group(1))
    elif caption:
        names.add(caption.split("\n")[0])
    return loose_name(file_name) in {loose_name(n) for n in names}

def part_count_of(msg) -> int:
    chunk = CHUNK_TAG.search((msg.message or "").strip())
    return int(chunk.group(3)) if chunk else 1

async def find_vault_message(phone, client, message_id: int, chat_id, file_name: str):
    """Message IDs repeat across chats: without a known chat, a hit only counts if it holds the named file."""
    for chat in await vault_chat_ids(phone, client):
        if chat_id is not None and chat != chat_id:
            continue
        try:
            msg = await client.get_messages(chat, ids=message_id)
        except ValueError as e:  # the chat is gone. Other errors say nothing about the message
            print(f"[Telegram Bridge] Lookup of {message_id} in {chat} failed: {e}", flush=True)
            continue
        if is_vault_file(msg) if chat_id is not None else message_holds_file(msg, file_name):
            return chat, msg
    return None, None

def cache_path_for(phone: str, chat_id: int, message_id: int) -> str:
    digits = re.sub(r"\D", "", phone)
    return f"server/cache/{digits}/{chat_id}_{message_id}.ubd"

def write_cache(path: str, data: bytes):
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
    except Exception as e:
        print(f"[Telegram Bridge] Cache write notice: {e}", flush=True)

async def handle_upload_chunk(request):
    phone, client = get_client_for_request(request)

    try:
        chunk_bytes = await request.read()
        if not chunk_bytes:
            return web.json_response({"status": "error", "message": "Empty chunk payload."}, status=400, headers=get_cors_headers())

        # Query values arrive decoded, decoding again would change names like "50%20off.pdf"
        file_name = (
            request.query.get("fileName") or
            request.query.get("file_name") or
            urllib.parse.unquote(request.headers.get("X-File-Name", "")) or
            f"vault_upload_{len(chunk_bytes)}.bin"
        )

        chunk_index = request.query.get("chunkIndex") or request.headers.get("X-Chunk-Index", "0")
        total_chunks = request.query.get("totalChunks") or request.headers.get("X-Total-Chunks", "1")
        upload_id = re.sub(r"[^0-9a-z]", "", request.query.get("uploadId", ""))

        chunk_file = io.BytesIO(chunk_bytes)
        chunk_file.name = file_name

        message = None
        for attempt in range(2):
            try:
                await ensure_connected(client)
                if not await client.is_user_authorized():
                    raise RuntimeError("Telegram user not authorized.")

                channel_id = active_clients.get(phone, {}).get("vault_channel_id")
                if not channel_id:
                    channel_id = await ensure_vault_channel(client)
                    if phone in active_clients:
                        active_clients[phone]["vault_channel_id"] = channel_id

                destination = channel_id or "me"
                if total_chunks == "1":
                    caption = f"#unbound_vault {file_name}"
                else:
                    caption = f"#unbound_chunk {file_name} [part {int(chunk_index)+1}/{total_chunks}]"
                    if upload_id:
                        caption += f" #uid_{upload_id}"

                # parse_mode=None: file names are not Markdown
                async with UPLOAD_SEMAPHORE:
                    try:
                        chunk_file.seek(0)
                        message = await client.send_file(
                            destination,
                            file=chunk_file,
                            caption=caption,
                            parse_mode=None,
                            force_document=True,
                        )
                    except Exception as dest_err:
                        print(f"[Telegram Bridge] Upload to {destination} failed ({dest_err}), falling back to 'me'", flush=True)
                        chunk_file.seek(0)
                        message = await client.send_file(
                            "me",
                            file=chunk_file,
                            caption=caption,
                            parse_mode=None,
                            force_document=True,
                        )
                break
            except Exception as client_err:
                print(f"[Telegram Bridge] Upload attempt {attempt+1} failed: {client_err}", flush=True)
                if attempt == 0:
                    try:
                        await client.disconnect()
                    except Exception:
                        pass
                    client = create_fresh_client(phone)
                    await client.connect()
                    active_clients[phone]["client"] = client
                else:
                    return web.json_response({
                        "status": "error",
                        "message": f"Telegram upload failed: {client_err}",
                    }, status=500, headers=get_cors_headers())

        if not message:
            return web.json_response({"status": "error", "message": "Telegram upload failed."}, status=500, headers=get_cors_headers())

        print(f"[Telegram Bridge] Uploaded real MTProto document to Telegram (msg_id: {message.id}, file: {file_name}, size: {len(chunk_bytes)} bytes)", flush=True)

        # Cache to disk for instant zero-latency retrieval
        write_cache(cache_path_for(phone, message.chat_id, message.id), chunk_bytes)

        return web.json_response({
            "status": "ok",
            "telegram_message_id": message.id,
            "chat_id": message.chat_id,
            "size": len(chunk_bytes),
        }, headers=get_cors_headers())

    except errors.FloodWaitError as e:
        return web.json_response({
            "status": "error",
            "message": f"Telegram rate limit: Wait {e.seconds} seconds.",
            "wait_seconds": e.seconds,
        }, status=429, headers=get_cors_headers())
    except Exception as e:
        print(f"[Telegram Bridge upload_chunk fatal error] {e}", flush=True)
        return web.json_response({
            "status": "error",
            "message": f"Upload failed: {e}",
        }, status=500, headers=get_cors_headers())

async def handle_download_chunk(request):
    phone, client = get_client_for_request(request)

    try:
        msg_id = int(request.query["message_id"])
        chat_id = int(request.query["chat_id"]) if request.query.get("chat_id") else None
        file_name = request.query["file_name"]
        part_count = int(request.query["part_count"]) if request.query.get("part_count") else None
    except (KeyError, ValueError):
        return web.json_response({"status": "error", "message": "message_id and file_name are required."}, status=400, headers=get_cors_headers())

    try:
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

        chat_id, message = await find_vault_message(phone, client, msg_id, chat_id, file_name)
        if not message or (part_count is not None and part_count != part_count_of(message)):
            return web.json_response({"status": "error", "message": "Chunk message not found."}, status=404, headers=get_cors_headers())

        cache_file = cache_path_for(phone, chat_id, msg_id)
        if os.path.exists(cache_file):
            print(f"[Telegram Bridge] Serving msg_id {msg_id} directly from local vault cache", flush=True)
            with open(cache_file, "rb") as f:
                downloaded_bytes = f.read()
        else:
            print(f"[Telegram Bridge] Downloading msg_id {msg_id} from Telegram MTProto cloud...", flush=True)
            buffer = io.BytesIO()
            await client.download_media(message, file=buffer)
            downloaded_bytes = buffer.getvalue()
            write_cache(cache_file, downloaded_bytes)

        return web.Response(
            body=downloaded_bytes,
            content_type="application/octet-stream",
            headers=get_cors_headers(),
        )
    except errors.FloodWaitError as e:
        return web.json_response({
            "status": "error",
            "message": f"Telegram rate limit: Wait {e.seconds} seconds.",
            "wait_seconds": e.seconds,
        }, status=429, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

SHARES_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "shares.json")
SHARE_PAGE_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "share_page.html")

def load_shares() -> dict:
    if not os.path.exists(SHARES_FILE):
        return {}
    try:
        with open(SHARES_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}

def save_shares(shares: dict):
    try:
        with open(SHARES_FILE, "w", encoding="utf-8") as f:
            json.dump(shares, f, indent=2)
    except Exception as e:
        print(f"[Telegram Bridge] Failed to save shares.json: {e}", flush=True)

async def resolve_vault_channel(phone: str, client: TelegramClient):
    channel_id = active_clients.get(phone, {}).get("vault_channel_id")
    if not channel_id:
        channel_id = await ensure_vault_channel(client)
        if channel_id and phone in active_clients:
            active_clients[phone]["vault_channel_id"] = channel_id
    return channel_id

# Files the user sent to the vault from Telegram itself, without a vault caption
DIRECT_FILE_TYPES = (".ubd", ".mp4", ".png", ".jpg", ".jpeg", ".pdf", ".zip", ".docx", ".txt", ".webm", ".mkv", ".mov")

async def handle_vault_sync(request):
    phone, client = get_client_for_request(request)

    try:
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "unauthorized"}, status=401, headers=get_cors_headers())

        chats = await vault_chat_ids(phone, client)
        messages = []
        scans = []
        for chat in chats:
            # The vault must be read in full or multi-part files look incomplete.
            # Saved Messages can hold years of unrelated chat, so only its recent part.
            limit = 500 if chat == chats[-1] else 5000
            seen = []
            complete = False
            try:
                async for msg in client.iter_messages(chat, limit=limit, wait_time=0):
                    seen.append(msg.id)
                    if not msg.file:
                        continue
                    caption = msg.message or ""
                    name = msg.file.name or ""
                    if "#unbound_vault" not in caption and "#unbound_chunk" not in caption and not name.lower().endswith(DIRECT_FILE_TYPES):
                        continue
                    messages.append({
                        "id": msg.id,
                        "chat_id": chat,
                        "caption": caption,
                        "file_name": name,
                        "size": msg.file.size or 0,
                        "date": msg.date.isoformat(),
                    })
                complete = len(seen) < limit
            except errors.UnauthorizedError:
                raise
            except Exception as e:
                print(f"[Telegram Bridge] Sync scan notice for {chat}: {e}", flush=True)
            # Lets the app notice files that were deleted on another device
            scans.append({"chat_id": chat, "message_ids": seen, "complete": complete})

        # The app groups messages into files, with the same rules as on the phone
        print(f"[Telegram Bridge] Sync found {len(messages)} vault message(s) for {phone}", flush=True)
        return web.json_response({"status": "ok", "messages": messages, "chats": scans}, headers=get_cors_headers())

    except errors.UnauthorizedError:  # the user ended this session from another Telegram app
        return error_response("Unauthorized.", 401)
    except Exception as e:
        print(f"[Telegram Bridge sync error] {e}", flush=True)
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

def parse_message_refs(data):
    """[(message_id, chat_id or None, file_name)], or None if the request is malformed."""
    try:
        return [
            (int(m["message_id"]), int(m["chat_id"]) if m.get("chat_id") is not None else None, m["file_name"])
            for m in data["messages"]
        ]
    except (KeyError, TypeError, ValueError):
        return None

async def handle_exists(request):
    """Tells which messages are still there, so a resumed upload does not rely on deleted parts."""
    phone, client = get_client_for_request(request)
    try:
        refs = parse_message_refs(await request.json())
        if refs is None:
            return error_response("messages with message_id and file_name are required.", 400)
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return error_response("Unauthorized.", 401)
        exists = [(await find_vault_message(phone, client, *ref))[1] is not None for ref in refs]
        return web.json_response({"status": "ok", "exists": exists}, headers=get_cors_headers())
    except Exception as e:
        return error_response(str(e), 500)

async def handle_delete(request):
    phone, client = get_client_for_request(request)

    try:
        data = await request.json()
        # Telegram deletes by bare ID outside channels, so deleting an unverified ID
        # from Saved Messages would remove that message from any private chat.
        refs = parse_message_refs(data)
        if refs is None:
            return error_response("messages with message_id and file_name are required.", 400)

        await ensure_connected(client)
        if not await client.is_user_authorized():
            return error_response("Unauthorized.", 401)

        ids_by_chat = {}
        for message_id, chat_id, file_name in refs:
            chat, msg = await find_vault_message(phone, client, message_id, chat_id, file_name)
            if msg:
                ids_by_chat.setdefault(chat, []).append(msg.id)

        for chat, ids in ids_by_chat.items():
            await client.delete_messages(chat, ids)
            for mid in ids:
                try:
                    os.remove(cache_path_for(phone, chat, mid))
                except FileNotFoundError:
                    pass

        deleted = sum(len(ids) for ids in ids_by_chat.values())
        print(f"[Telegram Bridge] Deleted {deleted} vault message(s) for {phone}", flush=True)
        return web.json_response({"status": "ok", "deleted": deleted}, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_create_share_chunk(request):
    phone, client = get_client_for_request(request)

    try:
        chunk_bytes = await request.read()
        if not chunk_bytes:
            return web.json_response({"status": "error", "message": "Empty share payload."}, status=400, headers=get_cors_headers())

        share_id = re.sub(r'[^a-zA-Z0-9_-]', '', request.query.get("shareId", "")).strip()
        if not share_id:
            return web.json_response({"status": "error", "message": "shareId is required."}, status=400, headers=get_cors_headers())

        chunk_index = int(request.query.get("chunkIndex", "0"))
        total_chunks = int(request.query.get("totalChunks", "1"))
        file_name = urllib.parse.unquote(request.query.get("fileName", "shared_file.bin"))
        total_size = int(request.query.get("totalSize", str(len(chunk_bytes))))

        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "error", "message": "Telegram session unauthorized."}, status=401, headers=get_cors_headers())

        existing = load_shares().get(share_id)
        if existing and clean_phone(existing.get("phone")) != phone:
            return error_response("This share belongs to another account.", 403)

        channel_id = await resolve_vault_channel(phone, client)
        destination = channel_id or "me"

        chunk_file = io.BytesIO(chunk_bytes)
        chunk_file.name = f"share_{share_id}_{chunk_index}.ubd"
        caption = f"#unbound_share {share_id} {file_name} [part {chunk_index + 1}/{total_chunks}]"

        async with UPLOAD_SEMAPHORE:
            try:
                msg = await client.send_file(destination, file=chunk_file, caption=caption, parse_mode=None, force_document=True)
            except Exception:
                chunk_file.seek(0)
                destination = "me"
                msg = await client.send_file("me", file=chunk_file, caption=caption, parse_mode=None, force_document=True)

        os.makedirs("server/cache", exist_ok=True)
        cache_path = f"server/cache/share_{share_id}_{chunk_index}.ubd"
        with open(cache_path, "wb") as f:
            f.write(chunk_bytes)

        shares = load_shares()
        entry = shares.get(share_id, {
            "share_id": share_id,
            "name": file_name,
            "size": total_size,
            "extension": file_name.split(".")[-1].lower() if "." in file_name else "",
            "total_chunks": total_chunks,
            "phone": phone,
            "channel_id": destination,
            "active": True,
            "created_at": datetime.now().isoformat(),
            "chunks": {},
        })
        entry["active"] = True
        entry["total_chunks"] = total_chunks
        entry["chunks"][str(chunk_index)] = msg.id
        shares[share_id] = entry
        save_shares(shares)

        print(f"[Telegram Bridge] Published Zero-Knowledge share {share_id} part {chunk_index+1}/{total_chunks} (msg_id: {msg.id})", flush=True)
        return web.json_response({
            "status": "ok",
            "share_id": share_id,
            "telegram_message_id": msg.id,
        }, headers=get_cors_headers())
    except Exception as e:
        print(f"[Telegram Bridge] create_share_chunk error: {e}", flush=True)
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_revoke_share(request):
    phone, client = get_client_for_request(request)
    try:
        data = await request.json()
        share_id = re.sub(r'[^a-zA-Z0-9_-]', '', data.get("share_id", "")).strip()
        if not share_id:
            return web.json_response({"status": "error", "message": "share_id required"}, status=400, headers=get_cors_headers())

        shares = load_shares()
        entry = shares.get(share_id)
        if entry and clean_phone(entry.get("phone")) != phone:
            return error_response("This share belongs to another account.", 403)

        if entry:
            del shares[share_id]
            save_shares(shares)
            for idx_str, msg_id in (entry.get("chunks") or {}).items():
                cache_path = f"server/cache/share_{share_id}_{idx_str}.ubd"
                if os.path.exists(cache_path):
                    try:
                        os.remove(cache_path)
                    except Exception:
                        pass
            try:
                await ensure_connected(client)
                msg_ids = [int(m) for m in (entry.get("chunks") or {}).values()]
                dest = entry.get("channel_id") or "me"
                if msg_ids:
                    await client.delete_messages(dest, msg_ids)
            except Exception as e:
                print(f"[Telegram Bridge] Share Telegram delete notice: {e}", flush=True)

        print(f"[Telegram Bridge] Revoked public share {share_id}", flush=True)
        return web.json_response({"status": "ok"}, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_share_page(request):
    if not os.path.exists(SHARE_PAGE_PATH):
        return web.Response(text="Share viewer not found.", status=404)
    with open(SHARE_PAGE_PATH, "r", encoding="utf-8") as f:
        html = f.read()
    return web.Response(text=html, content_type="text/html", headers=get_cors_headers())

async def handle_share_info(request):
    share_id = re.sub(r'[^a-zA-Z0-9_-]', '', request.match_info.get("share_id", ""))
    shares = load_shares()
    entry = shares.get(share_id)
    if not entry or not entry.get("active", False):
        return web.json_response({"status": "error", "message": "Share link not found or revoked."}, status=404, headers=get_cors_headers())
    return web.json_response({
        "share_id": share_id,
        "name": entry["name"],
        "size": entry["size"],
        "extension": entry.get("extension", ""),
        "total_chunks": entry["total_chunks"],
    }, headers=get_cors_headers())

async def handle_share_chunk_download(request):
    share_id = re.sub(r'[^a-zA-Z0-9_-]', '', request.match_info.get("share_id", ""))
    idx_str = request.match_info.get("index", "0")
    if not idx_str.isdigit():  # it becomes part of a file name below
        return error_response("Shared chunk missing.", 404)
    shares = load_shares()
    entry = shares.get(share_id)
    if not entry or not entry.get("active", False):
        return web.json_response({"status": "error", "message": "Share link not found or revoked."}, status=404, headers=get_cors_headers())

    cache_path = f"server/cache/share_{share_id}_{idx_str}.ubd"
    if os.path.exists(cache_path):
        with open(cache_path, "rb") as f:
            return web.Response(body=f.read(), content_type="application/octet-stream", headers=get_cors_headers())

    # Fallback: download from Telegram using owner's saved session even if owner's phone is offline
    msg_id = (entry.get("chunks") or {}).get(str(idx_str))
    owner_phone = entry.get("phone")
    if not msg_id or not owner_phone:
        return web.json_response({"status": "error", "message": "Shared chunk missing."}, status=404, headers=get_cors_headers())

    try:
        _, client = get_or_create_client(owner_phone)
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "error", "message": "Owner session unavailable."}, status=503, headers=get_cors_headers())

        dest = entry.get("channel_id") or "me"
        msg = await client.get_messages(dest, ids=int(msg_id))
        if not msg or not msg.media:
            return web.json_response({"status": "error", "message": "Telegram share message not found."}, status=404, headers=get_cors_headers())

        buf = io.BytesIO()
        await client.download_media(msg, file=buf)
        buf.seek(0)
        raw = buf.read()
        os.makedirs("server/cache", exist_ok=True)
        with open(cache_path, "wb") as f:
            f.write(raw)
        return web.Response(body=raw, content_type="application/octet-stream", headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

MANIFEST_TAG = "#unbound_manifest_v1"
KEPT_MANIFESTS = 5

async def manifest_messages(phone, client):
    """The latest file lists of all vault channels, newest first."""
    found = []
    for chat in await vault_chat_ids(phone, client):
        async for msg in client.iter_messages(chat, limit=20, search=MANIFEST_TAG):
            if msg.media and (msg.message or "").strip() == MANIFEST_TAG:
                found.append(msg)
    return sorted(found, key=lambda m: (m.date, m.id), reverse=True)

async def handle_sync_manifest(request):
    phone, client = get_client_for_request(request)

    try:
        manifest_bytes = await request.read()
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

        channel_id = await resolve_vault_channel(phone, client)
        dest = channel_id or "me"

        file_obj = io.BytesIO(manifest_bytes)
        file_obj.name = "UnboundDrive file list - do not delete.ubd"

        msg = await client.send_file(
            dest,
            file=file_obj,
            caption=MANIFEST_TAG,
            parse_mode=None,
            force_document=True,
        )
        try:
            # Every change adds a list, so old ones would pile up in the channel
            old = [m.id for m in await manifest_messages(phone, client) if m.chat_id == msg.chat_id][KEPT_MANIFESTS:]
            if old:
                await client.delete_messages(msg.chat_id, old)
        except Exception as e:
            print(f"[Telegram Bridge] Old file lists were not removed: {e}", flush=True)

        return web.json_response({"status": "ok", "message_id": msg.id}, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_get_manifest(request):
    phone, client = get_client_for_request(request)

    try:
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

        skip = request.query.get("skip", "0")
        messages = (await manifest_messages(phone, client))[int(skip) if skip.isdigit() else 0:]
        if not messages:
            return web.json_response({"status": "not_found"}, status=404, headers=get_cors_headers())

        buffer = io.BytesIO()
        await client.download_media(messages[0], file=buffer)
        buffer.seek(0)

        return web.Response(
            body=buffer.read(),
            content_type="application/octet-stream",
            headers=get_cors_headers(),
        )
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

# ---------------------------------------------------------------------------
# Access control
# ---------------------------------------------------------------------------

LOGIN_HANDLERS = {handle_send_code, handle_verify_code, handle_verify_2fa}
SHARE_HANDLERS = {handle_share_page, handle_share_info, handle_share_chunk_download}  # public by design

# Pages that may use the bridge. The web app runs on this PC; add others with
# UNBOUND_ALLOWED_ORIGINS=https://drive.example.com,https://...
LOCAL_ORIGIN = re.compile(r"https?://(localhost|127\.0\.0\.1|\[::1\])(:\d+)?")
EXTRA_ORIGINS = {o.strip().rstrip("/") for o in os.environ.get("UNBOUND_ALLOWED_ORIGINS", "").split(",") if o.strip()}

def origin_allowed(origin: str) -> bool:
    return bool(LOCAL_ORIGIN.fullmatch(origin)) or origin in EXTRA_ORIGINS

def authenticate(request) -> bool:
    scheme, _, token = request.headers.get("Authorization", "").partition(" ")
    phone = tokens.phone_for(token.strip()) if scheme.lower() == "bearer" else None
    if not phone:
        return False
    # The token decides the account. A different phone in the request means the app mixed up accounts.
    claimed = request.query.get("phone") or request.headers.get("X-Phone")
    if claimed and clean_phone(claimed) != phone:
        return False
    request["phone"], request["client"] = get_or_create_client(phone)
    return True

@web.middleware
async def guard(request, handler):
    """Every route needs a token unless it is listed above, so a new route is private by default."""
    route = request.match_info.handler
    origin = request.headers.get("Origin")
    is_share = route in SHARE_HANDLERS

    if origin and not is_share and not origin_allowed(origin):
        return error_response("Origin not allowed.", 403)

    if is_share or route in LOGIN_HANDLERS or route is handle_options or authenticate(request):
        response = await handler(request)
    else:
        response = error_response("Please log in.", 401)

    if origin:
        response.headers["Access-Control-Allow-Origin"] = "*" if is_share else origin
        response.headers["Vary"] = "Origin"
    return response

def create_app() -> web.Application:
    app = web.Application(client_max_size=1024 * 1024 * 100, middlewares=[guard])
    app.router.add_route("OPTIONS", "/{tail:.*}", handle_options)
    app.router.add_post("/api/auth/send_code", handle_send_code)
    app.router.add_post("/api/auth/verify_code", handle_verify_code)
    app.router.add_post("/api/auth/verify_2fa", handle_verify_2fa)
    app.router.add_post("/api/auth/logout", handle_logout)
    app.router.add_get("/api/auth/me", handle_get_me)
    app.router.add_post("/api/drive/upload_chunk", handle_upload_chunk)
    app.router.add_get("/api/drive/download_chunk", handle_download_chunk)
    app.router.add_get("/api/drive/sync", handle_vault_sync)
    app.router.add_get("/api/vault/sync", handle_vault_sync)
    app.router.add_post("/api/drive/delete", handle_delete)
    app.router.add_post("/api/drive/exists", handle_exists)
    app.router.add_post("/api/drive/sync_manifest", handle_sync_manifest)
    app.router.add_get("/api/drive/get_manifest", handle_get_manifest)
    app.router.add_post("/api/drive/create_share_chunk", handle_create_share_chunk)
    app.router.add_post("/api/drive/revoke_share", handle_revoke_share)
    app.router.add_get("/api/share/{share_id}/info", handle_share_info)
    app.router.add_get("/api/share/{share_id}/chunk/{index}", handle_share_chunk_download)
    app.router.add_get("/s/{share_id}", handle_share_page)
    return app

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="UnboundDrive Telegram bridge")
    parser.add_argument(
        "--lan", action="store_true",
        help="accept connections from other devices. Needed for share links and for sharing from a phone",
    )
    parser.add_argument("--tls-cert", help="certificate file, to serve HTTPS directly. Needs --tls-key as well")
    parser.add_argument("--tls-key", help="private key file for --tls-cert")
    args = parser.parse_args()
    if bool(args.tls_cert) != bool(args.tls_key):
        parser.error("--tls-cert and --tls-key belong together")
    tls = None
    if args.tls_cert:
        tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
        tls.load_cert_chain(args.tls_cert, args.tls_key)
    host = "0.0.0.0" if args.lan else "127.0.0.1"
    print("==================================================")
    print("  [+] UnboundDrive Scalable MTProto Bridge v2.5  ")
    print("  [*] Auto-Reconnect & Fault-Tolerant Session     ")
    print(f"  [*] Listening on {'https' if tls else 'http'}://{host}:8086")
    if API_ID == 2040:
        print("  [!] Using the API ID of Telegram Desktop. Get your own, see README.md.")
    if host == "127.0.0.1":
        print("  [*] Only this PC can connect. Start with --lan to use share links or a phone.")
    print("==================================================")
    web.run_app(create_app(), host=host, port=8086, ssl_context=tls)
