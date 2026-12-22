"""Run with: python -m unittest embedded/test_gateway.py

Uses an in-memory Telegram. The video test needs ffmpeg and is skipped without it.
"""

import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import unbound_box_gateway as box
from aiohttp.test_utils import TestClient, TestServer
from unbound_cam_receiver import CamReceiver, sign
from unbound_crypto import derive_key, seal, sealed_size, unseal

KEY = bytes(range(32))


class FakeTelegram:
    def __init__(self):
        self.messages = {}
        self.next_id = 1
        self.fail_after = None  # sends that still succeed, None for no limit

    async def iter_dialogs(self):
        for i in range(150):
            yield SimpleNamespace(id=i, is_channel=False, name="friend")
        yield SimpleNamespace(id=-1001, is_channel=True, name=box.VAULT_TITLE)

    async def iter_messages(self, channel, search, limit):
        found = [m for m in sorted(self.messages.values(), key=lambda m: -m.id) if search in m.caption]
        for m in found[:limit]:
            yield m

    async def send_file(self, channel, file, caption, parse_mode="md", force_document=False):
        assert channel == -1001 and parse_mode is None and force_document
        if self.fail_after == 0:
            raise ConnectionError("offline")
        if self.fail_after:
            self.fail_after -= 1
        data = file.read()
        msg = SimpleNamespace(id=self.next_id, caption=caption, data=data, file=SimpleNamespace(size=len(data), name=file.name))
        self.messages[msg.id] = msg
        self.next_id += 1
        return msg

    async def download_media(self, msg, file):
        file.write(msg.data)

    async def get_messages(self, channel, ids):
        return [self.messages.get(i) for i in ids]

    async def delete_messages(self, channel, ids):
        for i in ids:
            self.messages.pop(i, None)

    def captions(self):
        return [m.caption for m in self.messages.values()]

    def content(self, name):
        parts = [m for m in self.messages.values() if f" {name}" in m.caption]
        return b"".join(unseal(m.data, KEY) for m in sorted(parts, key=lambda m: m.caption))


class CryptoTest(unittest.TestCase):
    def test_key_is_the_one_the_app_derives(self):
        # The same values are checked in test/security_and_resilience_test.dart
        self.assertEqual(derive_key("গোপন passphrase", "+1 (555) 0100").hex(),
                         "09e1110f0a4c2f7598bd135f7dcaf4bb539304d5bb43a5dd3f545717203b3590")

    def test_envelopes(self):
        for size in (0, 1, 15, 16, 17, 1000):
            envelope = seal(b"x" * size, KEY)
            self.assertEqual((len(envelope), unseal(envelope, KEY)), (sealed_size(size), b"x" * size))
        for bad in (envelope[:-1], envelope[:-1] + b"\0", b"", b"UBD1"):
            self.assertRaises(ValueError, unseal, bad, KEY)
        self.assertRaises(ValueError, unseal, envelope, bytes(32))


class GatewayTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name, "shared")
        self.folder.mkdir()
        self.state_file = Path(temp.name, "state.json")
        self.telegram = FakeTelegram()
        self.now = 0
        for name, value in (("SINGLE_PART_LIMIT", 100), ("PART_SIZE", 40)):
            self.addCleanup(setattr, box, name, getattr(box, name))
            setattr(box, name, value)
        self.box = await self.start()

    async def start(self, **options):
        vault = box.Vault(self.telegram)
        await vault.open()
        return box.Gateway(vault, KEY, self.folder, box.State(self.state_file), clock=lambda: self.now, **options)

    async def settle(self):
        """Lets files come to rest and uploads them."""
        await self.box.step()
        self.now += 10
        await self.box.step()

    def write(self, name, data):
        path = self.folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    async def test_files_are_uploaded_once_and_readable(self):
        big = bytes(range(256))
        self.write("a__b.txt", b"small")
        self.write("films/big.mkv", big)
        await self.settle()
        await self.settle()
        captions = self.telegram.captions()
        self.assertEqual(captions[0], "#unbound_vault a__b.txt")
        self.assertRegex(captions[1], r"^#unbound_chunk big\.mkv \[part 1/7\] #uid_[0-9a-f]{12}$")
        self.assertEqual(len(captions), 8)
        self.assertEqual((self.telegram.content("a__b.txt"), self.telegram.content("big.mkv")), (b"small", big))
        self.assertNotIn(b"small", self.telegram.messages[1].data)
        self.box = await self.start()
        await self.settle()
        self.assertEqual(len(self.telegram.messages), 8, "a restart must not upload again")

    async def test_a_file_is_left_alone_until_copying_finished(self):
        for i in range(1, 5):
            self.write("copy.bin", b"x" * i)
            await self.box.step()
            self.now += 6
        self.assertEqual(self.telegram.messages, {})
        self.now += 10
        await self.box.step()
        self.assertEqual(self.telegram.content("copy.bin"), b"xxxx")

    async def test_temporary_and_hidden_files_are_ignored(self):
        for name in (".hidden", "~$doc.docx", "movie.mkv.part", "Thumbs.db", ".git/config", "empty.txt"):
            self.write(name, b"" if name == "empty.txt" else b"x")
        await self.settle()
        self.assertEqual(self.telegram.messages, {})

    async def test_an_interrupted_upload_continues_after_a_restart(self):
        data = bytes(range(200))
        self.write("v.mp4", data)
        self.write("z.txt", b"other")
        self.telegram.fail_after = 3
        with self.assertLogs("unboundbox", "WARNING"):
            await self.settle()
        self.assertEqual(len(self.telegram.messages), 3)
        self.telegram.fail_after = None
        del self.telegram.messages[2]  # lost in Telegram meanwhile
        self.box = await self.start()
        await self.settle()
        self.assertEqual(self.telegram.content("v.mp4"), data)
        self.assertEqual(self.telegram.next_id - 1, 3 + 2 + 1 + 1, "2 missing parts, 1 lost part, 1 other file")

    async def test_a_failing_file_waits_longer_each_time(self):
        self.write("a.txt", b"x")
        self.telegram.fail_after = 0
        attempts = []
        with self.assertLogs("unboundbox", "WARNING") as logs:
            for _ in range(80):
                before = len(logs.records)
                await self.box.step()
                if len(logs.records) > before:
                    attempts.append(self.now)
                self.now += 1
        self.assertEqual(attempts, [10, 20, 40])

    async def test_files_are_deleted_only_after_they_are_safe(self):
        self.box = await self.start(delete_after=True)
        kept, sent = self.write("kept.txt", b"x" * 90), self.write("sent.txt", b"y")
        real = self.telegram.send_file

        async def truncating(channel, file, **options):
            msg = await real(channel, file, **options)
            if file.name == "kept.txt":
                msg.file.size -= 1
            return msg
        self.telegram.send_file = truncating
        with self.assertLogs("unboundbox", "WARNING"):
            await self.settle()
        self.assertEqual((kept.exists(), sent.exists()), (True, False))

    async def test_a_changed_file_becomes_a_new_version(self):
        self.write("a.txt", b"one")
        await self.settle()
        self.write("a.txt", b"second")
        await self.settle()
        self.assertEqual(len(self.telegram.messages), 2)

    async def test_a_removed_unfinished_file_leaves_nothing_behind(self):
        path = self.write("v.mp4", bytes(200))
        self.telegram.fail_after = 2
        with self.assertLogs("unboundbox", "WARNING"):
            await self.settle()
        path.unlink()
        await self.box.step()
        self.assertEqual((self.telegram.messages, self.box.state.files), ({}, {}))

    async def test_unplugging_the_drive_does_not_upload_everything_again(self):
        self.write("a.txt", b"x")
        await self.settle()
        away = self.folder.with_name("away")
        self.folder.rename(away)
        await self.box.step()
        self.folder.mkdir()  # an empty mount point
        await self.box.step()
        self.folder.rmdir()
        away.rename(self.folder)
        await self.settle()
        self.assertEqual(len(self.telegram.messages), 1)

    async def test_the_passphrase_is_compared_with_the_vault(self):
        vault = self.box.vault
        self.assertIsNone(await vault.key_matches(KEY))
        file = io.BytesIO(seal(b"{}", KEY))
        file.name = "vault_ledger.ubd"
        await self.telegram.send_file(-1001, file, box.MANIFEST_TAG, None, True)
        self.assertIs(await vault.key_matches(KEY), True)
        self.assertIs(await vault.key_matches(bytes(32)), False)

        # A device with a mistyped passphrase may have saved a newer list
        file = io.BytesIO(box.seal(b"[]", bytes(32)))
        file.name = "manifest"
        await self.telegram.send_file(-1001, file, box.MANIFEST_TAG, None, True)
        self.assertIs(await vault.key_matches(KEY), True)
        self.assertIs(await vault.key_matches(bytes([1]) * 32), False)

    async def test_a_damaged_state_file_stops_the_gateway(self):
        self.state_file.write_text("{")
        self.assertRaises(box.GatewayError, box.State, self.state_file)


class CameraTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work, self.out = Path(temp.name, "work"), Path(temp.name, "out")
        self.work.mkdir()

    async def connect(self, ffmpeg=None):
        self.receiver = CamReceiver("s3cret", self.work, self.out, ffmpeg=ffmpeg, idle_seconds=0)
        self.http = TestClient(TestServer(self.receiver.create_app()))
        await self.http.start_server()
        self.addAsyncCleanup(self.http.close)

    async def post(self, part, body=b"", clip="0a1b2c3d", secret="s3cret", camera="door"):
        headers = {"X-Signature": sign(secret, camera, clip, str(part), body)}
        return (await self.http.post(f"/cam/{camera}/{clip}/{part}", data=body, headers=headers)).status

    async def test_only_signed_jpegs_are_accepted(self):
        await self.connect()
        jpeg = b"\xff\xd8\xff" + bytes(50)
        self.assertEqual(await self.post(0, jpeg), 204)
        self.assertEqual(await self.post(1, jpeg, secret="guess"), 401)
        self.assertEqual((await self.http.post("/cam/door/0a1b2c3d/1", data=jpeg)).status, 401)
        self.assertEqual(await self.post(1, b"#!/bin/sh"), 415)
        self.assertEqual(await self.post(999999, jpeg), 413)
        for path in ("/cam/..%2F..%2Fetc/0a1b2c3d/1", "/cam/door/..%2F/1", "/cam/door/0a1b2c3d/x"):
            self.assertEqual((await self.http.post(path, data=jpeg)).status, 404)
        self.assertEqual(len(list(self.work.rglob("*.jpg"))), 1)

    async def test_without_ffmpeg_a_few_pictures_are_kept(self):
        await self.connect()
        for i in range(25):
            await self.post(i, b"\xff\xd8\xff" + bytes([i]))
        self.assertEqual(await self.post("end"), 204)
        self.assertEqual(await self.post("end"), 204)
        pictures = sorted(self.out.iterdir(), key=lambda p: int(p.stem.split()[-1]))
        self.assertEqual([p.read_bytes()[-1] for p in pictures][:1] + [len(pictures)], [0, 10])
        self.assertEqual(list(self.work.iterdir()), [])

    async def test_clips_left_by_a_power_cut_are_saved(self):
        await self.connect()
        await self.post(0, b"\xff\xd8\xff")
        self.receiver = CamReceiver("s3cret", self.work, self.out)
        await self.receiver.close_idle()
        self.assertEqual(len(list(self.out.iterdir())), 1)

    @unittest.skipUnless(shutil.which("ffmpeg"), "needs ffmpeg")
    async def test_frames_become_a_video(self):
        ffmpeg = shutil.which("ffmpeg")
        await self.connect(ffmpeg)
        source = self.work.parent / "frames"
        source.mkdir()
        subprocess.run([ffmpeg, "-loglevel", "error", "-f", "lavfi", "-i", "testsrc=size=321x241:rate=10:duration=2",
                        str(source / "%03d.jpg")], check=True)
        frames = sorted(source.iterdir())
        for i, frame in enumerate(frames):
            self.assertEqual(await self.post(i, frame.read_bytes()), 204)
        await self.post("end")
        video, = self.out.iterdir()
        self.assertRegex(video.name, r"^door \d{4}-\d\d-\d\d \d\d-\d\d-\d\d 0a1b2c3d\.mp4$")
        probe = subprocess.run([ffmpeg, "-i", str(video), "-f", "null", "-"], capture_output=True, text=True).stderr
        self.assertIn("Video: h264", probe)
        self.assertRegex(probe, rf"frame=\s*{len(frames)}\b")


if __name__ == "__main__":
    unittest.main()
