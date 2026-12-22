#!/usr/bin/env python3
"""UnboundBox: turns a folder on a Raspberry Pi into an upload slot for UnboundDrive.

Every file that lands in the folder is encrypted here and uploaded to your
private Telegram vault, where it shows up in the app. See README.md.

    python unbound_box_gateway.py login
    python unbound_box_gateway.py run --watch-dir /home/pi/UnboundShared
"""

import argparse
import asyncio
import getpass
import io
import json
import logging
import os
import secrets
import shutil
import stat
import sys
import time
from pathlib import Path

from telethon import TelegramClient, errors, utils
from telethon.tl.functions.channels import CreateChannelRequest

from unbound_crypto import derive_key, seal, sealed_size, unseal

log = logging.getLogger("unboundbox")

VAULT_TITLE = "UnboundDrive Personal Vault"
MANIFEST_TAG = "#unbound_manifest_v1"
MB = 1024 * 1024

# Same split as the app: up to 50 MB in one piece, otherwise 20 MB parts
SINGLE_PART_LIMIT = 50 * MB
PART_SIZE = 20 * MB

IGNORED_NAMES = {"thumbs.db", "desktop.ini"}
IGNORED_SUFFIXES = (".part", ".partial", ".tmp", ".crdownload")


class GatewayError(Exception):
    """A problem the user has to solve. Shown without a traceback."""


def is_ignored(relative: Path) -> bool:
    name = relative.name.lower()
    return (
        any(part.startswith((".", "~$")) for part in relative.parts)
        or name in IGNORED_NAMES
        or name.endswith(IGNORED_SUFFIXES)
    )


class Vault:
    """The vault channel in Telegram."""

    def __init__(self, client):
        self.client = client
        self.channel = None

    async def open(self):
        found = [d.id async for d in self.client.iter_dialogs() if d.is_channel and VAULT_TITLE in d.name]
        if found:
            self.channel = found[0]
            return
        created = await self.client(CreateChannelRequest(
            title=VAULT_TITLE,
            about="Strictly Private Zero-Knowledge Vault Storage for UnboundDrive. Do not delete.",
            megagroup=False,
        ))
        self.channel = utils.get_peer_id(created.chats[0])
        log.info("Created the vault channel")

    async def key_matches(self, key: bytes):
        """True or False if the vault tells, None if there is nothing to compare with yet."""
        result = None
        # Like the app: the newest list may come from a device with a mistyped passphrase
        async for msg in self.client.iter_messages(self.channel, search=MANIFEST_TAG, limit=5):
            buffer = io.BytesIO()
            await self.client.download_media(msg, file=buffer)
            try:
                unseal(buffer.getvalue(), key)
                return True
            except ValueError:
                result = False
        return result

    async def send(self, name: str, envelope: bytes, index: int, total: int, upload_id: str) -> int:
        caption = f"#unbound_vault {name}"
        if total > 1:
            caption = f"#unbound_chunk {name} [part {index + 1}/{total}] #uid_{upload_id}"
        file = io.BytesIO(envelope)
        file.name = name
        msg = await self.client.send_file(self.channel, file=file, caption=caption, parse_mode=None, force_document=True)
        return msg.id

    async def sizes(self, message_ids: list) -> dict:
        """Size of each message's file. Messages that are gone are left out."""
        found = await self.client.get_messages(self.channel, ids=message_ids)
        return {m.id: m.file.size for m in found if m and m.file}

    async def delete(self, message_ids: list):
        if message_ids:
            await self.client.delete_messages(self.channel, message_ids)


class State:
    """What was uploaded so far. Survives power cuts, so nothing is sent twice."""

    def __init__(self, path: Path):
        self.path = path
        try:
            self.files = json.loads(path.read_text("utf-8"))
        except FileNotFoundError:
            self.files = {}
        except ValueError as e:
            # Starting empty would upload the whole folder again
            raise GatewayError(f"{path} is damaged ({e}). Restore it or delete it to upload everything again.")

    def save(self):
        temp = self.path.with_suffix(".tmp")
        with open(temp, "w", encoding="utf-8") as f:
            json.dump(self.files, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(temp, self.path)


def signature(path: Path) -> list:
    info = path.stat()
    return [info.st_size, info.st_mtime_ns]


class Gateway:
    def __init__(self, vault: Vault, key: bytes, folder: Path, state: State, delete_after=False, settle_seconds=10,
                 clock=time.monotonic):
        self.vault, self.key, self.folder, self.state = vault, key, folder, state
        self.delete_after, self.settle_seconds, self.clock = delete_after, settle_seconds, clock
        self._seen = {}   # name -> (signature, unchanged since)
        self._retry = {}  # name -> (not before, delay)

    def scan(self) -> list:
        """Files that are complete and still have to be uploaded.

        A file counts as complete once it stopped changing: Samba shows a file as soon
        as copying starts, and its timestamp says nothing about being finished.
        """
        now, ready, present = self.clock(), [], {}
        for root, dirs, names in os.walk(self.folder):
            dirs.sort()
            for name in sorted(names):
                path = Path(root, name)
                relative = path.relative_to(self.folder)
                try:
                    if is_ignored(relative) or not stat.S_ISREG(path.lstat().st_mode):
                        continue
                    current = signature(path)
                except OSError:
                    continue  # removed while scanning
                key = relative.as_posix()
                previous = self._seen.get(key)
                since = previous[1] if previous and previous[0] == current else now
                present[key] = (current, since)
                entry = self.state.files.get(key)
                if entry and entry["done"] and entry["signature"] == current:
                    continue
                if current[0] > 0 and now - since >= self.settle_seconds and now >= self._retry.get(key, (0, 0))[0]:
                    ready.append(key)
        self._seen = present
        return ready

    async def upload(self, name: str):
        path = self.folder / name
        current = signature(path)
        entry = self.state.files.get(name)
        if not entry or entry["signature"] != current:
            if entry and not entry["done"]:
                await self.vault.delete(list(entry["parts"].values()))
            entry = {"signature": current, "upload_id": secrets.token_hex(6), "parts": {}, "done": False}
            self.state.files[name] = entry
            self.state.save()

        size = current[0]
        part_size = size if size <= SINGLE_PART_LIMIT else PART_SIZE
        total = -(-size // part_size)
        lengths = [min(part_size, size - i * part_size) for i in range(total)]
        parts = entry["parts"]

        # Second round only if parts got lost in Telegram since an earlier attempt
        for _ in range(2):
            for i in range(total):
                if str(i) in parts:
                    continue
                envelope = await asyncio.to_thread(self._sealed_part, path, i * part_size, lengths[i])
                parts[str(i)] = await self.vault.send(path.name, envelope, i, total, entry["upload_id"])
                self.state.save()
                if total > 1:
                    log.info("%s: part %d of %d", name, i + 1, total)
            sizes = await self.vault.sizes(list(parts.values()))
            for i in range(total):
                if sizes.get(parts[str(i)]) != sealed_size(lengths[i]):
                    del parts[str(i)]
            if len(parts) == total:
                break
        else:
            self.state.save()
            raise GatewayError("Telegram did not keep all parts")

        if signature(path) != current:
            log.info("%s changed while it was uploaded, starting over", name)
            await self.vault.delete(list(parts.values()))
            del self.state.files[name]
            self.state.save()
            return

        entry["done"] = True
        self.state.save()
        log.info("%s is in the vault", name)
        if self.delete_after:
            path.unlink()
            del self.state.files[name]
            self.state.save()

    def _sealed_part(self, path: Path, offset: int, length: int) -> bytes:
        with open(path, "rb") as f:
            f.seek(offset)
            data = f.read(length)
        if len(data) != length:
            raise OSError(f"{path.name} got shorter while it was read")
        return seal(data, self.key)

    async def forget_removed(self):
        """Cleans up after files that left the folder before they were finished.

        Finished ones stay on record: a drive that is unplugged and plugged in again
        must not be uploaded a second time.
        """
        if not self.folder.is_dir():
            return
        for name in [n for n, e in self.state.files.items() if not e["done"] and not (self.folder / n).exists()]:
            await self.vault.delete(list(self.state.files[name]["parts"].values()))
            del self.state.files[name]
            self._retry.pop(name, None)
            self.state.save()

    async def step(self):
        """One round: upload what is ready. A failing file does not hold up the others."""
        for name in self.scan():
            try:
                await self.upload(name)
                self._retry.pop(name, None)
            except errors.UnauthorizedError:
                raise GatewayError("Telegram ended this login. Run 'login' again.")
            except Exception as e:
                delay = min(self._retry.get(name, (0, 5))[1] * 2, 600)
                self._retry[name] = (self.clock() + delay, delay)
                log.warning("%s failed, next try in %d s: %s: %s", name, delay, type(e).__name__, e)
        await self.forget_removed()

    async def run(self, interval=5):
        while True:
            try:
                await self.step()
            except (ConnectionError, OSError, errors.RPCError) as e:
                log.warning("Telegram is unreachable, trying again: %s", e)
            await asyncio.sleep(interval)


# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

def make_client(data_dir: Path) -> TelegramClient:
    try:
        api_id, api_hash = int(os.environ["TELEGRAM_API_ID"]), os.environ["TELEGRAM_API_HASH"]
    except (KeyError, ValueError):
        raise GatewayError("Set TELEGRAM_API_ID and TELEGRAM_API_HASH. You get them at https://my.telegram.org.")
    data_dir.mkdir(parents=True, exist_ok=True)
    data_dir.chmod(0o700)  # holds the Telegram login
    return TelegramClient(str(data_dir / "telegram"), api_id, api_hash, device_model="UnboundBox",
                          flood_sleep_threshold=3600)


def read_passphrase(file) -> str:
    if file:
        passphrase = Path(file).read_text("utf-8").rstrip("\r\n")
    else:
        passphrase = os.environ.get("UNBOUND_PASSPHRASE") or (
            getpass.getpass("Vault passphrase: ") if sys.stdin.isatty() else "")
    if not passphrase:
        raise GatewayError("No vault passphrase. Use --passphrase-file or UNBOUND_PASSPHRASE.")
    return passphrase


async def login(args):
    client = make_client(args.data_dir)
    await client.start(phone=lambda: input("Phone number with country code: "),
                       password=lambda: getpass.getpass("Two-step verification password: "))
    me = await client.get_me()
    await client.disconnect()
    print(f"Logged in as {me.first_name}. Now start the gateway with 'run'.")


async def run(args):
    args.watch_dir.mkdir(parents=True, exist_ok=True)
    client = make_client(args.data_dir)
    await client.connect()
    try:
        if not await client.is_user_authorized():
            raise GatewayError("Not logged in to Telegram. Run 'login' first.")
        phone = args.phone or (await client.get_me()).phone
        key = await asyncio.to_thread(derive_key, read_passphrase(args.passphrase_file), phone)
        vault = Vault(client)
        await vault.open()
        matches = await vault.key_matches(key)
        if matches is False:
            raise GatewayError("This passphrase does not open your vault, so the app could not open files uploaded "
                               "with it. If you are sure it is right, check --phone: it has to be the number exactly "
                               "as you typed it in the app.")
        if matches is None:
            log.warning("The vault has no files yet, so the passphrase could not be checked. "
                        "Make sure to use the same one in the app.")

        gateway = Gateway(vault, key, args.watch_dir, State(args.data_dir / "state.json"),
                          delete_after=args.after == "delete", settle_seconds=args.settle)
        jobs = [gateway.run()]
        camera_secret = os.environ.get("UNBOUND_CAM_SECRET")
        if camera_secret:
            from unbound_cam_receiver import CamReceiver
            receiver = CamReceiver(camera_secret, args.data_dir / "cam", args.watch_dir / "UnboundCam",
                                   ffmpeg=shutil.which("ffmpeg"))
            jobs.append(receiver.run(args.camera_port))
        log.info("Watching %s", args.watch_dir.resolve())
        await asyncio.gather(*jobs)
    finally:
        await client.disconnect()


def main():
    parser = argparse.ArgumentParser(description="Uploads a folder to your UnboundDrive vault, encrypted.")
    parser.add_argument("--data-dir", type=Path, default=Path.home() / ".unboundbox",
                        help="where the Telegram login and the upload state are kept")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("login", help="log in to Telegram once")
    runner = commands.add_parser("run", help="watch the folder and upload")
    runner.add_argument("--watch-dir", type=Path, required=True)
    runner.add_argument("--passphrase-file", help="file with the vault passphrase, readable only by you")
    runner.add_argument("--phone", help="your number as typed in the app, if it differs from Telegram's")
    runner.add_argument("--after", choices=("keep", "delete"), default="keep",
                        help="what to do with a file once it is safely in the vault")
    runner.add_argument("--settle", type=int, default=10, help="seconds a file must stay unchanged before upload")
    runner.add_argument("--camera-port", type=int, default=8090, help="port for UnboundCam, used if UNBOUND_CAM_SECRET is set")
    args = parser.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    logging.getLogger("telethon").setLevel(logging.WARNING)
    try:
        asyncio.run({"login": login, "run": run}[args.command](args))
    except GatewayError as e:
        print(f"Error: {e}", file=sys.stderr)
        sys.exit(2)  # tells systemd not to try again
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
