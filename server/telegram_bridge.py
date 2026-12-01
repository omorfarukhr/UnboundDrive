import os
import sys
import re
import io
import json
import asyncio
import urllib.parse
from datetime import datetime

# Ensure UTF-8 output on Windows console so emojis in user names never cause UnicodeEncodeError
if sys.platform == "win32":
    try:
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
        sys.stderr.reconfigure(encoding='utf-8', errors='replace')
    except Exception:
        sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='utf-8', errors='replace')
        sys.stderr = io.TextIOWrapper(sys.stderr.buffer, encoding='utf-8', errors='replace')

from aiohttp import web
from telethon import TelegramClient, errors
from telethon.tl.functions.channels import CreateChannelRequest

# Telegram API credentials (official desktop client fallback or .env)
API_ID = int(os.environ.get("TELEGRAM_API_ID", "2040"))
API_HASH = os.environ.get("TELEGRAM_API_HASH", "b18441a1ff607e10a989891a5462e627")

# Active clients map: clean_phone -> {"client": TelegramClient, "phone_code_hash": str, "vault_channel_id": int}
active_clients = {}

# Active concurrency limiter: max 8 concurrent MTProto file uploads to prevent rate limit starvation
UPLOAD_SEMAPHORE = asyncio.Semaphore(8)

ACTIVE_HASHES_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "active_hashes.json")

def get_saved_hash(phone: str) -> str:
    digits = re.sub(r'\D', '', phone)
    if not os.path.exists(ACTIVE_HASHES_FILE):
        return ""
    try:
        with open(ACTIVE_HASHES_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
            return data.get(digits, "")
    except Exception as e:
        print(f"[Telegram Bridge] get_saved_hash error: {e}", flush=True)
        return ""

def save_hash(phone: str, hash_val: str):
    digits = re.sub(r'\D', '', phone)
    data = {}
    if os.path.exists(ACTIVE_HASHES_FILE):
        try:
            with open(ACTIVE_HASHES_FILE, "r", encoding="utf-8") as f:
                data = json.load(f)
        except Exception:
            data = {}
    data[digits] = hash_val
    try:
        with open(ACTIVE_HASHES_FILE, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
        print(f"[Telegram Bridge] Saved active hash for {phone}: {hash_val}", flush=True)
    except Exception as e:
        print(f"[Telegram Bridge] Failed to save active hash: {e}", flush=True)

def remove_hash(phone: str):
    digits = re.sub(r'\D', '', phone)
    if os.path.exists(ACTIVE_HASHES_FILE):
        try:
            with open(ACTIVE_HASHES_FILE, "r", encoding="utf-8") as f:
                data = json.load(f)
            if digits in data:
                del data[digits]
                with open(ACTIVE_HASHES_FILE, "w", encoding="utf-8") as f:
                    json.dump(data, f, indent=2)
        except Exception:
            pass

def clean_phone(phone: str) -> str:
    return re.sub(r'[^\d+]', '', phone).strip()

def get_session_name(phone: str) -> str:
    digits = re.sub(r'\D', '', phone)
    return f"session_{digits}"

def get_cors_headers():
    return {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, POST, OPTIONS, PUT, DELETE",
        "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Phone, X-Chunk-Index, X-Total-Chunks, X-File-Name, X-File-Size, *",
    }

async def handle_options(request):
    return web.Response(headers=get_cors_headers())

def create_fresh_client(phone: str) -> TelegramClient:
    phone = clean_phone(phone)
    os.makedirs("server", exist_ok=True)
    session_file = os.path.join("server", get_session_name(phone))
    return TelegramClient(
        session_file,
        API_ID,
        API_HASH,
        device_model="UnboundDrive Mobile",
        system_version="Android 14",
        app_version="2.4.0",
        connection_retries=5,
        retry_delay=1,
        auto_reconnect=True,
    )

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
            "phone_code_hash": None,
            "vault_channel_id": None,
        }
    else:
        active_clients[phone]["client"] = client

    return phone, client

async def ensure_connected(client: TelegramClient):
    if not client.is_connected():
        await client.connect()

def get_client_for_request(request):
    phone = (
        request.query.get("phone") or 
        request.query.get("phone_number") or 
        request.headers.get("X-Phone", "")
    ).strip()
    phone = clean_phone(phone)

    # Strictly scope to requested phone. NEVER auto-inherit another user's session!
    if phone:
        return get_or_create_client(phone)
    return "guest", None

async def handle_send_code(request):
    try:
        data = await request.json()
        raw_phone = data.get("phone_number", "").strip()
        if not raw_phone:
            return web.json_response(
                {"status": "error", "message": "Phone number is required."},
                status=400,
                headers=get_cors_headers(),
            )

        phone, client = get_or_create_client(raw_phone)
        await ensure_connected(client)

        # If client is already authorized, force clean logout so Telegram actually dispatches a fresh OTP!
        if await client.is_user_authorized():
            print(f"[Telegram Bridge] Client {phone} was already authorized. Logging out to enforce fresh OTP login.", flush=True)
            try:
                await client.log_out()
            except Exception:
                pass
            try:
                await client.disconnect()
            except Exception:
                pass
            session_path = f"server/session_{phone}"
            for ext in [".session", ".session-journal"]:
                f = session_path + ext
                if os.path.exists(f):
                    try:
                        os.remove(f)
                    except Exception:
                        pass
            remove_hash(phone)
            client = create_fresh_client(phone)
            await client.connect()
            active_clients[phone] = {
                "client": client,
                "phone_code_hash": None,
                "vault_channel_id": None,
            }

        result = None
        last_error = None
        remove_hash(phone)  # ensure we never use a stale hash for a new login request

        for attempt in range(3):
            try:
                await ensure_connected(client)
                print(f"[Telegram Bridge] Sending OTP request to {phone} (attempt {attempt+1})...", flush=True)
                result = await client.send_code_request(phone)
                break
            except errors.AuthRestartError as e:
                print(f"[Telegram Bridge] AuthRestartError: {e}", flush=True)
                last_error = e
                await asyncio.sleep(1.0)
                await ensure_connected(client)
            except (ConnectionError, OSError) as e:
                print(f"[Telegram Bridge] Connection error: {e}", flush=True)
                last_error = e
                await asyncio.sleep(1.0)
                await ensure_connected(client)
            except errors.FloodWaitError as e:
                print(f"[Telegram Bridge] FloodWaitError: wait {e.seconds}s", flush=True)
                return web.json_response({
                    "status": "error",
                    "message": f"Telegram rate limit: Wait {e.seconds} seconds before requesting another code.",
                    "wait_seconds": e.seconds
                }, status=429, headers=get_cors_headers())
            except errors.PhoneNumberInvalidError:
                return web.json_response({
                    "status": "error",
                    "message": "Invalid phone number format for Telegram."
                }, status=400, headers=get_cors_headers())
            except Exception as e:
                print(f"[Telegram Bridge] Unexpected send_code error: {type(e)} {e}", flush=True)
                last_error = e
                break

        if not result:
            err_msg = str(last_error) if last_error else "Connection to Telegram timed out. Please tap Continue again."
            return web.json_response(
                {"status": "error", "message": err_msg},
                status=500,
                headers=get_cors_headers(),
            )

        active_clients[phone]["phone_code_hash"] = result.phone_code_hash
        save_hash(phone, result.phone_code_hash)
        print(f"[Telegram Bridge] Real Telegram OTP dispatched to {phone} (Hash: {result.phone_code_hash})")

        return web.json_response({
            "status": "ok",
            "phone_code_hash": result.phone_code_hash,
        }, headers=get_cors_headers())

    except errors.PhoneNumberInvalidError:
        return web.json_response(
            {"status": "error", "message": "Invalid phone number format for Telegram."},
            status=400,
            headers=get_cors_headers(),
        )
    except errors.FloodWaitError as e:
        print(f"[Telegram Bridge] Flood wait: wait {e.seconds} seconds.")
        return web.json_response(
            {"status": "error", "message": f"Telegram rate limit: Wait {e.seconds} seconds.", "wait_seconds": e.seconds},
            status=429,
            headers=get_cors_headers(),
        )
    except Exception as e:
        print(f"[Error send_code] {e}")
        return web.json_response(
            {"status": "error", "message": str(e)},
            status=500,
            headers=get_cors_headers(),
        )

async def handle_verify_code(request):
    try:
        data = await request.json()
        raw_phone = data.get("phone_number", "").strip()
        code = data.get("code", "").strip()
        phone_code_hash = data.get("phone_code_hash", "").strip()

        phone, client = get_or_create_client(raw_phone)
        await ensure_connected(client)

        if not phone_code_hash:
            phone_code_hash = active_clients.get(phone, {}).get("phone_code_hash") or get_saved_hash(phone)

        if not phone_code_hash:
            return web.json_response({
                "status": "error",
                "message": "OTP session expired. Please tap Resend Code.",
            }, status=400, headers=get_cors_headers())

        try:
            user = await client.sign_in(phone=phone, code=code, phone_code_hash=phone_code_hash)
            try:
                print(f"[Telegram Bridge] Authenticated successfully as {user.first_name} ({user.id})")
            except Exception:
                pass
            remove_hash(phone)

            channel_id = await ensure_vault_channel(client)
            active_clients[phone]["vault_channel_id"] = channel_id

            return web.json_response({
                "status": "authenticated",
                "user": {
                    "id": user.id,
                    "first_name": user.first_name or "",
                    "last_name": user.last_name or "",
                    "username": user.username or "",
                    "phone": phone,
                    "vault_channel_id": channel_id,
                }
            }, headers=get_cors_headers())

        except errors.SessionPasswordNeededError:
            print(f"[Telegram Bridge] 2FA Password needed for {phone}")
            return web.json_response({"status": "2fa_required"}, headers=get_cors_headers())
        except errors.PhoneCodeInvalidError:
            return web.json_response(
                {"status": "error", "message": "Invalid verification code."},
                status=400,
                headers=get_cors_headers(),
            )
        except errors.PhoneCodeExpiredError:
            remove_hash(phone)
            return web.json_response(
                {"status": "error", "message": "Verification code expired. Please request a new one."},
                status=400,
                headers=get_cors_headers(),
            )
    except Exception as e:
        print(f"[Error verify_code] {e}")
        return web.json_response(
            {"status": "error", "message": str(e)},
            status=500,
            headers=get_cors_headers(),
        )

async def handle_verify_2fa(request):
    try:
        data = await request.json()
        raw_phone = data.get("phone_number", "").strip()
        password = data.get("password", "")

        phone, client = get_or_create_client(raw_phone)
        await ensure_connected(client)

        user = await client.sign_in(password=password)
        try:
            print(f"[Telegram Bridge] 2FA Authenticated successfully as {user.first_name}")
        except Exception:
            pass

        channel_id = await ensure_vault_channel(client)
        active_clients[phone]["vault_channel_id"] = channel_id

        return web.json_response({
            "status": "authenticated",
            "user": {
                "id": user.id,
                "first_name": user.first_name or "",
                "last_name": user.last_name or "",
                "username": user.username or "",
                "phone": phone,
                "vault_channel_id": channel_id,
            }
        }, headers=get_cors_headers())
    except errors.PasswordHashInvalidError:
        return web.json_response(
            {"status": "error", "message": "Incorrect 2FA password."},
            status=400,
            headers=get_cors_headers(),
        )
    except Exception as e:
        return web.json_response(
            {"status": "error", "message": str(e)},
            status=500,
            headers=get_cors_headers(),
        )

async def handle_get_me(request):
    phone, client = get_client_for_request(request)
    if not client:
        return web.json_response({"status": "unauthorized"}, status=401, headers=get_cors_headers())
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
        if client:
            try:
                await ensure_connected(client)
                if await client.is_user_authorized():
                    await client.log_out()
                    print(f"[Telegram Bridge] client.log_out() succeeded for {phone}", flush=True)
            except Exception as e:
                print(f"[Telegram Bridge] log_out notice: {e}", flush=True)
            try:
                await client.disconnect()
            except Exception:
                pass

        session_path = f"server/session_{phone}"
        for ext in [".session", ".session-journal"]:
            f = session_path + ext
            if os.path.exists(f):
                try:
                    os.remove(f)
                    print(f"[Telegram Bridge] Removed session file {f}", flush=True)
                except Exception as e:
                    print(f"[Telegram Bridge] Error removing {f}: {e}", flush=True)

        remove_hash(phone)
        if phone in active_clients:
            del active_clients[phone]

        print(f"[Telegram Bridge] Fully purged session and logged out {phone}", flush=True)
        return web.json_response({"status": "ok", "message": "Logged out successfully."}, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def ensure_vault_channel(client):
    """Finds existing UnboundDrive Vault channel or creates a new strictly private channel."""
    try:
        await ensure_connected(client)
        async for dialog in client.iter_dialogs(limit=100):
            if dialog.is_channel and "UnboundDrive Personal Vault" in dialog.name:
                return dialog.id

        created = await client(CreateChannelRequest(
            title="UnboundDrive Personal Vault",
            about="Strictly Private Zero-Knowledge Vault Storage for UnboundDrive. Do not delete.",
            megagroup=False,
        ))
        channel = created.chats[0]
        print(f"[Telegram Bridge] Created private vault channel: {channel.id}")
        return channel.id
    except Exception as e:
        print(f"[Telegram Bridge] Vault channel notice: {e}")
        return None

async def handle_upload_chunk(request):
    phone, client = get_client_for_request(request)

    try:
        chunk_bytes = await request.read()
        if not chunk_bytes:
            return web.json_response({"status": "error", "message": "Empty chunk payload."}, status=400, headers=get_cors_headers())

        raw_name = (
            request.query.get("fileName") or 
            request.query.get("file_name") or 
            request.headers.get("X-File-Name")
        )
        if raw_name:
            file_name = urllib.parse.unquote(raw_name)
        else:
            file_name = f"vault_upload_{len(chunk_bytes)}.bin"

        chunk_index = request.query.get("chunkIndex") or request.headers.get("X-Chunk-Index", "0")
        total_chunks = request.query.get("totalChunks") or request.headers.get("X-Total-Chunks", "1")

        if not client or phone == "guest":
            return web.json_response({"status": "error", "message": "Unauthorized. Please log in first."}, status=401, headers=get_cors_headers())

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

                async with UPLOAD_SEMAPHORE:
                    try:
                        chunk_file.seek(0)
                        message = await client.send_file(
                            destination,
                            file=chunk_file,
                            caption=caption,
                            force_document=True,
                        )
                    except Exception as dest_err:
                        print(f"[Telegram Bridge] Upload to {destination} failed ({dest_err}), falling back to 'me'", flush=True)
                        chunk_file.seek(0)
                        message = await client.send_file(
                            "me",
                            file=chunk_file,
                            caption=caption,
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
        os.makedirs("server/cache", exist_ok=True)
        try:
            with open(f"server/cache/{message.id}.ubd", "wb") as f:
                f.write(chunk_bytes)
        except Exception:
            pass

        return web.json_response({
            "status": "ok",
            "telegram_message_id": message.id,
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
    if not client:
        return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

    msg_id = request.query.get("message_id")
    if not msg_id:
        return web.json_response({"status": "error", "message": "message_id is required."}, status=400, headers=get_cors_headers())

    # 1. Check local disk cache first for instant response
    cache_file = f"server/cache/{msg_id}.ubd"
    if os.path.exists(cache_file):
        try:
            print(f"[Telegram Bridge] Serving msg_id {msg_id} directly from local vault cache", flush=True)
            with open(cache_file, "rb") as f:
                cached_bytes = f.read()
            return web.Response(
                body=cached_bytes,
                content_type="application/octet-stream",
                headers=get_cors_headers(),
            )
        except Exception as e:
            print(f"[Telegram Bridge] Cache read notice: {e}", flush=True)

    try:
        await ensure_connected(client)
        channel_id = active_clients.get(phone, {}).get("vault_channel_id")
        if not channel_id:
            channel_id = await ensure_vault_channel(client)

        message = None
        if channel_id:
            try:
                message = await client.get_messages(channel_id, ids=int(msg_id))
            except Exception:
                pass
        if not message or not message.media:
            try:
                message = await client.get_messages("me", ids=int(msg_id))
            except Exception:
                pass

        if not message or not message.media:
            return web.json_response({"status": "error", "message": "Chunk message not found."}, status=404, headers=get_cors_headers())

        print(f"[Telegram Bridge] Downloading msg_id {msg_id} from Telegram MTProto cloud...", flush=True)
        buffer = io.BytesIO()
        await client.download_media(message, file=buffer)
        buffer.seek(0)
        downloaded_bytes = buffer.read()

        # Cache on disk so subsequent requests are instant
        try:
            os.makedirs("server/cache", exist_ok=True)
            with open(cache_file, "wb") as f:
                f.write(downloaded_bytes)
            print(f"[Telegram Bridge] Cached msg_id {msg_id} ({len(downloaded_bytes)} bytes) to local disk", flush=True)
        except Exception:
            pass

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

async def handle_vault_sync(request):
    phone, client = get_client_for_request(request)
    if not client:
        return web.json_response({"status": "unauthorized"}, status=401, headers=get_cors_headers())

    try:
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "unauthorized"}, status=401, headers=get_cors_headers())

        channel_id = await resolve_vault_channel(phone, client)
        destinations = [d for d in [channel_id, "me"] if d is not None]
        file_map = {}

        for dest in destinations:
            try:
                async for msg in client.iter_messages(dest, limit=200):
                    caption = msg.message or ""
                    # Skip internal manifest and public-share mirror messages
                    if "#unbound_manifest_v1" in caption or "#unbound_share" in caption:
                        continue

                    is_vault_msg = (
                        "#unbound_vault" in caption or
                        "#unbound_chunk" in caption or
                        (msg.file and msg.file.name and any(
                            msg.file.name.lower().endswith(ext)
                            for ext in [".ubd", ".mp4", ".png", ".jpg", ".jpeg", ".pdf", ".zip", ".docx", ".txt", ".webm", ".mkv", ".mov"]
                        ))
                    )
                    if not is_vault_msg:
                        continue

                    file_name = None
                    if "#unbound_vault" in caption:
                        file_name = caption.replace("#unbound_vault", "").strip().split(" [part")[0].strip()
                    elif "#unbound_chunk" in caption:
                        file_name = caption.replace("#unbound_chunk", "").strip().split(" [part")[0].strip()
                    elif msg.file and msg.file.name:
                        file_name = msg.file.name.replace(".ubd", "")

                    if not file_name or file_name.startswith("Telegram_File_") or file_name == "vault_ledger":
                        continue

                    # Parse "[part X/Y]" for accurate chunk ordering
                    part_match = re.search(r'\[part\s+(\d+)\s*/\s*(\d+)\]', caption)
                    part_index = (int(part_match.group(1)) - 1) if part_match else 0
                    total_parts = int(part_match.group(2)) if part_match else 1

                    chunk_size = msg.file.size if msg.file else 0
                    msg_date = msg.date.isoformat() if msg.date else datetime.now().isoformat()

                    chunk_obj = {
                        "index": part_index,
                        "telegramMessageId": msg.id,
                        "telegram_message_id": msg.id,
                        "sha256Hash": "tg_verified",
                        "byteLength": chunk_size,
                        "byte_length": chunk_size,
                    }

                    if file_name not in file_map:
                        file_map[file_name] = {
                            "min_id": msg.id,
                            "latest_id": msg.id,
                            "total_parts": total_parts,
                            "total_size": chunk_size,
                            "date": msg_date,
                            "chunks_by_index": {part_index: chunk_obj},
                        }
                    else:
                        entry = file_map[file_name]
                        # Only aggregate if this belongs to the latest multi-part batch and index isn't filled yet
                        if total_parts > 1 and "[part" in caption and part_index not in entry["chunks_by_index"]:
                            entry["chunks_by_index"][part_index] = chunk_obj
                            entry["total_size"] += chunk_size
                            if msg.id < entry["min_id"]:
                                entry["min_id"] = msg.id
            except Exception as e:
                print(f"[Telegram Bridge] Sync scan notice for {dest}: {e}", flush=True)

        items = []
        for name, data in file_map.items():
            if name.startswith("Telegram_File_"):
                continue
            ext = name.split(".")[-1].lower() if "." in name else ""
            ordered_chunks = [
                data["chunks_by_index"][idx]
                for idx in sorted(data["chunks_by_index"].keys())
            ]
            items.append({
                "id": f"tg_file_{data['min_id']}",
                "name": name,
                "size": data["total_size"],
                "extension": ext,
                "isFolder": False,
                "isEncrypted": True,
                "uploadDate": data["date"],
                "telegramMessageId": data["min_id"],
                "privacy": "privateOnly",
                "isLinkActive": False,
                "chunks": ordered_chunks,
            })

        print(f"[Telegram Bridge] Sync found {len(items)} file(s) for {phone}: {[i['name'] for i in items]}", flush=True)
        return web.json_response({
            "status": "ok",
            "count": len(items),
            "items": items,
        }, headers=get_cors_headers())

    except Exception as e:
        print(f"[Telegram Bridge sync error] {e}", flush=True)
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_delete(request):
    phone, client = get_client_for_request(request)
    if not client:
        return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

    try:
        data = await request.json()
        raw_ids = data.get("message_ids", [])
        message_ids = [int(mid) for mid in raw_ids if str(mid).isdigit()]
        if not message_ids:
            return web.json_response({"status": "ok", "deleted": 0}, headers=get_cors_headers())

        await ensure_connected(client)
        channel_id = await resolve_vault_channel(phone, client)
        deleted = 0
        for dest in [d for d in [channel_id, "me"] if d is not None]:
            try:
                res = await client.delete_messages(dest, message_ids)
                if res:
                    deleted += len(message_ids)
            except Exception as e:
                print(f"[Telegram Bridge] Delete notice in {dest}: {e}", flush=True)

        for mid in message_ids:
            cache_file = f"server/cache/{mid}.ubd"
            if os.path.exists(cache_file):
                try:
                    os.remove(cache_file)
                except Exception:
                    pass

        print(f"[Telegram Bridge] Deleted message_ids {message_ids} for {phone}", flush=True)
        return web.json_response({"status": "ok", "deleted": deleted}, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_create_share_chunk(request):
    phone, client = get_client_for_request(request)
    if not client or phone == "guest":
        return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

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

        channel_id = await resolve_vault_channel(phone, client)
        destination = channel_id or "me"

        chunk_file = io.BytesIO(chunk_bytes)
        chunk_file.name = f"share_{share_id}_{chunk_index}.ubd"
        caption = f"#unbound_share {share_id} {file_name} [part {chunk_index + 1}/{total_chunks}]"

        async with UPLOAD_SEMAPHORE:
            try:
                msg = await client.send_file(destination, file=chunk_file, caption=caption, force_document=True)
            except Exception:
                chunk_file.seek(0)
                destination = "me"
                msg = await client.send_file("me", file=chunk_file, caption=caption, force_document=True)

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
        entry = shares.pop(share_id, None)
        save_shares(shares)

        if entry:
            for idx_str, msg_id in (entry.get("chunks") or {}).items():
                cache_path = f"server/cache/share_{share_id}_{idx_str}.ubd"
                if os.path.exists(cache_path):
                    try:
                        os.remove(cache_path)
                    except Exception:
                        pass
            if client:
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

async def handle_sync_manifest(request):
    phone, client = get_client_for_request(request)
    if not client:
        return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

    try:
        manifest_bytes = await request.read()
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

        channel_id = await resolve_vault_channel(phone, client)
        dest = channel_id or "me"

        file_obj = io.BytesIO(manifest_bytes)
        file_obj.name = "vault_ledger.ubd"

        msg = await client.send_file(
            dest,
            file=file_obj,
            caption="#unbound_manifest_v1",
            force_document=True,
        )
        try:
            await client.pin_message(dest, msg.id, notify=False)
        except Exception:
            pass

        return web.json_response({"status": "ok", "message_id": msg.id}, headers=get_cors_headers())
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

async def handle_get_manifest(request):
    phone, client = get_client_for_request(request)
    if not client:
        return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

    try:
        await ensure_connected(client)
        if not await client.is_user_authorized():
            return web.json_response({"status": "error", "message": "Unauthorized."}, status=401, headers=get_cors_headers())

        channel_id = await resolve_vault_channel(phone, client)
        dest = channel_id or "me"
        messages = await client.get_messages(dest, limit=10, search="#unbound_manifest_v1")
        if not messages:
            return web.json_response({"status": "not_found"}, status=404, headers=get_cors_headers())

        latest_msg = messages[0]
        buffer = io.BytesIO()
        await client.download_media(latest_msg, file=buffer)
        buffer.seek(0)

        return web.Response(
            body=buffer.read(),
            content_type="application/octet-stream",
            headers=get_cors_headers(),
        )
    except Exception as e:
        return web.json_response({"status": "error", "message": str(e)}, status=500, headers=get_cors_headers())

app = web.Application(client_max_size=1024 * 1024 * 100)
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
app.router.add_post("/api/drive/sync_manifest", handle_sync_manifest)
app.router.add_get("/api/drive/get_manifest", handle_get_manifest)
app.router.add_post("/api/drive/create_share_chunk", handle_create_share_chunk)
app.router.add_post("/api/drive/revoke_share", handle_revoke_share)
app.router.add_get("/api/share/{share_id}/info", handle_share_info)
app.router.add_get("/api/share/{share_id}/chunk/{index}", handle_share_chunk_download)
app.router.add_get("/s/{share_id}", handle_share_page)

if __name__ == "__main__":
    print("==================================================")
    print("  [+] UnboundDrive Scalable MTProto Bridge v2.4  ")
    print("  [*] Auto-Reconnect & Fault-Tolerant Session     ")
    print("  [*] Listening on http://0.0.0.0:8086 (LAN Accessible)")
    print("==================================================")
    web.run_app(app, host="0.0.0.0", port=8086)
