"""Receives motion clips from UnboundCam (ESP32-CAM) and saves them as videos.

The camera sends single JPEG frames. They become one MP4 in the watched folder,
from where the gateway encrypts and uploads it like any other file.
"""

import asyncio
import hashlib
import hmac
import logging
import os
import re
import shutil
import time
from pathlib import Path

from aiohttp import web

log = logging.getLogger("unboundbox.cam")

MAX_FRAME_BYTES = 512 * 1024
MAX_FRAMES = 3000
MAX_OPEN_CLIPS = 20


def sign(secret: str, camera: str, clip: str, part: str, body: bytes) -> str:
    """The secret itself never travels over the network."""
    message = f"{camera}/{clip}/{part}\n".encode() + body
    return hmac.new(secret.encode(), message, hashlib.sha256).hexdigest()


class CamReceiver:
    def __init__(self, secret: str, work_dir: Path, out_dir: Path, ffmpeg=None, idle_seconds=10):
        self.secret, self.work_dir, self.out_dir = secret, work_dir, out_dir
        self.ffmpeg, self.idle_seconds = ffmpeg, idle_seconds
        self._last_frame = {}  # clip folder -> monotonic time
        self._saving = asyncio.Lock()

    def create_app(self) -> web.Application:
        app = web.Application(client_max_size=MAX_FRAME_BYTES)
        app.router.add_post(r"/cam/{camera:[A-Za-z0-9_-]{1,32}}/{clip:[0-9a-f]{8}}/{part:\d{1,6}|end}", self.receive)
        return app

    async def receive(self, request):
        camera, clip, part = (request.match_info[k] for k in ("camera", "clip", "part"))
        body = await request.read()
        if not hmac.compare_digest(sign(self.secret, camera, clip, part, body), request.headers.get("X-Signature", "")):
            return web.Response(status=401)

        folder = self.work_dir / f"{camera}~{clip}"
        if part == "end":
            await self.finish(folder)
            return web.Response(status=204)
        if not body.startswith(b"\xff\xd8\xff"):
            return web.Response(status=415)
        if folder not in self._last_frame and len(self._last_frame) >= MAX_OPEN_CLIPS:
            return web.Response(status=429)
        folder.mkdir(parents=True, exist_ok=True)
        if int(part) >= MAX_FRAMES:
            return web.Response(status=413)
        # The arrival time in the name gives the frame rate later, even after a restart
        (folder / f"{int(part):06d}_{time.time_ns() // 1_000_000}.jpg").write_bytes(body)
        self._last_frame[folder] = time.monotonic()
        return web.Response(status=204)

    async def finish(self, folder: Path):
        self._last_frame.pop(folder, None)
        if not folder.is_dir():
            return
        # Renamed first, so a late frame or a second "end" cannot touch it any more
        closed = folder.with_name(folder.name + "~closed")
        folder.rename(closed)
        await self._save(closed)

    async def _save(self, folder: Path):
        async with self._saving:  # one video at a time is plenty for a Raspberry Pi
            if folder.is_dir():
                await self._save_clip(folder)

    async def _save_clip(self, folder: Path):
        frames = sorted(folder.glob("*.jpg"))
        if frames:
            times = [int(f.stem.split("_")[1]) for f in frames]
            camera = folder.name.split("~")[0]
            clip = folder.name.split("~")[1]
            started = time.strftime("%Y-%m-%d %H-%M-%S", time.localtime(times[0] / 1000))
            name = f"{camera} {started} {clip}"
            self.out_dir.mkdir(parents=True, exist_ok=True)
            seconds = (times[-1] - times[0]) / 1000
            fps = min(30.0, max(1.0, (len(frames) - 1) / seconds)) if seconds > 0 else 1.0
            if not (len(frames) > 1 and self.ffmpeg and await self._encode(frames, fps, self.out_dir / f"{name}.mp4")):
                # Without a video keep a few pictures spread over the clip
                picks = sorted({round(i * (len(frames) - 1) / 9) for i in range(10)})
                for n, i in enumerate(picks, 1):
                    shutil.copyfile(frames[i], self.out_dir / f"{name} {n}.jpg")
            log.info("Saved clip %s (%d frames)", name, len(frames))
        shutil.rmtree(folder)

    async def _encode(self, frames: list, fps: float, target: Path) -> bool:
        temp = target.with_name(target.name + ".part")  # the gateway ignores .part files
        process = await asyncio.create_subprocess_exec(
            self.ffmpeg, "-loglevel", "error", "-y",
            "-f", "image2pipe", "-framerate", f"{fps:.3f}", "-c:v", "mjpeg", "-i", "-",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "26", "-pix_fmt", "yuv420p",
            "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-movflags", "+faststart", "-f", "mp4", str(temp),
            stdin=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )

        async def feed():
            try:
                for frame in frames:
                    process.stdin.write(frame.read_bytes())
                    await process.stdin.drain()
                process.stdin.close()
            except ConnectionError:
                pass  # ffmpeg gave up, its message is reported below

        _, message = await asyncio.gather(feed(), process.stderr.read())
        if await process.wait() != 0:
            log.warning("ffmpeg could not make a video: %s", message.decode(errors="replace").strip()[-300:])
            temp.unlink(missing_ok=True)
            return False
        os.replace(temp, target)
        return True

    async def close_idle(self):
        """Finishes clips whose camera went silent, and those left over from a power cut."""
        now = time.monotonic()
        for folder in [f for f in self.work_dir.glob("*~*") if f.is_dir()]:
            if folder.name.endswith("~closed"):
                await self._save(folder)
            elif now - self._last_frame.get(folder, float("-inf")) >= self.idle_seconds:
                await self.finish(folder)

    async def run(self, port: int):
        self.work_dir.mkdir(parents=True, exist_ok=True)
        if not self.ffmpeg:
            log.warning("ffmpeg is not installed, clips are saved as pictures. Install it with: sudo apt install ffmpeg")
        runner = web.AppRunner(self.create_app(), access_log=None)
        await runner.setup()
        await web.TCPSite(runner, "0.0.0.0", port).start()
        log.info("Waiting for cameras on port %d", port)
        try:
            while True:
                try:
                    await self.close_idle()
                except OSError as e:
                    log.warning("Could not save a clip: %s", e)
                await asyncio.sleep(2)
        finally:
            await runner.cleanup()
