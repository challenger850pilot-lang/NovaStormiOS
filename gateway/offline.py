"""Offline copies for phones.

An iPhone cannot play MKV, and most of the catalogue is MKV. For a movie or episode a phone
wants to keep, the gateway builds ONE ordinary MP4 file on its own disk (video copied as it
is, audio copied or turned into stereo AAC), then serves that file with Range support. A
phone can then fetch it with its background downloader, which survives app switching and
resumes after a dropped connection.

    GET    /offline/{user}/{pass}/{kind}/{ref}/status[?start=1]   -> JSON progress
    GET    /offline/{user}/{pass}/{kind}/{ref}/movie.mp4[?wait=N] -> the file, or 503 while it is made
    DELETE /offline/{user}/{pass}/{kind}/{ref}                    -> stop and remove it

Deployed next to app.py on the gateway; app.py calls setup() and includes `router`.
"""
import asyncio
import json
import os
import re
import shutil
import time
from pathlib import Path
from typing import Callable, Dict, List, Optional

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse

router = APIRouter()

_REF_RX = re.compile(r"^[A-Za-z0-9._-]{1,80}$")
_FILE = "movie.mp4"
_PART = "movie.part.mp4"

_root: Optional[Path] = None
_upstream_url: Optional[Callable[[str, str], str]] = None
_require_auth: Optional[Callable[[str, str], None]] = None
_log: Optional[Callable[[Request, str, str], None]] = None
_user_agent = "Mozilla/5.0"
_max_gb = 40.0


def setup(*, root: Path, upstream_url: Callable[[str, str], str],
          require_auth: Callable[[str, str], None],
          log: Optional[Callable[[Request, str, str], None]] = None,
          user_agent: str = "", max_gb: Optional[float] = None) -> None:
    global _root, _upstream_url, _require_auth, _log, _user_agent, _max_gb
    _root = Path(root)
    _upstream_url = upstream_url
    _require_auth = require_auth
    _log = log
    _user_agent = user_agent or _user_agent
    _max_gb = float(max_gb if max_gb is not None else os.getenv("OFFLINE_MAX_GB", "40"))
    _root.mkdir(parents=True, exist_ok=True)


class Job:
    def __init__(self, kind: str, ref: str):
        self.kind, self.ref = kind, ref
        self.key = f"{kind}/{ref}"
        self.dir = _root / kind / ref
        self.state = "queued"  # queued -> preparing -> ready | error
        self.percent = 0
        self.size = 0          # source size while preparing, real size once ready
        self.message = ""
        self.started = time.time()
        self.finished: Optional[float] = None
        self.proc: Optional[asyncio.subprocess.Process] = None
        self.task: Optional[asyncio.Task] = None
        self.cancelled = False

    @property
    def file(self) -> Path:
        return self.dir / _FILE

    @property
    def active(self) -> bool:
        return self.state in ("queued", "preparing")

    def public(self) -> Dict:
        return {"state": self.state, "percent": self.percent, "size": self.size, "message": self.message}


_jobs: Dict[str, Job] = {}
_one_at_a_time = asyncio.Semaphore(1)  # the provider allows a single connection


def _check(username: str, password: str, kind: str, ref: str) -> None:
    if _root is None or _upstream_url is None or _require_auth is None:
        raise HTTPException(status_code=503, detail="offline copies are not set up")
    _require_auth(username, password)
    if kind not in ("movie", "series") or not _REF_RX.match(ref):
        raise HTTPException(status_code=404, detail="not found")


def _existing(kind: str, ref: str) -> Optional[Job]:
    """The job for this title, including a finished file left by an earlier run."""
    key = f"{kind}/{ref}"
    job = _jobs.get(key)
    if job and job.state == "ready" and not job.file.is_file():
        _jobs.pop(key, None)  # swept from disk
        job = None
    if job is None and (_root / kind / ref / _FILE).is_file():
        job = Job(kind, ref)
        job.state, job.percent = "ready", 100
        job.size = job.file.stat().st_size
        job.finished = job.file.stat().st_mtime
        _jobs[key] = job
    return job


def _start(kind: str, ref: str) -> Job:
    job = Job(kind, ref)
    _jobs[job.key] = job
    job.task = asyncio.create_task(_run(job))
    return job


def _sweep(keep: str = "") -> None:
    """Keep finished copies under the size limit by dropping the least recently used."""
    try:
        idle, total = [], 0
        for kind_dir in _root.iterdir():
            if not kind_dir.is_dir():
                continue
            for d in kind_dir.iterdir():
                if not d.is_dir():
                    continue
                key = f"{kind_dir.name}/{d.name}"
                size = sum(f.stat().st_size for f in d.glob("*") if f.is_file())
                total += size
                job = _jobs.get(key)
                if key == keep or (job and job.active):
                    continue
                idle.append((d.stat().st_mtime, size, d, key))
        limit = _max_gb * (1024 ** 3)
        for _, size, d, key in sorted(idle):
            if total <= limit:
                break
            shutil.rmtree(d, ignore_errors=True)
            _jobs.pop(key, None)
            total -= size
    except Exception as e:
        print(f"OFFLINE sweep error: {e}")


async def _probe(url: str) -> Dict:
    cmd = ["ffprobe", "-v", "error", "-user_agent", _user_agent, "-print_format", "json",
           "-show_streams", "-show_format", url]
    proc = await asyncio.create_subprocess_exec(
        *cmd, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    try:
        out, err = await asyncio.wait_for(proc.communicate(), timeout=60)
    except asyncio.TimeoutError:
        proc.kill()
        raise RuntimeError("The provider did not answer in time. Try again.")
    if proc.returncode != 0:
        raise RuntimeError("The provider would not open this title. Try again, or pick another version.")
    return json.loads(out.decode(errors="ignore") or "{}")


def _plan(info: Dict) -> List[str]:
    """ffmpeg stream arguments for an iPhone-playable MP4, or raise with a reason a person can act on."""
    streams = info.get("streams", [])
    video = next((s for s in streams if s.get("codec_type") == "video"
                  and not (s.get("disposition") or {}).get("attached_pic")), None)
    if video is None:
        raise RuntimeError("This title has no video stream.")
    vcodec = video.get("codec_name", "")
    if vcodec not in ("h264", "hevc"):
        raise RuntimeError(f"This copy uses {vcodec or 'an unknown'} video, which an iPhone cannot play. "
                           "Pick another version.")
    if vcodec == "h264" and "10" in (video.get("pix_fmt") or ""):
        raise RuntimeError("This copy uses 10-bit H.264 video, which an iPhone cannot play. Pick another version.")
    audio = [s for s in streams if s.get("codec_type") == "audio"]

    def lang(s: Dict) -> str:
        return ((s.get("tags") or {}).get("language") or "").lower()

    pick = (next((s for s in audio if lang(s) in ("eng", "en", "english")), None)
            or next((s for s in audio if (s.get("disposition") or {}).get("default")), None)
            or (audio[0] if audio else None))
    args = ["-map", f"0:{video['index']}"]
    if pick is not None:
        args += ["-map", f"0:{pick['index']}"]
    args += ["-sn", "-dn", "-map_chapters", "-1", "-c:v", "copy"]
    if vcodec == "hevc":
        args += ["-tag:v", "hvc1"]  # Apple only opens HEVC in MP4 when it is tagged hvc1
    if pick is not None:
        if pick.get("codec_name") == "aac":
            args += ["-c:a", "copy"]
        else:
            args += ["-c:a", "aac", "-ac", "2", "-b:a", "160k"]
        args += ["-disposition:a:0", "default"]
    return args


async def _run(job: Job) -> None:
    async with _one_at_a_time:
        if job.cancelled:
            return
        job.state = "preparing"
        job.started = time.time()
        part = job.dir / _PART
        try:
            _sweep(keep=job.key)
            shutil.rmtree(job.dir, ignore_errors=True)
            job.dir.mkdir(parents=True, exist_ok=True)
            url = _upstream_url(job.kind, job.ref)
            info = await _probe(url)
            fmt = info.get("format", {})
            duration = float(fmt.get("duration", 0) or 0)
            job.size = int(fmt.get("size", 0) or 0)
            free = shutil.disk_usage(job.dir).free
            if job.size and free < job.size + 5 * 1024 ** 3:
                raise RuntimeError("The gateway is short of disk space for this title.")
            cmd = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                   "-user_agent", _user_agent,
                   "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "30",
                   "-i", url, *_plan(info),
                   "-movflags", "+faststart", "-f", "mp4", "-progress", "pipe:1", "-nostats", _PART]
            job.proc = await asyncio.create_subprocess_exec(
                *cmd, cwd=str(job.dir), stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
            err_task = asyncio.create_task(job.proc.stderr.read())
            while True:
                line = await job.proc.stdout.readline()
                if not line:
                    break
                m = re.match(rb"out_time_(?:us|ms)=(\d+)", line)
                if m and duration > 0:
                    job.percent = max(job.percent, min(99, int(int(m.group(1)) / 1e6 / duration * 100)))
            rc = await job.proc.wait()
            err = (await err_task).decode(errors="ignore").strip()
            if job.cancelled:
                raise asyncio.CancelledError()
            if rc != 0 or not part.is_file() or part.stat().st_size < 1024:
                print(f"OFFLINE {job.key} ffmpeg exit {rc}: {err[-400:]}")
                raise RuntimeError("The gateway could not finish this title. Try again, or pick another version.")
            part.replace(job.file)
            job.size = job.file.stat().st_size
            job.percent, job.state = 100, "ready"
            job.finished = time.time()
            print(f"OFFLINE {job.key} ready in {job.finished - job.started:.0f}s, {job.size / 1e9:.2f} GB")
        except asyncio.CancelledError:
            shutil.rmtree(job.dir, ignore_errors=True)
            job.state, job.message = "error", "Cancelled."
        except Exception as e:
            shutil.rmtree(job.dir, ignore_errors=True)
            job.state = "error"
            job.message = str(e) if isinstance(e, RuntimeError) else "The gateway could not prepare this title."
            job.finished = time.time()
            print(f"OFFLINE {job.key} FAILED: {e!r}")
        finally:
            if job.proc is not None and job.proc.returncode is None:
                try:
                    job.proc.kill()
                except ProcessLookupError:
                    pass


@router.get("/offline/{username}/{password}/{kind}/{stream_ref}/status")
async def offline_status(request: Request, username: str, password: str, kind: str, stream_ref: str,
                         start: int = 0):
    """Progress of the copy. start=1 (a tap on Download or Retry) makes it, or makes it again after an error."""
    _check(username, password, kind, stream_ref)
    job = _existing(kind, stream_ref)
    if start and (job is None or job.state == "error"):
        if _log:
            _log(request, "OFFLINE", stream_ref)
        job = _start(kind, stream_ref)
    if job is None:
        return {"state": "none", "percent": 0, "size": 0, "message": ""}
    return job.public()


@router.get("/offline/{username}/{password}/{kind}/{stream_ref}/" + _FILE)
async def offline_file(request: Request, username: str, password: str, kind: str, stream_ref: str,
                       wait: int = 0):
    """The finished MP4 (Range supported). While it is being made: hold the request for up to `wait`
    seconds, then answer 503 so the phone asks again."""
    _check(username, password, kind, stream_ref)
    job = _existing(kind, stream_ref)
    if job is None:
        job = _start(kind, stream_ref)  # e.g. the gateway restarted while a phone was waiting
    deadline = time.time() + max(0, min(int(wait), 600))
    while job.active and time.time() < deadline:
        if await request.is_disconnected():
            return JSONResponse(job.public(), status_code=503)
        await asyncio.sleep(1)
    if job.state == "error":
        raise HTTPException(status_code=502, detail=job.message or "could not prepare this title")
    if job.state != "ready" or not job.file.is_file():
        return JSONResponse(job.public(), status_code=503, headers={"Retry-After": "5"})
    os.utime(job.dir)  # least-recently-used touch
    return FileResponse(str(job.file), media_type="video/mp4")


@router.delete("/offline/{username}/{password}/{kind}/{stream_ref}")
async def offline_delete(username: str, password: str, kind: str, stream_ref: str):
    """A phone cancelled: stop making the copy and free the disk."""
    _check(username, password, kind, stream_ref)
    job = _jobs.pop(f"{kind}/{stream_ref}", None)
    if job is not None:
        job.cancelled = True
        if job.proc is not None and job.proc.returncode is None:
            try:
                job.proc.kill()
            except ProcessLookupError:
                pass
    shutil.rmtree(_root / kind / stream_ref, ignore_errors=True)
    return {"ok": True}


@router.get("/api/offline/status")
async def api_offline_status():
    return {"root": str(_root), "max_gb": _max_gb, "jobs": [
        {"key": j.key, **j.public(), "started": j.started, "finished": j.finished} for j in _jobs.values()]}
