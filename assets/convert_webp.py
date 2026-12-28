#!/data/data/com.termux/files/usr/bin/python
# mpvKt Termux WebP Batch Converter

import json
import os
import re
import sys
import time
import signal
import atexit
import heapq
import stat as stat_mod
import traceback
import threading
import subprocess
import platform
import shutil
from collections import deque
from pathlib import Path
from datetime import datetime
from concurrent.futures import ThreadPoolExecutor, as_completed, CancelledError

# Command-line options:
#   -d       Skip the final source-folder deletion prompt.
#   -p PATH  Set the source folder (quote the path in the shell only if it has spaces).
#   -qNN     Set quality, e.g. -q85 (the number must immediately follow -q).
SKIP_DELETE_PROMPT = "-d" in sys.argv[1:]

CLI_SOURCE_DIR = None
CLI_QUALITY = None
_args = sys.argv[1:]
_i = 0
while _i < len(_args):
    _arg = _args[_i]
    if _arg == "-d":
        _i += 1
        continue
    elif _arg == "-p":
        if CLI_SOURCE_DIR is not None or _i + 1 >= len(_args) or _args[_i + 1].startswith("-"):
            print('Usage error: -p must be followed by one source-folder path (quote paths containing spaces).')
            sys.exit(2)
        _i += 1
        CLI_SOURCE_DIR = Path(_args[_i]).expanduser()
    elif _arg.startswith("-q"):
        _q_text = _arg[2:]
        if CLI_QUALITY is not None or not _q_text.isdigit():
            print("Usage error: quality must be attached directly to -q (example: -q85; not -q 85).")
            sys.exit(2)
        CLI_QUALITY = int(_q_text)
        if not 0 <= CLI_QUALITY <= 100:
            print("Quality must be between 0 and 100.")
            sys.exit(2)
    else:
        print(f"Unknown argument: {_arg}")
        print("Usage: python convert_webp.py [-d] [-p PATH] [-qNN]")
        sys.exit(2)
    _i += 1

# ══════════════════════════════════════════════════════════
#  USER CONFIGURATION  ← edit these values
# ══════════════════════════════════════════════════════════

SOURCE_DIR      = Path("/storage/emulated/0/Pictures")
ROOT_OUT_DIR    = Path("/storage/7615-81C7")   # all output created here
DEFAULT_QUALITY = 90
DEFAULT_METHOD  = 6
PARALLEL        = 10

# ══════════════════════════════════════════════════════════
#  ADVANCED CONFIGURATION
# ══════════════════════════════════════════════════════════

VALID_EXTS              = {".jpg", ".jpeg", ".png"}
DASHBOARD_REFRESH_FPS   = 10     # dashboard refresh rate (frames per second)
NOTIFICATION_ID       = 7777
NOTIF_INTERVAL        = 1.0    # max seconds between progress notification updates
TOAST_INTERVAL        = 10.0   # seconds between progress toasts
# Minimum completed files and elapsed time before ETA is shown
ETA_MIN_DONE    = 2
ETA_MIN_ELAPSED = 1.0

# ══════════════════════════════════════════════════════════
#  DANGEROUS PATH PROTECTION (DO NOT REMOVE)
# ══════════════════════════════════════════════════════════
DELETE_DENY_PATHS = {
    Path("/").resolve(),
    Path("/storage").resolve(),
    Path("/storage/emulated").resolve(),
    Path("/storage/emulated/0").resolve(),
    Path("/sdcard").resolve(),
    Path("/storage/emulated/0/DCIM").resolve(),
    Path("/storage/emulated/0/Android").resolve(),
    Path("/storage/emulated/0/much").resolve(),
    Path("/storage/emulated/0/Download").resolve(),
    Path.home().resolve(),
    Path.cwd().resolve(),
}

# ── ANSI styling ──────────────────────────────────────────
C_RESET   = "\033[0m"
C_BOLD    = "\033[1m"
C_DIM     = "\033[2m"
C_WHITE   = "\033[97m"
C_GREEN   = "\033[92m"
C_YELLOW  = "\033[33m"
C_CYAN    = "\033[36m"
C_MAGENTA = "\033[35m"
C_BLUE    = "\033[34m"
C_RED     = "\033[91m"
C_GRAY    = "\033[38;5;248m"

# ── Cursor control sequences ──────────────────────────────
CURSOR_HIDE = "\033[?25l"
CURSOR_SHOW = "\033[?25h"

def _restore_cursor():
    try:
        sys.stdout.write(f"\033[?7h{CURSOR_SHOW}")
        sys.stdout.flush()
    except Exception:
        pass

atexit.register(_restore_cursor)

# ── Report decorators ─────────────────────────────────────
MAIN_DIV    = "═" * 60
SUB_DIV     = "─" * 60
TITLE_SYM   = "⚙"
SUMMARY_SYM = "⌁"
QUALITY_SYM = "◈"
FILES_SYM   = "▣"
WARN_SYM    = "!"

# ── Compiled Regexes for Subprocess Output ────────────────
_RE_READ_TIME = re.compile(r"Time to read input:\s*([0-9.]+)s")
_RE_ENC_TIME  = re.compile(r"Time to encode picture:\s*([0-9.]+)s")
_RE_PSNR      = re.compile(r"Output:\s+\d+\s+bytes\s+Y-U-V-All-PSNR\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)\s+dB\s*\(\s*([0-9.]+)\s+bpp\s*\)")
_RE_INTRA4    = re.compile(r"block count:\s+intra4:\s+(\d+)\s+\(([^)]+)\)")
_RE_INTRA16   = re.compile(r"intra16:\s+(\d+)\s+\(([^)]+)\)")
_RE_SKIPPED   = re.compile(r"skipped:\s+(\d+)\s+\(([^)]+)\)")
_RE_HEADER    = re.compile(r"bytes used:\s+header:\s+(\d+)\s+\(([^)]+)\)")
_RE_MODEPART  = re.compile(r"mode-partition:\s+(\d+)\s+\(([^)]+)\)")
_RE_MACRO     = re.compile(r"macroblocks:\s*\|([^\n]+)")
_RE_QUANT     = re.compile(r"quantizer:\s*\|([^\n]+)")
_RE_FILTER    = re.compile(r"filter level:\s*\|([^\n]+)")

# ══════════════════════════════════════════════════════════
#  TOOL CHECKS
# ══════════════════════════════════════════════════════════

def tool_available(name: str) -> bool:
    return shutil.which(name) is not None

HAS_CWEBP               = tool_available("cwebp")
HAS_IDENTIFY            = tool_available("identify")
HAS_TERMUX_BATTERY      = tool_available("termux-battery-status")
HAS_TERMUX_NOTIFICATION = tool_available("termux-notification")
HAS_TERMUX_TOAST        = tool_available("termux-toast")

if not HAS_CWEBP:
    print("Required tool 'cwebp' not found.  Install: pkg install webp")
    sys.exit(1)

# ══════════════════════════════════════════════════════════
#  BACKGROUND ENVIRONMENT GATHERING (ASYNCHRONOUS)
# ══════════════════════════════════════════════════════════

_env_data = {
    "battery": "Unavailable",
    "charging": "Unavailable",
    "temperature": "Unavailable",
    "gpu": "Unavailable",
}

def capture_text(args, timeout=None):
    try:
        cp = subprocess.run(
            args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", timeout=timeout)
        return cp.returncode, cp.stdout or ""
    except FileNotFoundError:
        return 127, ""
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout if isinstance(exc.stdout, str) else ""
        if not out:
            out = exc.output if isinstance(exc.output, str) else ""
        return 124, out or ""
    except Exception as exc:
        return 1, str(exc)

def _gather_env_info():
    if HAS_TERMUX_BATTERY:
        _, battery_out = capture_text(["termux-battery-status"], timeout=10)
        if battery_out.strip():
            try:
                data = json.loads(battery_out)
                if data.get("percentage") is not None:
                    _env_data["battery"] = f"{data['percentage']}%"
                _env_data["charging"] = str(data.get("status", "Unavailable"))
                temp = data.get("temperature")
                if temp is not None:
                    _env_data["temperature"] = f"{float(temp):.1f} °C"
            except Exception:
                pass

    for _prop in ("ro.hardware.egl", "ro.hardware", "ro.board.platform", "ro.gpu.vendor"):
        _, _out = capture_text(["getprop", _prop], timeout=5)
        _val = _out.strip()
        if _val and _val.lower() not in {"unknown", "none", "null"}:
            _env_data["gpu"] = _val
            break

env_thread = threading.Thread(target=_gather_env_info, daemon=True, name="env-gather")
env_thread.start()

# ══════════════════════════════════════════════════════════
#  FORMATTING HELPERS
# ══════════════════════════════════════════════════════════

LABEL_WIDTH = 14

def print_field(label: str, value):
    print(f"{label:<{LABEL_WIDTH}}: {value}")

def trunc(text: str, limit: int = 180) -> str:
    text = "" if text is None else str(text)
    text = text.replace("\r", " ").replace("\n", " ").strip()
    return text if len(text) <= limit else text[: limit - 3] + "..."

def fmt_clock(seconds: float) -> str:
    """HH:MM:SS.mmm"""
    s = max(0.0, float(seconds))
    ms_total = int(round(s * 1000))
    h, r  = divmod(ms_total, 3_600_000)
    m, r  = divmod(r, 60_000)
    s2, ms = divmod(r, 1000)
    return f"{h:02}:{m:02}:{s2:02}.{ms:03d}"

def fmt_ts24(ts: float) -> str:
    if not ts: return "1970-01-01 00:00:00.000"
    dt = datetime.fromtimestamp(ts)
    return dt.strftime("%Y-%m-%d %H:%M:%S") + f".{dt.microsecond // 1000:03d}"

def fmt_size_log(n) -> str:
    """Log file size formatting"""
    n = int(n or 0)
    sign = "-" if n < 0 else ""
    a = abs(n)
    return f"{sign}{a:,} B ({sign}{a/1024:.2f} KB, {sign}{a/1048576:.3f} MB)"

def fmt_size_term(n) -> str:
    """Terminal size formatting"""
    a = abs(int(n or 0))
    sign = "-" if int(n or 0) < 0 else ""
    if a >= 1_048_576: return f"{sign}{a/1048576:.1f} MB"
    if a >= 1024:      return f"{sign}{a/1024:.1f} KB"
    return f"{sign}{a} B"

def fmt_num(val, digits: int = 2) -> str:
    if val is None: return "n/a"
    return f"{val:.{digits}f}"

def fmt_ratio(val) -> str:
    return "n/a" if val is None else f"{val:.2f} : 1"

_STATUS_LABELS = {"converted": "Converted", "failed": "Failed", "ignored": "Ignored"}
def status_label(s: str) -> str:
    return _STATUS_LABELS.get(s, s.title())

def psnr_rating(p) -> str:
    if p is None: return "n/a"
    if p >= 45:   return "Excellent"
    if p >= 40:   return "Very Good"
    if p >= 35:   return "Good"
    if p >= 30:   return "Acceptable"
    return "Poor"

def quality_rating(p) -> str:
    return psnr_rating(p)

def compression_label(r) -> str:
    if r is None: return "n/a"
    if r < 0:     return "Grew"
    if r >= 70:   return "Excellent"
    if r >= 50:   return "Great"
    if r >= 30:   return "Good"
    return "Fair"

# ══════════════════════════════════════════════════════════
#  STARTUP PROMPT
# ══════════════════════════════════════════════════════════

def strip_quotes(s: str) -> str:
    if len(s) >= 2 and s.startswith('"') and s.endswith('"'):
        return s[1:-1]
    if len(s) >= 2 and s.startswith("'") and s.endswith("'"):
        return s[1:-1]
    return s

def prompt_startup(cli_quality=None, cli_source_dir=None) -> tuple:
    default_q = DEFAULT_QUALITY if cli_quality is None else cli_quality
    default_d = SOURCE_DIR if cli_source_dir is None else cli_source_dir

    # Validate a command-line path before asking for any missing value.
    if cli_source_dir is not None and (not default_d.exists() or not default_d.is_dir()):
        print(f"Invalid source folder: {default_d}")
        sys.exit(2)

    # Both values were supplied: there is nothing left to ask.
    if cli_quality is not None and cli_source_dir is not None:
        return default_q, default_d.resolve()

    while True:
        try:
            if cli_source_dir is not None:
                print(f"Quality [0-100, default: {default_q}]:")
            elif cli_quality is not None:
                print(f"Source folder [default: {default_d}]:")
                print("Enter the folder path (quotes are optional here), or press Enter for the default.")
            else:
                print(f"Quality/Source folder [defaults: q={default_q}, path={default_d}]:")
                print("Enter a quality, a path, or a quality followed by a path.")
            raw = input("> ")
        except EOFError:
            return default_q, default_d.resolve()
        except KeyboardInterrupt:
            print("\nAborted.")
            sys.exit(1)

        raw_t = raw.strip()
        if not raw_t:
            return default_q, default_d.resolve()

        # -p was supplied: only quality is missing.
        if cli_source_dir is not None:
            if not raw_t.isdigit():
                print("Enter a quality number from 0 to 100, or press Enter for the default.")
                continue
            quality = int(raw_t)
            if not 0 <= quality <= 100:
                print("Quality must be between 0 and 100.")
                continue
            return quality, default_d.resolve()

        # -q was supplied: only the source path is missing.
        if cli_quality is not None:
            path_str = strip_quotes(raw_t)
            candidate = Path(path_str).expanduser()
            if not candidate.exists() or not candidate.is_dir():
                print(f"Invalid source folder: {candidate}")
                continue
            return default_q, candidate.resolve()

        # No startup flags: retain the flexible interactive input.
        parts = raw_t.split(None, 1)
        first_token = parts[0]

        if first_token.isdigit() or (first_token.startswith("-") and first_token[1:].isdigit()):
            quality = int(first_token)
            if not 0 <= quality <= 100:
                print("Quality must be between 0 and 100.")
                continue
            path_str = strip_quotes(parts[1].strip()) if len(parts) > 1 else None
        else:
            quality = default_q
            path_str = strip_quotes(raw_t)

        if path_str is not None:
            candidate = Path(path_str).expanduser()
            if not candidate.exists() or not candidate.is_dir():
                print(f"Invalid source folder: {candidate}")
                continue
            chosen_dir = candidate
        else:
            chosen_dir = default_d

        return quality, chosen_dir.resolve()

# ══════════════════════════════════════════════════════════
#  SUBPROCESS HELPERS
# ══════════════════════════════════════════════════════════

def safe_unlink(path: Path):
    try: path.unlink()
    except Exception: pass

def safe_replace(src: Path, dst: Path):
    os.replace(src, dst)

def drain_process(proc) -> str:
    try:
        if proc.stdout is not None:
            try:
                out, _ = proc.communicate(timeout=2)
                return out or ""
            except subprocess.TimeoutExpired:
                proc.kill()
                out, _ = proc.communicate(timeout=2)
                return out or ""
        return ""
    except Exception:
        return ""

def is_artifact_file(path: Path, log_name: str) -> bool:
    name = path.name
    return (name == log_name
            or name.startswith("mpvKt_images_to_webp_")
            or name.startswith("mpvKt_webp_q")
            or name.endswith(".webp.tmp"))

# ══════════════════════════════════════════════════════════
#  IMAGE INFO
# ══════════════════════════════════════════════════════════

def basic_image_info(path: Path):
    fallback = {"jpg": "JPEG", "jpeg": "JPEG", "png": "PNG"}
    fb = fallback.get(path.suffix.lower().lstrip("."),
                      path.suffix.upper().lstrip(".") or "unknown")
    if not HAS_IDENTIFY:
        return fb, "unknown"
    rc, out = capture_text(
        ["identify", "-ping", "-format", "%m|%wx%h", str(path)], timeout=15)
    if rc != 0 or not out.strip():
        return fb, "unknown"
    line  = out.strip().splitlines()[-1]
    parts = line.split("|")
    if len(parts) < 2:
        return fb, "unknown"
    return parts[0].strip() or fb, parts[1].strip() or "unknown"

def parse_pipe_values(line: str):
    return [p.strip() for p in line.split("|") if p.strip()]

def parse_encoder_output(raw: str) -> dict:
    info = {k: None for k in (
        "encoder_read_time", "encoder_encode_time",
        "psnr_y", "psnr_u", "psnr_v", "psnr_all", "bpp",
        "intra4", "intra4_pct", "intra16", "intra16_pct",
        "skipped_blocks", "skipped_pct",
        "header_bytes", "header_pct",
        "mode_part_bytes", "mode_part_pct",
        "macroblocks", "macroblocks_total", "quantizer", "filter_level",
    )}
    if not raw:
        return info
    
    m = _RE_READ_TIME.search(raw)
    if m: info["encoder_read_time"] = float(m.group(1))
    
    m = _RE_ENC_TIME.search(raw)
    if m: info["encoder_encode_time"] = float(m.group(1))
    
    m = _RE_PSNR.search(raw)
    if m:
        info["psnr_y"]   = float(m.group(1))
        info["psnr_u"]   = float(m.group(2))
        info["psnr_v"]   = float(m.group(3))
        info["psnr_all"] = float(m.group(4))
        info["bpp"]      = float(m.group(5))
        
    m = _RE_INTRA4.search(raw)
    if m: info["intra4"],  info["intra4_pct"]  = int(m.group(1)), m.group(2)
    
    m = _RE_INTRA16.search(raw)
    if m: info["intra16"], info["intra16_pct"] = int(m.group(1)), m.group(2)
    
    m = _RE_SKIPPED.search(raw)
    if m: info["skipped_blocks"], info["skipped_pct"] = int(m.group(1)), m.group(2)
    
    m = _RE_HEADER.search(raw)
    if m: info["header_bytes"],    info["header_pct"]    = int(m.group(1)), m.group(2)
    
    m = _RE_MODEPART.search(raw)
    if m: info["mode_part_bytes"], info["mode_part_pct"] = int(m.group(1)), m.group(2)
    
    m = _RE_MACRO.search(raw)
    if m:
        vals = parse_pipe_values(m.group(1))
        if vals:
            info["macroblocks"] = vals[:4]
            if len(vals) > 4:
                info["macroblocks_total"] = vals[4]
                
    m = _RE_QUANT.search(raw)
    if m: info["quantizer"]    = parse_pipe_values(m.group(1))
    
    m = _RE_FILTER.search(raw)
    if m: info["filter_level"] = parse_pipe_values(m.group(1))
    
    return info

# ══════════════════════════════════════════════════════════
#  NOTIFICATION HELPERS
# ══════════════════════════════════════════════════════════

_NOTIF_ERRORS      = deque(maxlen=100)
_NOTIF_ERRORS_LOCK = threading.Lock()

def _record_notif_err(label: str, rc=None, stderr: str = "", exc: str = ""):
    e = {"label": label}
    if rc is not None: e["returncode"] = rc
    if stderr:         e["stderr"]     = stderr
    if exc:            e["exception"]  = exc
    with _NOTIF_ERRORS_LOCK:
        _NOTIF_ERRORS.append(e)

def send_notification(nid: int, title: str, content: str, ongoing: bool = False):
    if not HAS_TERMUX_NOTIFICATION:
        return
    try:
        cmd = ["termux-notification", "--id", str(nid),
               "--title", title, "--content", content]
        if ongoing:
            cmd.extend(["--ongoing", "--alert-once"])
        cp = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, errors="replace", timeout=8)
        if cp.returncode != 0:
            _record_notif_err(f"termux-notification id={nid}",
                              rc=cp.returncode, stderr=cp.stderr)
    except Exception as e:
        _record_notif_err(f"termux-notification id={nid}", exc=str(e))

def send_toast(msg: str):
    if not HAS_TERMUX_TOAST:
        return
    try:
        cp = subprocess.run(["termux-toast", "-s", msg],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, errors="replace", timeout=8)
        if cp.returncode != 0:
            _record_notif_err("termux-toast",
                              rc=cp.returncode, stderr=cp.stderr)
    except Exception as e:
        _record_notif_err("termux-toast", exc=str(e))

def send_notification_async(nid: int, title: str, content: str, ongoing: bool = False):
    if not HAS_TERMUX_NOTIFICATION:
        return
    try:
        cmd = ["termux-notification", "--id", str(nid),
               "--title", title, "--content", content]
        if ongoing:
            cmd.extend(["--ongoing", "--alert-once"])
        subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        pass

def send_toast_async(msg: str):
    if not HAS_TERMUX_TOAST:
        return
    try:
        cmd = ["termux-toast", "-s", msg]
        subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        pass

def _get_eta_str(done: int, total_attempted: int, elapsed: float, speed: float) -> str:
    if done >= ETA_MIN_DONE and elapsed >= ETA_MIN_ELAPSED and speed > 1e-6:
        eta = (total_attempted - done) / speed
        return fmt_clock(eta)
    return "00:00:00.000"

# ══════════════════════════════════════════════════════════
#  GLOBAL STATE
# ══════════════════════════════════════════════════════════

PRINT_LOCK   = threading.Lock()
ABORT_LOCK   = threading.Lock()

ABORT_EVENT    = threading.Event()
NOTIF_STOP     = threading.Event()
DASHBOARD_STOP = threading.Event()

CANCEL_REQUEST_TS        = None
WORKERS_ACTIVE_AT_CANCEL = 0

_progress_done = 0
_abort_reason  = ""
_conv_count    = 0
_fail_count    = 0
_ign_count     = 0

_ACTIVE_PROCS      = set()
_ACTIVE_PROCS_LOCK = threading.Lock()

def _register_proc(proc):
    with _ACTIVE_PROCS_LOCK:
        _ACTIVE_PROCS.add(proc)

def _unregister_proc(proc):
    with _ACTIVE_PROCS_LOCK:
        _ACTIVE_PROCS.discard(proc)

def _kill_all_procs():
    with _ACTIVE_PROCS_LOCK:
        procs = list(_ACTIVE_PROCS)
    for p in procs:
        try: p.kill()
        except Exception: pass

# ══════════════════════════════════════════════════════════
#  WORKER DASHBOARD SLOTS
# ══════════════════════════════════════════════════════════

_IDLE_SLOT = {"state": "idle", "file": "", "size": 0, "res": "", "start_ts": 0.0}

_worker_slots: list = []
_WORKER_LOCK  = threading.Lock()

_free_slots      = []
_free_slots_cond = threading.Condition()

def _init_worker_slots():
    global _worker_slots, _free_slots
    _worker_slots = [dict(_IDLE_SLOT) for _ in range(PARALLEL)]
    with _free_slots_cond:
        _free_slots = list(range(PARALLEL))

def _acquire_slot():
    with _free_slots_cond:
        while not _free_slots:
            if ABORT_EVENT.is_set():
                return None
            _free_slots_cond.wait(timeout=0.05)
        return _free_slots.pop(0)

def _release_slot(slot: int):
    with _free_slots_cond:
        if slot not in _free_slots:
            _free_slots.append(slot)
        _free_slots_cond.notify_all()

def _worker_activate(slot: int, file: str, size: int, res: str, start_ts: float):
    with _WORKER_LOCK:
        s = _worker_slots[slot]
        s["state"] = "active"
        s["file"] = file
        s["size"] = size
        s["res"] = res
        s["start_ts"] = start_ts

def _worker_deactivate(slot: int):
    with _WORKER_LOCK:
        s = _worker_slots[slot]
        s["state"] = "idle"
        s["file"] = ""
        s["size"] = 0
        s["res"] = ""
        s["start_ts"] = 0.0

def _worker_get_snapshot() -> list:
    with _WORKER_LOCK:
        return [(s["state"], s["file"], s["size"], s["res"], s["start_ts"]) 
                for s in _worker_slots]

def _get_done() -> int:
    return _progress_done

def _count_by_status():
    return (_conv_count, _fail_count, _ign_count)

def _set_abort_reason(reason: str):
    global _abort_reason
    with ABORT_LOCK:
        if not _abort_reason:
            _abort_reason = reason

def _get_abort_reason() -> str:
    with ABORT_LOCK:
        return _abort_reason

# ══════════════════════════════════════════════════════════
#  WORKER DASHBOARD
# ══════════════════════════════════════════════════════════

_DASH_LINES = 1 + 1 + 1 + PARALLEL

_WP_FNAME_W = 50
_WP_RES_W   = 11
_WP_SIZE_W  = 9

def _worker_row_ansi(i: int, s: tuple, now: float) -> str:
    state, fname, size, res, start_ts = s
    slot_label = f"{C_YELLOW}[W{i+1}]{C_RESET}"
    if state == "idle":
        return f"  {slot_label}  {C_GRAY}Idle{C_RESET}"
    w_elapsed = now - start_ts if start_ts > 0 else 0.0
    timer     = f"{C_YELLOW}{fmt_clock(w_elapsed)}{C_RESET}"
    fname     = fname or ""
    fname_display = (fname[:_WP_FNAME_W - 1] + "…") if len(fname) > _WP_FNAME_W else fname
    fname_col = f"{fname_display:<{_WP_FNAME_W}}"
    res       = res or "unknown"
    res_col   = f"{C_CYAN}{res:<{_WP_RES_W}}{C_RESET}"
    size_col  = f"{C_MAGENTA}{fmt_size_term(size):<{_WP_SIZE_W}}{C_RESET}"
    return f"  {slot_label}  {fname_col}  {res_col}  {size_col}  {timer}"

def _build_dashboard_lines(start_ts: float, total_attempted: int) -> list:
    now     = time.time()
    elapsed = now - start_ts
    done    = _get_done()

    conv, fail, ign = _count_by_status()

    speed   = done / elapsed if elapsed > 1e-6 else 0.0
    eta_str = _get_eta_str(done, total_attempted, elapsed, speed)

    status_line = (
        f"{fmt_clock(elapsed)}"
        f"    {C_GREEN}{done}/{total_attempted}{C_RESET}"
        f"    {C_GREEN}C{conv}{C_RESET}"
        f"    {C_RED}F{fail}{C_RESET}"
        f"    {C_YELLOW}I{ign}{C_RESET}"
        f"    {C_GRAY}ETA{C_RESET} {C_CYAN}{eta_str}{C_RESET}"
        f"    {C_BLUE}{speed:.2f} img/s{C_RESET}"
    )

    slots     = _worker_get_snapshot()
    ansi_rows = [_worker_row_ansi(i, s, now) for i, s in enumerate(slots)]

    wp_hdr = "Workers"

    lines = [status_line, "", wp_hdr] + ansi_rows

    while len(lines) < _DASH_LINES:
        lines.append("")
    return lines[:_DASH_LINES]

def _render_dashboard(start_ts: float, total_attempted: int, is_final: bool = False):
    lines = _build_dashboard_lines(start_ts, total_attempted)
    payload = "".join(f"\r\033[K{line}\n" for line in lines)
    if not is_final and _DASH_LINES > 0:
        payload += f"\033[{_DASH_LINES}A"
        
    with PRINT_LOCK:
        sys.stdout.write(payload)
        sys.stdout.flush()

def _dashboard_loop(start_ts: float, total_attempted: int):
    interval = 1.0 / DASHBOARD_REFRESH_FPS

    with PRINT_LOCK:
        sys.stdout.write(CURSOR_HIDE)
        sys.stdout.write("\033[?7l")
        if _DASH_LINES > 0:
            sys.stdout.write("\n" * _DASH_LINES)
            sys.stdout.write(f"\033[{_DASH_LINES}A")
        sys.stdout.flush()

    try:
        while not DASHBOARD_STOP.wait(timeout=interval):
            _render_dashboard(start_ts, total_attempted, is_final=False)
    finally:
        with PRINT_LOCK:
            _restore_cursor()

# ══════════════════════════════════════════════════════════
#  NOTIFICATION LOOP
# ══════════════════════════════════════════════════════════

def _notif_loop(start_ts: float, total_attempted: int):
    last_notif  = 0.0
    last_toast  = time.time()

    while not NOTIF_STOP.is_set():
        now     = time.time()
        elapsed = now - start_ts
        done    = _get_done()
        speed   = done / elapsed if elapsed > 1e-6 else 0.0
        conv, fail, ign = _count_by_status()
        active  = sum(1 for s in _worker_get_snapshot() if s[0] != "idle")

        eth = int(elapsed) // 3600
        etm = (int(elapsed) % 3600) // 60
        ets = int(elapsed) % 60
        if eth > 0:
            elapsed_s = f"{eth:02}:{etm:02}:{ets:02}"
        else:
            elapsed_s = f"{etm:02}:{ets:02}"

        eta_s = _get_eta_str(done, total_attempted, elapsed, speed)

        if now - last_notif >= NOTIF_INTERVAL:
            content = f"{done}/{total_attempted} • ETA {eta_s} • {speed:.2f} img/s\nC{conv} F{fail} I{ign} • {elapsed_s} • A{active}"
            send_notification(NOTIFICATION_ID, "WebP Conversion", content, ongoing=True)
            last_notif = now

        if now - last_toast >= TOAST_INTERVAL:
            send_toast(f"C{conv} F{fail} I{ign} ETA {eta_s} • {elapsed_s}")
            last_toast = now

        NOTIF_STOP.wait(timeout=0.1)

# ══════════════════════════════════════════════════════════
#  PRE-BUILD REPORT BLOCKS & PRE-FORMATTING
# ══════════════════════════════════════════════════════════

def _build_report_block_body(item: dict) -> str:
    status   = item.get("status", "unknown")
    stat_lbl = status_label(status)

    name = item.get('name', 'n/a')
    path = item.get('path', 'n/a')
    fmt = item.get('format', 'n/a')
    res = item.get('resolution', 'n/a')
    in_size_str = fmt_size_log(item.get('in_size', 0))
    modified = item.get('modified', 'n/a')

    w_label = item.get('worker_label', 'n/a')
    t_name = item.get('thread_name', 'n/a')
    t_id = item.get('thread_id')
    t_id_str = 'n/a' if t_id is None else str(t_id)
    n_tid = item.get('native_thread_id')
    n_tid_str = 'n/a' if n_tid is None else str(n_tid)

    start_ts = fmt_ts24(item.get('started_ts', 0))
    enc_start = fmt_ts24(item.get('encode_start_ts', 0))
    enc_end = fmt_ts24(item.get('encode_end_ts', 0))
    fin_ts = fmt_ts24(item.get('finished_ts', 0))

    pre = item.get('pre_time')
    pre_str = 'n/a' if pre is None else f"{pre:.3f} s"
    enc = item.get('encode_time')
    enc_str = 'n/a' if enc is None else f"{enc:.3f} s"
    post = item.get('post_time')
    post_str = 'n/a' if post is None else f"{post:.3f} s"
    tot = item.get('total_time')
    tot_str = 'n/a' if tot is None else f"{tot:.3f} s"

    decision = item.get('decision', 'n/a')
    ret_code = item.get('return_code')
    ret_code_str = 'n/a' if ret_code is None else str(ret_code)
    reason = item.get('reason')
    cmd = item.get('cmd', 'n/a')

    lines = [
        f"\nSource\n"
        f"Name            : {name}\n"
        f"Path            : {path}\n"
        f"Format          : {fmt}\n"
        f"Resolution      : {res}\n"
        f"Size            : {in_size_str}\n"
        f"Modified        : {modified}\n"
        f"\nWorker\n"
        f"Slot            : {w_label}\n"
        f"Thread name     : {t_name}\n"
        f"Thread id       : {t_id_str}\n"
        f"Native tid      : {n_tid_str}\n"
        f"\nTimeline\n"
        f"Started         : {start_ts}\n"
        f"Encode start    : {enc_start}\n"
        f"Encode end      : {enc_end}\n"
        f"Finished        : {fin_ts}\n"
        f"\nTiming\n"
        f"Pre-encode      : {pre_str}\n"
        f"Encode          : {enc_str}\n"
        f"Post-process    : {post_str}\n"
        f"Total           : {tot_str}\n"
        f"\nResult\n"
        f"Status          : {stat_lbl}\n"
        f"Decision        : {decision}\n"
        f"Return code     : {ret_code_str}\n"
    ]

    if reason:
        lines.append(f"Reason          : {reason}\n")
    lines.append(f"Command         : {cmd}\n")

    if status == "converted":
        out_name = item.get('out_name', 'n/a')
        out_size_str = fmt_size_log(item.get('out_size', 0))
        saved_str = fmt_size_log(item.get('saved', 0))
        reduction = item.get('reduction')
        reduction_str = 'n/a' if reduction is None else f"{reduction:.2f}%"
        ratio = item.get('ratio')
        ratio_str = 'n/a' if ratio is None else f"{ratio:.2f} : 1"
        tier = item.get('tier', 'n/a')
        psnr = item.get('psnr')
        psnr_str = 'n/a' if psnr is None else f"{psnr:.2f} dB  ({psnr_rating(psnr)})"
        bpp = item.get('bpp')
        bpp_str = 'n/a' if bpp is None else f"{bpp:.3f} bpp"

        lines.append(
            f"\nOutput\n"
            f"File            : {out_name}\n"
            f"Size            : {out_size_str}\n"
            f"Saved           : {saved_str}\n"
            f"Reduction       : {reduction_str}\n"
            f"Ratio           : {ratio_str}\n"
            f"Tier            : {tier}\n"
            f"PSNR            : {psnr_str}\n"
            f"BPP             : {bpp_str}\n"
        )
        if item.get("larger_output"):
            lines.append("Warning         : output larger than input\n")

        rt = item.get("encoder_read_time")
        rt_str = 'n/a' if rt is None else f"{rt:.3f} s"
        et = item.get("encoder_encode_time")
        et_str = 'n/a' if et is None else f"{et:.3f} s"
        lines.append(
            f"\nEncoder Analysis\n"
            f"Read time       : {rt_str}\n"
            f"Encode          : {et_str}\n"
        )

        psnr_y, psnr_u, psnr_v = item.get("psnr_y"), item.get("psnr_u"), item.get("psnr_v")
        if psnr_y is not None and psnr_u is not None and psnr_v is not None:
            lines.append(f"PSNR Y/U/V      : {psnr_y:.2f} / {psnr_u:.2f} / {psnr_v:.2f} dB\n")
        else:
            lines.append("PSNR Y/U/V      : n/a\n")

        intra4 = item.get("intra4")
        if intra4 is not None:
            i4p = item.get('intra4_pct', 'n/a')
            i16 = item.get('intra16')
            i16p = item.get('intra16_pct', 'n/a')
            sb = item.get('skipped_blocks')
            sbp = item.get('skipped_pct', 'n/a')
            lines.append(
                f"  Block usage\n"
                f"    intra4   : {intra4} ({i4p})\n"
                f"    intra16  : {i16} ({i16p})\n"
                f"    skipped  : {sb} ({sbp})\n"
            )

        hb = item.get("header_bytes")
        mpb = item.get("mode_part_bytes")
        if hb is not None or mpb is not None:
            lines.append("  Header / Partition\n")
            if hb is not None:
                hbp = item.get('header_pct', 'n/a')
                lines.append(f"    header    : {hb} bytes ({hbp})\n")
            if mpb is not None:
                mpbp = item.get('mode_part_pct', 'n/a')
                lines.append(f"    mode-part : {mpb} bytes ({mpbp})\n")

        mb = item.get("macroblocks")
        qz = item.get("quantizer")
        fl = item.get("filter_level")
        if mb or qz or fl:
            lines.append("  Segments\n")
            if mb:
                ml = " | ".join(mb)
                mt = item.get("macroblocks_total")
                if mt:
                    ml += f" ({mt})"
                lines.append(f"    macroblocks : {ml}\n")
            if qz:
                lines.append(f"    quantizer   : {' | '.join(qz)}\n")
            if fl:
                lines.append(f"    filter lvl  : {' | '.join(fl)}\n")

        raw  = item.get("raw_output", "")
        esig = item.get("encoder_signal")
        esig_str = 'none' if esig is None else str(esig)
        rol = item.get('raw_output_len', len(raw))
        to = item.get('encoder_timed_out', False)
        ek = item.get('encoder_killed', False)
        
        lines.append(
            f"\nRaw Encoder Output\n"
            f"  length        : {rol} bytes\n"
            f"  timed out     : {to}\n"
            f"  killed        : {ek}\n"
            f"  signal        : {esig_str}\n\n"
        )
        lines.append((raw.rstrip() + "\n") if raw else "  (no output)\n")

    else:
        raw = item.get("raw_output", "")
        if raw:
            esig = item.get("encoder_signal")
            esig_str = 'none' if esig is None else str(esig)
            rol = item.get('raw_output_len', len(raw))
            to = item.get('encoder_timed_out', False)
            ek = item.get('encoder_killed', False)
            lines.append(
                f"\nRaw Encoder Output\n"
                f"  length        : {rol} bytes\n"
                f"  timed out     : {to}\n"
                f"  killed        : {ek}\n"
                f"  signal        : {esig_str}\n\n"
                f"{raw.rstrip()}\n"
            )

        d = item.get("diag") or {}
        if d:
            lines.append("\nFailure Diagnostics\n")
            for dkey in ("source_path", "output_path", "command", "cwd",
                         "python_exe", "python_version", "platform",
                         "PATH", "LD_LIBRARY_PATH", "HOME", "TMPDIR"):
                v = d.get(dkey, "")
                if v:
                    lines.append(f"  {dkey:<18}: {v}\n")
            for k in ("proc_started", "proc_timed_out", "proc_killed", "proc_signal",
                      "return_code", "exc_type", "exc_message", "exc_errno", "exc_strerror"):
                val = d.get(k, "none" if k == "proc_signal" else "")
                lines.append(f"  {k:<18}: {val}\n")
            notes = d.get("notes") or []
            if notes:
                lines.append("  Notes\n")
                for note in notes:
                    lines.append(f"    • {note}\n")

    tb = item.get("traceback_text")
    if tb:
        lines.append(f"\nTraceback\n{tb.rstrip()}\n")

    return "".join(lines)

# ══════════════════════════════════════════════════════════
#  CORE WORKER
# ══════════════════════════════════════════════════════════

def classify_and_process(src, index: int):
    worker_slot = _acquire_slot()

    _thread       = threading.current_thread()
    _thread_name  = _thread.name
    _thread_id    = _thread.ident
    try:
        _native_tid = threading.get_native_id()
    except AttributeError:
        _native_tid = None

    src             = Path(src)
    started_ts      = time.time()
    encode_start_ts = started_ts
    encode_end_ts   = started_ts
    return_code     = None
    raw_output      = ""
    raw_output_len  = 0
    encoder_timed_out = False
    encoder_killed    = False
    encoder_signal    = None
    cmd_str         = "n/a"
    reason          = ""
    traceback_text  = ""
    out_name        = ""
    out_size        = None
    saved = reduction = ratio = psnr = None
    fmt = res       = "unknown"
    modified        = "unknown"
    mtime_ts        = 0.0
    decision        = "n/a"
    larger_output   = False
    enc_read_time   = enc_time = None
    psnr_y = psnr_u = psnr_v = psnr_all = bpp = None
    intra4 = intra4_pct = intra16 = intra16_pct = None
    skipped_blocks  = skipped_pct = None
    header_bytes    = header_pct = None
    mode_part_bytes = mode_part_pct = None
    macroblocks     = macroblocks_total = quantizer = filter_level = None
    out_stem        = src.stem
    in_size         = 0

    diag: dict = {
        "source_path":        str(src),
        "output_path":        "n/a",
        "command":            "n/a",
        "cwd":                str(Path.cwd()),
        "python_exe":         sys.executable,
        "python_version":     sys.version,
        "platform":           platform.platform(),
        "PATH":               os.environ.get("PATH", ""),
        "LD_LIBRARY_PATH":    os.environ.get("LD_LIBRARY_PATH", ""),
        "HOME":               os.environ.get("HOME", ""),
        "TMPDIR":             os.environ.get("TMPDIR", ""),
        "return_code":        None,
        "proc_started":       False,
        "proc_timed_out":     False,
        "proc_killed":        False,
        "proc_signal":        None,
        "stdout_stderr":      "",
        "exc_type":           "",
        "exc_message":        "",
        "exc_errno":          "",
        "exc_strerror":       "",
        "traceback":          "",
        "notes":              [],
    }

    def pack(sts: str, **extra) -> dict:
        finished = time.time()
        base = {
            "status"     : sts,
            "decision"   : decision if decision != "n/a" else {
                "converted": "done",
                "failed":    "leave",
                "ignored":   "ignored",
            }.get(sts, "n/a"),
            "index"      : index,
            "worker_slot"    : worker_slot,
            "worker_label"   : f"W{worker_slot + 1}" if worker_slot is not None else "W?",
            "thread_name"    : _thread_name,
            "thread_id"      : _thread_id,
            "native_thread_id": _native_tid,
            "name"       : src.name,
            "path"       : str(src),
            "format"     : fmt,
            "resolution" : res,
            "in_size"    : in_size,
            "modified"   : modified,
            "mtime_ts"   : mtime_ts,
            "started_ts"      : started_ts,
            "encode_start_ts" : encode_start_ts,
            "encode_end_ts"   : encode_end_ts,
            "finished_ts"     : finished,
            "pre_time"   : max(0.0, encode_start_ts - started_ts),
            "encode_time": max(0.0, encode_end_ts   - encode_start_ts),
            "post_time"  : max(0.0, finished        - encode_end_ts),
            "total_time" : max(0.0, finished        - started_ts),
            "return_code": return_code,
            "reason"     : reason,
            "traceback_text": traceback_text,
            "cmd"        : cmd_str,
            "raw_output"      : raw_output,
            "raw_output_len"  : raw_output_len,
            "encoder_timed_out": encoder_timed_out,
            "encoder_killed"  : encoder_killed,
            "encoder_signal"  : encoder_signal,
            "diag"       : diag,
            "out_name"   : out_name,
            "out_size"   : out_size,
            "saved"      : saved,
            "reduction"  : reduction,
            "ratio"      : ratio,
            "psnr"       : psnr,
            "quality_rating" : psnr_rating(psnr),
            "tier"       : compression_label(reduction),
            "larger_output"  : larger_output,
            "encoder_read_time"   : enc_read_time,
            "encoder_encode_time" : enc_time,
            "psnr_y"  : psnr_y,   "psnr_u": psnr_u,
            "psnr_v"  : psnr_v,   "psnr_all": psnr_all, "bpp": bpp,
            "intra4"  : intra4,   "intra4_pct":  intra4_pct,
            "intra16" : intra16,  "intra16_pct": intra16_pct,
            "skipped_blocks" : skipped_blocks, "skipped_pct": skipped_pct,
            "header_bytes"   : header_bytes,   "header_pct":  header_pct,
            "mode_part_bytes": mode_part_bytes, "mode_part_pct": mode_part_pct,
            "macroblocks"    : macroblocks,     "macroblocks_total": macroblocks_total,
            "quantizer"      : quantizer,
            "filter_level"   : filter_level,
        }
        base.update(extra)

        # Pre-build index summary line
        reason_val = base.get("reason", "")
        path_str   = base.get("path") or base.get("name", "n/a")
        idx_line   = (f"  {path_str}"
                      f"  —  {fmt_size_log(base.get('in_size', 0))}"
                      f"  —  {base.get('modified', 'n/a')}"
                      f"  —  {status_label(sts)}")
        if reason_val and sts in {"failed", "ignored"}:
            idx_line += f"  —  {trunc(reason_val, 90)}"
        base["index_line"] = idx_line

        # Pre-build report details block
        base["report_block_body"] = _build_report_block_body(base)
        return base

    try:
        try:
            stat     = src.stat()
            in_size  = stat.st_size
            mtime_ts = stat.st_mtime
            modified = datetime.fromtimestamp(mtime_ts).strftime("%Y-%m-%d %H:%M:%S")
        except (FileNotFoundError, PermissionError, IsADirectoryError, NotADirectoryError, OSError) as exc:
            traceback_text = traceback.format_exc()
            diag["exc_type"]    = type(exc).__name__
            diag["exc_message"] = str(exc)
            diag["traceback"] = traceback_text
            decision = "leave"
            reason   = f"Source file error: {exc}"
            diag["notes"].append("Source file disappeared or inaccessible before processing")
            return pack("failed")
        
        if worker_slot is None:
            decision = "leave"
            reason = "aborted before processing"
            return pack("failed")

        fmt, res = basic_image_info(src)

        if _STEM_COLLISION_SET and src.stem.lower() in _STEM_COLLISION_SET:
            out_stem = src.stem + src.suffix
        else:
            out_stem = src.stem
        final_out = OUT_DIR / f"{out_stem}.webp"
        temp_out  = OUT_DIR / f".{out_stem}.{index}.webp.tmp"
        diag["output_path"] = str(final_out)

        _worker_activate(worker_slot, src.name, in_size, res, time.time())

        cmd = [
            "cwebp", "-m", str(DEFAULT_METHOD), "-q", str(QUALITY),
            "-metadata", "all", str(src), "-o", str(temp_out), "-v",
        ]
        cmd_str          = " ".join(cmd)
        diag["command"]  = cmd_str

        if ABORT_EVENT.is_set():
            decision = "leave"
            reason   = "Cancelled by user"
            diag["notes"].append("Cancelled before starting subprocess")
            return pack("failed")

        encode_start_ts = time.time()
        safe_unlink(temp_out)

        try:
            with subprocess.Popen(
                cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace"
            ) as proc:
                diag["proc_started"] = True
                _register_proc(proc)
                
                if ABORT_EVENT.is_set():
                    proc.kill()
                    
                try:
                    while True:
                        try:
                            return_code = proc.wait(timeout=0.05)
                            break
                        except subprocess.TimeoutExpired:
                            pass

                        if ABORT_EVENT.is_set():
                            proc.kill()
                            diag["proc_killed"] = True
                            encoder_killed      = True
                            
                            raw_output = drain_process(proc)
                            diag["stdout_stderr"] = raw_output
                            
                            decision = "leave"
                            reason   = "Cancelled by user"
                            diag["notes"].append("Subprocess killed due to user cancellation")
                            return pack("failed")
                finally:
                    _unregister_proc(proc)
                    
                diag["return_code"] = return_code
                raw_output          = drain_process(proc)
                raw_output_len      = len(raw_output)
                diag["stdout_stderr"] = raw_output
                
        except Exception as exc:
            diag["proc_started"] = False
            diag["exc_type"]     = type(exc).__name__
            diag["exc_message"]  = str(exc)
            en = getattr(exc, "errno", None)
            if en is not None:
                diag["exc_errno"]    = en
                try:    diag["exc_strerror"] = os.strerror(en)
                except: diag["exc_strerror"] = ""
            diag["traceback"]    = traceback.format_exc()
            diag["notes"].append("cwebp subprocess never started")
            traceback_text = diag["traceback"]
            decision = "leave"
            reason   = f"could not start cwebp: {exc}"
            return pack("failed")

        encode_end_ts = time.time()

        if return_code is not None and return_code < 0:
            encoder_signal    = -return_code
            diag["proc_signal"] = encoder_signal
            diag["notes"].append(f"cwebp terminated by signal {encoder_signal}")

        metrics          = parse_encoder_output(raw_output)
        enc_read_time    = metrics["encoder_read_time"]
        enc_time         = metrics["encoder_encode_time"]
        psnr_y           = metrics["psnr_y"]
        psnr_u           = metrics["psnr_u"]
        psnr_v           = metrics["psnr_v"]
        psnr_all         = metrics["psnr_all"]
        bpp              = metrics["bpp"]
        intra4           = metrics["intra4"]
        intra4_pct       = metrics["intra4_pct"]
        intra16          = metrics["intra16"]
        intra16_pct      = metrics["intra16_pct"]
        skipped_blocks   = metrics["skipped_blocks"]
        skipped_pct      = metrics["skipped_pct"]
        header_bytes     = metrics["header_bytes"]
        header_pct       = metrics["header_pct"]
        mode_part_bytes  = metrics["mode_part_bytes"]
        mode_part_pct    = metrics["mode_part_pct"]
        macroblocks     = metrics["macroblocks"]
        macroblocks_total = metrics["macroblocks_total"]
        quantizer        = metrics["quantizer"]
        filter_level     = metrics["filter_level"]

        if return_code != 0 or not temp_out.exists():
            decision = "leave"
            reason   = (raw_output.strip()
                        or f"cwebp exited with code {return_code}")
            diag["notes"].append(
                "temp output missing" if not temp_out.exists()
                else f"non-zero exit code {return_code}")
            return pack("failed")

        try:
            safe_replace(temp_out, final_out)
            os.utime(final_out, (stat.st_atime, stat.st_mtime))
        except Exception as exc:
            traceback_text   = traceback.format_exc()
            diag["exc_type"]    = type(exc).__name__
            diag["exc_message"] = str(exc)
            en = getattr(exc, "errno", None)
            if en is not None:
                diag["exc_errno"]    = en
                try:    diag["exc_strerror"] = os.strerror(en)
                except: diag["exc_strerror"] = ""
            diag["traceback"] = traceback_text
            diag["notes"].append("failed to finalize / utime output file")
            decision = "leave"
            reason   = f"could not finalize output: {exc}"
            return pack("failed")

        out_size      = final_out.stat().st_size
        saved         = in_size - out_size
        reduction     = (saved / in_size * 100.0) if in_size else 0.0
        ratio         = (in_size / out_size) if out_size else 0.0
        out_name      = final_out.name
        psnr          = psnr_all
        larger_output = out_size > in_size
        decision      = "done"
        return pack("converted")

    except (FileNotFoundError, PermissionError, IsADirectoryError, NotADirectoryError, OSError) as exc:
        diag["exc_type"]    = type(exc).__name__
        diag["exc_message"] = str(exc)
        en = getattr(exc, "errno", None)
        if en is not None:
            diag["exc_errno"] = en
            try:    diag["exc_strerror"] = os.strerror(en)
            except: diag["exc_strerror"] = ""
        diag["traceback"] = traceback.format_exc()
        traceback_text = diag["traceback"]
        decision = "leave"
        reason   = f"Expected filesystem error: {exc}"
        return pack("failed")

    except Exception as exc:
        diag["exc_type"]    = type(exc).__name__
        diag["exc_message"] = str(exc)
        en = getattr(exc, "errno", None)
        if en is not None:
            diag["exc_errno"]    = en
            try:    diag["exc_strerror"] = os.strerror(en)
            except: diag["exc_strerror"] = ""
        diag["traceback"] = traceback.format_exc()
        traceback_text = diag["traceback"]
        decision = "leave"
        reason   = "unexpected script error"
        _set_abort_reason("Unexpected worker exception")
        return pack("failed")

    finally:
        safe_unlink(OUT_DIR / f".{out_stem}.{index}.webp.tmp")
        if worker_slot is not None:
            _worker_deactivate(worker_slot)
            _release_slot(worker_slot)

# ══════════════════════════════════════════════════════════
#  REPORT HELPERS
# ══════════════════════════════════════════════════════════

def write_file_block(log, item: dict, total_files: int, report_idx: int):
    log.write(
        f"\n{SUB_DIV}\n"
        f"Entry {report_idx}/{total_files}\n"
        f"{SUB_DIV}\n"
        f"{item['report_block_body']}"
    )

def simple_index_line(item: dict) -> str:
    return item.get("index_line") or ""

# ══════════════════════════════════════════════════════════
#  REPORT WRITER
# ══════════════════════════════════════════════════════════

def write_report(log_path: Path, *, stats: dict):
    S = stats
    
    with open(log_path, "w", encoding="utf-8") as log:
        def kv(lbl, val):
            log.write(f"{lbl:<19}: {val}\n")

        def _leader(label: str, item_obj, val_fn):
            val = val_fn(item_obj) if item_obj else "n/a"
            log.write(f"  {label} — {val}\n")

        def _section(title: str, div: str = SUB_DIV):
            log.write(f"\n{title}\n{div}\n")

        sorted_all_proc = S["processed_results_sorted"]
        sorted_ignored  = S["ignored_results_sorted"]
        sorted_failed   = S["failed_results_sorted"]
        complete_index  = S["complete_file_index_sorted"]

        log.write(f"{MAIN_DIV}\n")
        log.write(f"{TITLE_SYM}  WEBP CONVERSION REPORT\n")
        log.write(f"{MAIN_DIV}\n")

        _section(f"{SUMMARY_SYM}  Session Summary", MAIN_DIV)
        kv("Started",             fmt_ts24(S["start_ts"]))
        kv("Conversion Finished", fmt_ts24(S["conversion_finished_ts"]))
        log.write("\n")
        kv("Conversion Time",     fmt_clock(S["conversion_finished_ts"] - S["start_ts"]))
        log.write("\n")
        kv("Status",       "Aborted" if S["aborted"] else "Completed")
        if S.get("abort_reason"):
            kv("Abort Reason", S["abort_reason"])
        kv("Source",       str(S["source_dir"]))
        kv("Output",       str(S["out_dir"]))
        kv("Log",          str(log_path))
        kv("Quality",      f"q={S['quality']}  method={S['method']}")

        if S["aborted"] and S.get("abort_reason") == "User pressed Ctrl+C":
            _section("Cancellation", "────────────")
            req_ts = S.get("cancel_request_ts")
            kv("Requested", fmt_ts24(req_ts) if req_ts else "n/a")
            kv("Reason", S["abort_reason"])
            kv("Workers Active", S.get("workers_active_at_cancel", 0))
            kv("Completed", S["converted_count"])
            kv("Failed", S["failed_count"])
            kv("Ignored", S["ignored_count"])

        _section("Input Snapshot")
        kv("Entries",            S["total_entries"])
        kv("Directories",        S["total_dirs"])
        kv("Files (all)",        S["total_all_files"])
        kv("Artifacts excluded", S["total_artifacts"])
        kv("Attempted",          S["total_attempted"])
        kv("Ignored (pre-scan)", S["total_prescan_ignored"])
        log.write("\n")
        for reason_label, count in S["ignored_breakdown"].items():
            if count:
                log.write(f"  {count}  {reason_label}\n")

        _section("Encoder Preset")
        kv("Quality",     f"q={S['quality']}")
        kv("Method",      f"-m {S['method']}")
        kv("Metadata",    "all  (-metadata all)")
        kv("Mtime",       "preserved on output")
        kv("Base Command", f"cwebp -m {S['method']} -q {S['quality']} -metadata all")
        kv("Encoder Ver", S["encoder_version"])

        _section("Environment")
        kv("Python",      S["python_version"])
        kv("OS",          S["os_info"])
        kv("Parallel",    S["parallel"])
        kv("CPU Cores",   os.cpu_count() or 1)
        kv("Battery",     S["battery"])
        kv("Charging",    S["charging"])
        kv("Temperature", S["temperature"])
        kv("GPU",         S["gpu"])

        _section("Results Summary")
        kv("Converted",     S["converted_count"])
        kv("Failed",        S["failed_count"])
        kv("Ignored",       S["ignored_count"])
        kv("Input Total",   fmt_size_log(S["input_total"]))
        kv("Output Total",  fmt_size_log(S["output_total"]))
        kv("Saved",         f"{fmt_size_log(S['saved_total'])}  ({S['saved_pct']:.2f}%)")
        kv("Avg Ratio",     fmt_ratio(S["avg_ratio"]))
        kv("Overall Ratio", fmt_ratio(S["overall_ratio"]))
        kv("Avg Time/File", f"{fmt_num(S['avg_time_per_file'], 3)} s")
        kv("Quality Label", S["quality_label"])

        _section("Throughput", "──────────")
        data_tp = S["throughput"]
        data_tp_str = f"{data_tp:.2f} MB/s" if data_tp >= 1.0 else f"{data_tp * 1024.0:.2f} KB/s"
        log.write(f"Images : {S['img_throughput']:.2f} img/s\n")
        log.write(f"Data   : {data_tp_str}\n")

        _section(f"{QUALITY_SYM}  Quality")
        kv("Avg PSNR", (f"{fmt_num(S['avg_psnr'], 2)} dB"
                        f"  ({quality_rating(S['avg_psnr'])})"))
        kv("Avg BPP",  f"{fmt_num(S['avg_bpp'], 3)} bpp")

        log.write("\nPSNR\n")
        bp = S.get("best_psnr_item");  wp = S.get("worst_psnr_item")
        if bp: log.write(f"  Best  — {bp['name']} — {fmt_num(bp.get('psnr'),2)} dB\n")
        else:  log.write("  Best  — n/a\n")
        if wp: log.write(f"  Worst — {wp['name']} — {fmt_num(wp.get('psnr'),2)} dB\n")
        else:  log.write("  Worst — n/a\n")

        log.write("\nBPP\n")
        hb = S.get("highest_bpp_item"); lb = S.get("lowest_bpp_item")
        if hb: log.write(f"  Highest — {hb['name']} — {fmt_num(hb.get('bpp'),3)} bpp\n")
        else:  log.write("  Highest — n/a\n")
        if lb: log.write(f"  Lowest  — {lb['name']} — {fmt_num(lb.get('bpp'),3)} bpp\n")
        else:  log.write("  Lowest — n/a\n")

        log.write("\nDistribution\n")
        log.write(f"  45+    : {S['psnr_bins']['45+']}\n")
        log.write(f"  40–45  : {S['psnr_bins']['40-45']}\n")
        log.write(f"  35–40  : {S['psnr_bins']['35-40']}\n")
        log.write(f"  <35    : {S['psnr_bins']['<35']}\n")

        _section("Compression Leaders")

        log.write("Reduction\n")
        _leader("Best",  S.get("best_reduction"), lambda x: f"{x['name']} — {fmt_num(x.get('reduction'),2)}%")
        _leader("Worst", S.get("worst_reduction"), lambda x: f"{x['name']} — {fmt_num(x.get('reduction'),2)}%")

        log.write("\nSpace Saved\n")
        _leader("Most",  S.get("best_saver"), lambda x: f"{x['name']} — {fmt_size_log(x.get('saved',0))}")
        _leader("Least", S.get("worst_saver"), lambda x: f"{x['name']} — {fmt_size_log(x.get('saved',0))}")

        log.write("\nPerformance\n")
        _leader("Fastest", S.get("fastest"), lambda x: f"{x['name']} — {fmt_num(x.get('total_time'),3)} s")
        _leader("Slowest", S.get("slowest"), lambda x: f"{x['name']} — {fmt_num(x.get('total_time'),3)} s")
        log.write(f"  Average — {fmt_num(S['avg_time_per_file'],3)} s per image\n")

        log.write("\nFile Size\n")
        _leader("Largest Input",   S.get("largest_before"), lambda x: f"{x['name']} — {fmt_size_log(x.get('in_size',0))}")
        _leader("Smallest Input",  S.get("smallest_before"), lambda x: f"{x['name']} — {fmt_size_log(x.get('in_size',0))}")
        _leader("Largest Output",  S.get("largest_after"), lambda x: f"{x['name']} — {fmt_size_log(x.get('out_size',0))}")
        _leader("Smallest Output", S.get("smallest_after"), lambda x: f"{x['name']} — {fmt_size_log(x.get('out_size',0))}")

        _section(f"{WARN_SYM}  Warnings")
        kv("Larger Outputs", len(S["larger_output_items"]))
        if S["larger_output_items"]:
            for it in S["larger_output_items"]:
                log.write(f"  • {it['name']} — output larger than input\n")
        else:
            log.write("  None\n")

        _section("Notification Handling")
        kv("Mode",               "Asynchronous (fire-and-forget)")
        kv("Waited",             "No")
        kv("Delivery Status",    "Unknown")
        kv("Completion Logs",    "Not available")
        log.write("\nNotes\n")
        log.write("  Final notification and toast were launched asynchronously.\n")
        log.write("  The script did not wait for them to finish.\n")
        log.write("  Success/failure could not be determined or logged.\n")

        _section("Notification Errors")
        log.write("Progress Notifications\n")
        with _NOTIF_ERRORS_LOCK:
            ne_snap = list(_NOTIF_ERRORS)
        if ne_snap:
            for ne in ne_snap:
                log.write(f"  • {ne.get('label','unknown')}\n")
                if "returncode" in ne:
                    log.write(f"    return code : {ne['returncode']}\n")
                if ne.get("stderr"):
                    log.write(f"    stderr :\n")
                    for ln in ne["stderr"].splitlines():
                        log.write(f"      {ln}\n")
                if ne.get("exception"):
                    log.write(f"    exception   : {ne['exception']}\n")
        else:
            log.write("  None\n")
        
        log.write("\nFinal Notification\n")
        log.write("  Not available (asynchronous mode)\n")
        log.write("\n  Note: Final notification and toast error information is unavailable because processes were intentionally not awaited.\n")

        def file_section(title: str, items: list):
            _section(title)
            if items:
                for it in items:
                    log.write(f"{simple_index_line(it)}\n")
            else:
                log.write("  None\n")

        file_section("Ignored Files", sorted_ignored)
        file_section("Failed Files", sorted_failed)

        _section(f"{FILES_SYM}  File Details", MAIN_DIV)
        if sorted_all_proc:
            for report_idx, it in enumerate(sorted_all_proc, 1):
                write_file_block(log, it, len(sorted_all_proc), report_idx)
        else:
            log.write("\n  None\n")

        _section("Complete File Index", MAIN_DIV)
        if complete_index:
            for it in complete_index:
                log.write(f"{simple_index_line(it)}\n")
        else:
            log.write("  None\n")

        _section("Status Definitions")
        log.write("  Converted  —  Successfully encoded and saved\n")
        log.write("  Failed     —  Processing attempted but ended with an error\n")
        log.write("  Ignored    —  Not processed (unsupported format, empty, WebP, nested, or excluded)\n")

# ══════════════════════════════════════════════════════════
#  STARTUP
# ══════════════════════════════════════════════════════════

QUALITY, SOURCE_DIR = prompt_startup(CLI_QUALITY, CLI_SOURCE_DIR)
SOURCE_DIR_CHOSEN   = SOURCE_DIR

if not SOURCE_DIR.exists():
    print(f"Source folder not found: {SOURCE_DIR}")
    sys.exit(1)

START_TS    = time.time()
START_HUMAN = datetime.now().strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
RUN_TS      = datetime.now().strftime("%Y.%m.%d.%H.%M.%S")

OUT_DIR_NAME = f"webp_q{QUALITY}_m{DEFAULT_METHOD}_{RUN_TS}"
OUT_DIR      = ROOT_OUT_DIR / OUT_DIR_NAME
LOG_NAME     = f"mpvKt_images_to_webp_q{QUALITY}_m{DEFAULT_METHOD}_{RUN_TS}.txt"
LOG_PATH     = OUT_DIR / LOG_NAME

# ══════════════════════════════════════════════════════════
#  FILE SCANNING (Recursive, Scope Restricted & Cached Stat)
# ══════════════════════════════════════════════════════════

ALL_ENTRIES = []
try:
    for root, dirs, files in os.walk(SOURCE_DIR):
        for d in dirs:
            ALL_ENTRIES.append(Path(root) / d)
        for f in files:
            ALL_ENTRIES.append(Path(root) / f)
except Exception as e:
    print(f"Error scanning source folder directory {SOURCE_DIR}: {e}")
    sys.exit(1)

ENTRY_STATS = {}
VALID_ENTRIES = []

for p in ALL_ENTRIES:
    try:
        ENTRY_STATS[p] = p.stat()
        VALID_ENTRIES.append(p)
    except (FileNotFoundError, PermissionError, OSError):
        continue

DIR_ENTRIES    = [p for p in VALID_ENTRIES if stat_mod.S_ISDIR(ENTRY_STATS[p].st_mode)]
FILE_ENTRIES   = [p for p in VALID_ENTRIES if stat_mod.S_ISREG(ENTRY_STATS[p].st_mode)]
ARTIFACT_FILES = [p for p in FILE_ENTRIES if is_artifact_file(p, LOG_NAME)]
NON_ARTIFACT   = [p for p in FILE_ENTRIES if p not in set(ARTIFACT_FILES)]

ATTEMPTED_FILES        = []
PRESCAN_IGNORED        = []
prescan_ignored_results = []

_ignored_breakdown = {
    "Unsupported format": 0,
    "Already WebP":       0,
    "Empty file":         0,
    "Directory":          0,
    "Excluded artifact":  0,
    "Nested supported image": 0,
    "Nested unsupported file": 0,
}

def _make_prescan_ignored_item(p: Path, size: int, mtime: float, reason: str) -> dict:
    mts = datetime.fromtimestamp(mtime).strftime("%Y-%m-%d %H:%M:%S")
    item = {
        "status":   "ignored",
        "decision": "ignored",
        "name":     p.name,
        "path":     str(p),
        "in_size":  size,
        "mtime_ts": mtime,
        "modified": mts,
        "reason":   reason,
    }
    item["index_line"] = (
        f"  {item['path']}"
        f"  —  {fmt_size_log(size)}"
        f"  —  {mts}"
        f"  —  Ignored"
        f"  —  {trunc(reason, 90)}"
    )
    return item

for _dp in DIR_ENTRIES:
    _ignored_breakdown["Directory"] += 1
    _mtime = ENTRY_STATS[_dp].st_mtime
    _dp_size = sum(ENTRY_STATS[f].st_size for f in FILE_ENTRIES if f.is_relative_to(_dp))
    PRESCAN_IGNORED.append(_dp)
    prescan_ignored_results.append(_make_prescan_ignored_item(_dp, _dp_size, _mtime, "Directory"))

for _ap in ARTIFACT_FILES:
    _ignored_breakdown["Excluded artifact"] += 1
    _sz    = ENTRY_STATS[_ap].st_size
    _mtime = ENTRY_STATS[_ap].st_mtime
    PRESCAN_IGNORED.append(_ap)
    prescan_ignored_results.append(_make_prescan_ignored_item(_ap, _sz, _mtime, "Excluded artifact"))

for _p in NON_ARTIFACT:
    _sz    = ENTRY_STATS[_p].st_size
    _suf   = _p.suffix.lower()
    _mtime = ENTRY_STATS[_p].st_mtime

    is_direct = (_p.parent == SOURCE_DIR)

    if not is_direct:
        if _suf in VALID_EXTS:
            _reason = "Nested supported image"
            _ignored_breakdown["Nested supported image"] += 1
        else:
            _reason = "Nested unsupported file"
            _ignored_breakdown["Nested unsupported file"] += 1
    elif _sz == 0:
        _reason = "Empty file"
        _ignored_breakdown["Empty file"] += 1
    elif _suf == ".webp":
        _reason = "Already WebP"
        _ignored_breakdown["Already WebP"] += 1
    elif _suf not in VALID_EXTS:
        _reason = "Unsupported format"
        _ignored_breakdown["Unsupported format"] += 1
    else:
        ATTEMPTED_FILES.append(_p)
        continue

    PRESCAN_IGNORED.append(_p)
    prescan_ignored_results.append(_make_prescan_ignored_item(_p, _sz, _mtime, _reason))

def _sort_key(x):
    return (-x.get("mtime_ts", 0.0), x.get("name", "").lower())

# Sort pre-scan ignored results BEFORE conversion starts
prescan_ignored_results.sort(key=_sort_key)

# ATTEMPTED_FILES is sorted upfront matching _sort_key
ATTEMPTED_FILES = sorted(
    ATTEMPTED_FILES,
    key=lambda p: (-ENTRY_STATS[p].st_mtime, p.name.lower())
)

_stem_counts: dict = {}
for _sf in ATTEMPTED_FILES:
    k = _sf.stem.lower()
    _stem_counts[k] = _stem_counts.get(k, 0) + 1
_STEM_COLLISION_SET: set = {k for k, v in _stem_counts.items() if v > 1}
del _stem_counts

TOTAL_ENTRIES         = len(ALL_ENTRIES)
TOTAL_DIRS            = len(DIR_ENTRIES)
TOTAL_ALL_FILES       = len(FILE_ENTRIES)
TOTAL_ARTIFACTS       = len(ARTIFACT_FILES)
TOTAL_PRESCAN_IGNORED = len(PRESCAN_IGNORED)
TOTAL_ATTEMPTED       = len(ATTEMPTED_FILES)

if TOTAL_ATTEMPTED == 0:
    print(f"No supported image files directly located to convert in: {SOURCE_DIR}")
    print(f"  Total Tree Files : {TOTAL_ALL_FILES}")
    print(f"  Ignored / Nested : {TOTAL_PRESCAN_IGNORED}")
    print(f"  Directories      : {TOTAL_DIRS}")
    sys.exit(0)

try:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
except (PermissionError, OSError) as e:
    print(f"Error creating output directory {OUT_DIR}: {e}")
    sys.exit(1)

encoder_version_out = capture_text(["cwebp", "-version"], timeout=10)[1].strip()
encoder_version     = (encoder_version_out.splitlines()[0]
                       if encoder_version_out else "unknown")
python_version      = sys.version.split()[0]
os_info             = platform.platform()

_init_worker_slots()

def _sigint_handler(sig, frame):
    global CANCEL_REQUEST_TS, WORKERS_ACTIVE_AT_CANCEL
    if CANCEL_REQUEST_TS is None:
        CANCEL_REQUEST_TS = time.time()
        try:
            WORKERS_ACTIVE_AT_CANCEL = sum(1 for s in _worker_slots if s.get("state") != "idle")
        except Exception:
            WORKERS_ACTIVE_AT_CANCEL = 0

    ABORT_EVENT.set()
    _set_abort_reason("User pressed Ctrl+C" if sig == signal.SIGINT else f"Process killed by signal {sig}")
    DASHBOARD_STOP.set()
    _kill_all_procs()

signal.signal(signal.SIGINT, _sigint_handler)
signal.signal(signal.SIGTERM, _sigint_handler)

quality_preset = f"q{QUALITY} m{DEFAULT_METHOD}"
print()
print("Session")
print("───────")
print_field("Started", START_HUMAN)
print_field("Source", SOURCE_DIR)
print_field("Output", OUT_DIR)
print_field("Quality", quality_preset)
print_field("Workers", PARALLEL)
print()

dashboard_thread = threading.Thread(
    target=_dashboard_loop, args=(START_TS, TOTAL_ATTEMPTED),
    daemon=True, name="dashboard")
notif_thread = threading.Thread(
    target=_notif_loop, args=(START_TS, TOTAL_ATTEMPTED),
    daemon=True, name="notif-loop")

dashboard_thread.start()
notif_thread.start()

# ══════════════════════════════════════════════════════════
#  IMAGE PIPELINE WORK EXECUTION & REAL-TIME STATS ACCUMULATION
# ══════════════════════════════════════════════════════════

stats_acc = {
    "input_total": 0,
    "output_total": 0,
    "sum_ratio": 0.0,
    "sum_psnr": 0.0,
    "count_psnr": 0,
    "sum_bpp": 0.0,
    "count_bpp": 0,
    "sum_total_time": 0.0,
    "best_psnr_item": None,
    "worst_psnr_item": None,
    "highest_bpp_item": None,
    "lowest_bpp_item": None,
    "best_reduction": None,
    "worst_reduction": None,
    "best_saver": None,
    "worst_saver": None,
    "fastest": None,
    "slowest": None,
    "largest_before": None,
    "smallest_before": None,
    "largest_after": None,
    "smallest_after": None,
    "psnr_bins": {"45+": 0, "40-45": 0, "35-40": 0, "<35": 0},
    "larger_output_items": [],
}

def _update_stats_acc(x: dict):
    stats_acc["sum_total_time"] += (x.get("total_time") or 0.0)

    sts = x.get("status")
    if sts == "converted":
        in_s = x.get("in_size", 0) or 0
        out_s = x.get("out_size", 0) or 0
        stats_acc["input_total"] += in_s
        stats_acc["output_total"] += out_s

        r = x.get("ratio")
        if r is not None:
            stats_acc["sum_ratio"] += r

        p = x.get("psnr")
        if p is not None:
            stats_acc["sum_psnr"] += p
            stats_acc["count_psnr"] += 1
            if   p >= 45: stats_acc["psnr_bins"]["45+"]   += 1
            elif p >= 40: stats_acc["psnr_bins"]["40-45"] += 1
            elif p >= 35: stats_acc["psnr_bins"]["35-40"] += 1
            else:         stats_acc["psnr_bins"]["<35"]   += 1

            if stats_acc["best_psnr_item"] is None or p > stats_acc["best_psnr_item"].get("psnr", float('-inf')):
                stats_acc["best_psnr_item"] = x
            if stats_acc["worst_psnr_item"] is None or p < stats_acc["worst_psnr_item"].get("psnr", float('inf')):
                stats_acc["worst_psnr_item"] = x

        b = x.get("bpp")
        if b is not None:
            stats_acc["sum_bpp"] += b
            stats_acc["count_bpp"] += 1
            if stats_acc["highest_bpp_item"] is None or b > stats_acc["highest_bpp_item"].get("bpp", float('-inf')):
                stats_acc["highest_bpp_item"] = x
            if stats_acc["lowest_bpp_item"] is None or b < stats_acc["lowest_bpp_item"].get("bpp", float('inf')):
                stats_acc["lowest_bpp_item"] = x

        red = x.get("reduction")
        if red is not None:
            if stats_acc["best_reduction"] is None or red > stats_acc["best_reduction"].get("reduction", float('-inf')):
                stats_acc["best_reduction"] = x
            if stats_acc["worst_reduction"] is None or red < stats_acc["worst_reduction"].get("reduction", float('inf')):
                stats_acc["worst_reduction"] = x

        sv = x.get("saved")
        if sv is not None:
            if stats_acc["best_saver"] is None or sv > stats_acc["best_saver"].get("saved", float('-inf')):
                stats_acc["best_saver"] = x
            if stats_acc["worst_saver"] is None or sv < stats_acc["worst_saver"].get("saved", float('inf')):
                stats_acc["worst_saver"] = x

        tot_t = x.get("total_time")
        if tot_t is not None:
            if stats_acc["fastest"] is None or tot_t < stats_acc["fastest"].get("total_time", float('inf')):
                stats_acc["fastest"] = x
            if stats_acc["slowest"] is None or tot_t > stats_acc["slowest"].get("total_time", float('inf')):
                stats_acc["slowest"] = x

        if in_s > 0:
            if stats_acc["largest_before"] is None or in_s > stats_acc["largest_before"].get("in_size", float('-inf')):
                stats_acc["largest_before"] = x
            if stats_acc["smallest_before"] is None or in_s < stats_acc["smallest_before"].get("in_size", float('inf')):
                stats_acc["smallest_before"] = x

        if out_s > 0:
            if stats_acc["largest_after"] is None or out_s > stats_acc["largest_after"].get("out_size", float('-inf')):
                stats_acc["largest_after"] = x
            if stats_acc["smallest_after"] is None or out_s < stats_acc["smallest_after"].get("out_size", float('inf')):
                stats_acc["smallest_after"] = x

        if x.get("larger_output"):
            stats_acc["larger_output_items"].append(x)

def _make_fallback_result(src: Path, index: int, reason: str, traceback_text: str = "") -> dict:
    now_ts = time.time()
    res = {
        "status": "failed", "decision": "leave", "index": index,
        "name": src.name if src else "unknown", "path": str(src) if src else "n/a", "format": "n/a",
        "resolution": "n/a", "in_size": 0, "modified": "n/a",
        "mtime_ts": 0.0, "worker_slot": None, "worker_label": "n/a",
        "thread_name": "n/a", "thread_id": None, "native_thread_id": None,
        "started_ts": now_ts, "encode_start_ts": now_ts,
        "encode_end_ts": now_ts, "finished_ts": now_ts,
        "pre_time": 0.0, "encode_time": 0.0,
        "post_time": 0.0, "total_time": 0.0,
        "return_code": None,
        "reason": reason, "traceback_text": traceback_text,
        "cmd": "n/a",
    }
    path_str = res["path"] or res["name"]
    res["index_line"] = f"  {path_str}  —  {fmt_size_log(0)}  —  n/a  —  Failed  —  {trunc(reason, 90)}"
    res["report_block_body"] = _build_report_block_body(res)
    return res

processed_results_list = [None] * len(ATTEMPTED_FILES)
executor = ThreadPoolExecutor(max_workers=PARALLEL)

try:
    _job_mapping = {
        executor.submit(classify_and_process, src, i + 1): (i, src)
        for i, src in enumerate(ATTEMPTED_FILES)
    }

    _cancel_issued = False
    for future in as_completed(_job_mapping):
        if ABORT_EVENT.is_set() and not _cancel_issued:
            for f in _job_mapping:
                f.cancel()
            _cancel_issued = True
            
        idx, src = _job_mapping[future]
        try:
            result = future.result()
            processed_results_list[idx] = result
            if result["status"] == "converted":
                _conv_count += 1
            elif result["status"] == "failed":
                _fail_count += 1
            elif result["status"] == "ignored":
                _ign_count += 1
            else:
                _fail_count += 1
            _update_stats_acc(result)
            _progress_done += 1

        except CancelledError:
            fb = _make_fallback_result(src, idx + 1, "Cancelled before starting")
            processed_results_list[idx] = fb
            _fail_count += 1
            _update_stats_acc(fb)
            _progress_done += 1
                
        except KeyboardInterrupt:
            pass
        except Exception:
            err = traceback.format_exc()
            _set_abort_reason("Unexpected worker exception")
            fb = _make_fallback_result(src, idx + 1, "unexpected script error", err)
            processed_results_list[idx] = fb
            _fail_count += 1
            _update_stats_acc(fb)
            _progress_done += 1

finally:
    ABORT_EVENT.set()
    if sys.version_info >= (3, 9):
        executor.shutdown(wait=True, cancel_futures=True)
    else:
        executor.shutdown(wait=True)

# ══════════════════════════════════════════════════════════
#  FINALISATION & HIGH-RESOLUTION TIMING INSTRUMENTATION
# ══════════════════════════════════════════════════════════

CONVERSION_FINISHED_TS = time.time()
t_post_start = time.perf_counter()

final_elapsed = CONVERSION_FINISHED_TS - START_TS
aborted       = bool(_get_abort_reason())

DASHBOARD_STOP.set()
NOTIF_STOP.set()

t0 = time.perf_counter()
dashboard_thread.join(timeout=2.0)
t_dash_join = time.perf_counter() - t0

t0 = time.perf_counter()
notif_thread.join(timeout=2.0)
t_notif_join = time.perf_counter() - t0

_render_dashboard(START_TS, TOTAL_ATTEMPTED, is_final=True)

# Ensure background env info gathering thread is complete
env_thread.join(timeout=0.1)

# ── 1. Statistics Generation (O(1) Scalar Math) ───────────
t0 = time.perf_counter()

converted_count = _conv_count
failed_count    = _fail_count
ignored_count   = _ign_count + TOTAL_PRESCAN_IGNORED

input_total  = stats_acc["input_total"]
output_total = stats_acc["output_total"]
saved_total  = input_total - output_total
saved_pct    = (saved_total / input_total * 100.0) if input_total else 0.0

avg_ratio     = (stats_acc["sum_ratio"] / converted_count) if converted_count else None
overall_ratio = (input_total / output_total) if output_total else None

total_processed_count = _conv_count + _fail_count + _ign_count
avg_time_per_file     = (stats_acc["sum_total_time"] / total_processed_count) if total_processed_count else None

throughput     = (input_total / 1_048_576 / final_elapsed
                  if final_elapsed > 0 and input_total else 0.0)
img_throughput = (total_processed_count / final_elapsed
                  if final_elapsed > 0 else 0.0)

avg_psnr      = (stats_acc["sum_psnr"] / stats_acc["count_psnr"]) if stats_acc["count_psnr"] else None
avg_bpp       = (stats_acc["sum_bpp"]  / stats_acc["count_bpp"])  if stats_acc["count_bpp"]  else None
quality_label = quality_rating(avg_psnr)

battery     = _env_data["battery"]
charging    = _env_data["charging"]
temperature = _env_data["temperature"]
gpu         = _env_data["gpu"]

t_stats = time.perf_counter() - t0

# ── 2. Sorting (Linear Merges of Pre-sorted Lists) ─────────
t0 = time.perf_counter()

processed_results_sorted = [x for x in processed_results_list if x is not None]
failed_results_sorted    = [x for x in processed_results_sorted if x["status"] == "failed"]
ignored_pipeline_sorted  = [x for x in processed_results_sorted if x["status"] == "ignored"]
converted_results        = [x for x in processed_results_sorted if x["status"] == "converted"]

ignored_results_sorted     = list(heapq.merge(prescan_ignored_results, ignored_pipeline_sorted, key=_sort_key))
complete_file_index_sorted = list(heapq.merge(processed_results_sorted, prescan_ignored_results, key=_sort_key))

t_sort = time.perf_counter() - t0

# ── 3. Write Report ───────────────────────────────────────

stats = {
    "start_ts": START_TS, "conversion_finished_ts": CONVERSION_FINISHED_TS,
    "elapsed": final_elapsed,
    "cancel_request_ts": CANCEL_REQUEST_TS,
    "workers_active_at_cancel": WORKERS_ACTIVE_AT_CANCEL,
    "aborted": aborted, "abort_reason": _get_abort_reason(),
    "source_dir": SOURCE_DIR, "out_dir": OUT_DIR,
    "quality": QUALITY, "method": DEFAULT_METHOD,
    "encoder_version": encoder_version,
    "python_version": python_version, "os_info": os_info,
    "parallel": PARALLEL,
    "battery": battery, "charging": charging,
    "temperature": temperature, "gpu": gpu,
    "total_entries":         TOTAL_ENTRIES,
    "total_dirs":            TOTAL_DIRS,
    "total_all_files":       TOTAL_ALL_FILES,
    "total_artifacts":       TOTAL_ARTIFACTS,
    "total_prescan_ignored": TOTAL_PRESCAN_IGNORED,
    "total_attempted":       TOTAL_ATTEMPTED,
    "ignored_breakdown":     _ignored_breakdown,
    "prescan_ignored_results": prescan_ignored_results,
    "converted_count": converted_count,
    "failed_count":    failed_count,
    "ignored_count":   ignored_count,
    "input_total": input_total, "output_total": output_total,
    "saved_total": saved_total, "saved_pct": saved_pct,
    "avg_ratio": avg_ratio, "overall_ratio": overall_ratio,
    "avg_time_per_file": avg_time_per_file, "throughput": throughput,
    "img_throughput": img_throughput,
    "avg_psnr": avg_psnr, "avg_bpp": avg_bpp,
    "quality_label": quality_label, "psnr_bins": stats_acc["psnr_bins"],
    "best_psnr_item": stats_acc["best_psnr_item"], "worst_psnr_item": stats_acc["worst_psnr_item"],
    "highest_bpp_item": stats_acc["highest_bpp_item"], "lowest_bpp_item": stats_acc["lowest_bpp_item"],
    "best_reduction": stats_acc["best_reduction"], "worst_reduction": stats_acc["worst_reduction"],
    "best_saver": stats_acc["best_saver"], "worst_saver": stats_acc["worst_saver"],
    "fastest": stats_acc["fastest"], "slowest": stats_acc["slowest"],
    "largest_before": stats_acc["largest_before"], "smallest_before": stats_acc["smallest_before"],
    "largest_after":  stats_acc["largest_after"],  "smallest_after":  stats_acc["smallest_after"],
    "larger_output_items": stats_acc["larger_output_items"],
    "converted_results": converted_results,
    "failed_results":    failed_results_sorted,
    "ignored_results":   ignored_pipeline_sorted,
    "processed_results": processed_results_sorted,
    "processed_results_sorted": processed_results_sorted,
    "failed_results_sorted":    failed_results_sorted,
    "ignored_results_sorted":   ignored_results_sorted,
    "complete_file_index_sorted": complete_file_index_sorted,
}

t0 = time.perf_counter()

report_written  = False
report_exc      = ""
actual_log_path = LOG_PATH

for _attempt in [LOG_PATH, Path.cwd() / LOG_NAME, Path.home() / LOG_NAME]:
    try:
        write_report(_attempt, stats=stats)
        actual_log_path = _attempt
        report_written  = True
        break
    except Exception:
        report_exc = traceback.format_exc()

if not report_written:
    for _ep in [Path.cwd()  / LOG_NAME.replace(".txt", "_EMERGENCY.txt"),
                Path.home() / LOG_NAME.replace(".txt", "_EMERGENCY.txt")]:
        try:
            with open(_ep, "w", encoding="utf-8") as _ef:
                _ef.write("EMERGENCY REPORT — normal report write failed\n\n")
                _ef.write(f"Started    : {START_HUMAN}\n")
                _ef.write(f"Source     : {SOURCE_DIR}\n")
                _ef.write(f"Output     : {OUT_DIR}\n")
                _ef.write(f"Quality    : q={QUALITY}  method={DEFAULT_METHOD}\n")
                _ef.write(f"Status     : {'Aborted' if aborted else 'Completed'}\n")
                _ef.write(f"Abort      : {_get_abort_reason()}\n")
                _ef.write(f"Attempted  : {TOTAL_ATTEMPTED}\n")
                _ef.write(f"Converted  : {converted_count}\n")
                _ef.write(f"Failed     : {failed_count}\n")
                _ef.write(f"Ignored    : {ignored_count}\n")
                _ef.write(f"\nReport write failure:\n{report_exc}\n")
                _ef.flush()
            actual_log_path = _ep
            report_written  = True
            break
        except Exception:
            pass

t_rep = time.perf_counter() - t0

# ── 4. Final Notifications (Asynchronous Fire-and-Forget Launch) ──

def send_final_notifs_async(final_log_path: str):
    _eth = int(final_elapsed) // 3600
    _etm = (int(final_elapsed) % 3600) // 60
    _ets = int(final_elapsed) % 60
    if _eth > 0:
        _elapsed_s = f"{_eth:02}:{_etm:02}:{_ets:02}"
    else:
        _elapsed_s = f"{_etm:02}:{_ets:02}"

    _conv, _fail, _ign_pipeline = _count_by_status()
    total_ign = _ign_pipeline + TOTAL_PRESCAN_IGNORED

    status_word = "Completed"
    if aborted and _get_abort_reason() == "User pressed Ctrl+C":
        status_word = "Aborted"
    elif aborted or _get_abort_reason():
        status_word = "Failed"

    line1 = f"{status_word} • C{_conv} F{_fail} I{total_ign} • {_elapsed_s}"
    lines = [line1]

    if _conv > 0 and avg_psnr is not None and avg_bpp is not None:
        lines.append(f"PSNR {avg_psnr:.2f} dB • BPP {avg_bpp:.3f}")

    lines.append(f"Saved {fmt_size_term(saved_total)} ({saved_pct:.1f}%)")
    lines.append(f"Log: {final_log_path}")

    content = "\n".join(lines)

    t_n0 = time.perf_counter()
    send_notification_async(NOTIFICATION_ID, "WebP Conversion", content, ongoing=False)
    t_notif_launch = time.perf_counter() - t_n0

    t_t0 = time.perf_counter()
    if status_word == "Aborted":
        send_toast_async("Conversion aborted.")
    elif status_word == "Failed":
        send_toast_async("Conversion failed.")
    else:
        send_toast_async(f"Completed • {_elapsed_s}")
    t_toast_launch = time.perf_counter() - t_t0

    return t_notif_launch, t_toast_launch

t_notif_launch, t_toast_launch = send_final_notifs_async(str(actual_log_path))

# ── 5. Append Finalisation Timing ─────────────────────────

t_total_cur = time.perf_counter() - t_post_start
t_other = max(0.0, t_total_cur - (t_dash_join + t_notif_join + t_stats + t_sort + t_rep + t_notif_launch + t_toast_launch))

if report_written:
    try:
        log_finished_ts = time.time()
        total_rt_clock = fmt_clock(log_finished_ts - START_TS)
        
        def kv_app(lbl, val, f):
            f.write(f"{lbl:<19}: {val}\n")
            
        with open(actual_log_path, "a", encoding="utf-8") as f:
            f.write(f"\n\n{MAIN_DIV}\n")
            f.write(f"{TITLE_SYM}  FINALISATION TIMING\n")
            f.write(f"{MAIN_DIV}\n")
            kv_app("Log Written", fmt_ts24(log_finished_ts), f)
            kv_app("Total Runtime", total_rt_clock, f)
            f.write("\n")
            kv_app("Dashboard Shutdown", f"{t_dash_join:.3f} s", f)
            kv_app("Notif Thread Join", f"{t_notif_join:.3f} s", f)
            kv_app("Statistics Gen", f"{t_stats:.3f} s", f)
            kv_app("Sorting Results", f"{t_sort:.3f} s", f)
            kv_app("Report Writing", f"{t_rep:.3f} s", f)
            kv_app("Final Notif Launch", f"{t_notif_launch:.3f} s", f)
            kv_app("Final Toast Launch", f"{t_toast_launch:.3f} s", f)
            kv_app("Other Overhead", f"{t_other:.3f} s", f)
            kv_app("Total Finalisation", f"{t_total_cur:.3f} s", f)
    except Exception:
        pass

# ══════════════════════════════════════════════════════════
#  TERMINAL SUMMARY
# ══════════════════════════════════════════════════════════

heading_text = "Aborted" if aborted else "Completed"
div_text     = "─" * len(heading_text)
print()
print(heading_text)
print(div_text)

if aborted and _get_abort_reason():
    print_field("Reason", _get_abort_reason())

print_field("Duration", fmt_clock(final_elapsed))
print_field("Attempted", TOTAL_ATTEMPTED)
print_field("Converted", converted_count)
print_field("Failed", failed_count)
print_field("Ignored", ignored_count)

psnr_str = f"{fmt_num(avg_psnr, 2)} dB ({quality_label})" if avg_psnr is not None else "n/a"
bpp_str  = f"{fmt_num(avg_bpp, 3)} bpp" if avg_bpp is not None else "n/a"
print_field("Average PSNR", psnr_str)
print_field("Average BPP", bpp_str)

saved_str = f"{fmt_size_term(saved_total)} ({saved_pct:.1f}%)"
print_field("Saved", saved_str)
print_field("Throughput", f"{img_throughput:.2f} img/s")

if report_written:
    print_field("Log", actual_log_path)
else:
    print_field("Log", "Log could not be written to any location.")
print()

# ══════════════════════════════════════════════════════════
#  OPTIONAL CLEANUP
# ══════════════════════════════════════════════════════════

_DELETE_TARGET = SOURCE_DIR_CHOSEN

def _rmtree_handler(func, path, exc_info):
    try:
        os.chmod(path, stat_mod.S_IWUSR | stat_mod.S_IRUSR | stat_mod.S_IXUSR)
        func(path)
    except Exception:
        raise exc_info[1].with_traceback(exc_info[2])

try:
    if (not SKIP_DELETE_PROMPT) and (processed_results_sorted or prescan_ignored_results):
        print("Delete Source Folder?\n")
        print("The following directory will be permanently deleted.\n")
        print(f"    {_DELETE_TARGET}\n")
        print("Type YES to permanently delete.")
        print("Anything else cancels.")
        sys.stdout.write("> ")
        sys.stdout.flush()
        _confirm = input().strip()
        if _confirm == "YES":
            _resolved        = _DELETE_TARGET.resolve()
            _resolved_parent = _resolved.parent.resolve()
            
            _safe = (
                _resolved != _resolved_parent
                and _resolved not in DELETE_DENY_PATHS
                and not os.path.ismount(_resolved)
                and _resolved.is_dir()
            )
            
            if _safe:
                shutil.rmtree(_resolved, onerror=_rmtree_handler)
                print("Source folder deleted.")
            else:
                print("Deletion refused: target failed safety checks.")
        else:
            print("Deletion cancelled.")
except KeyboardInterrupt:
    print("\nDeletion cancelled.")
except Exception:
    print("Deletion cancelled due to error.")