import argparse
import ctypes
from ctypes import wintypes
import json
import msvcrt
import os
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse
import webbrowser

TH32CS_SNAPPROCESS = 0x00000002
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
PROCESS_VM_READ = 0x0010
AF_INET = 2
TCP_TABLE_OWNER_PID_LISTENER = 3
MIB_TCP_STATE_LISTEN = 2
FILETIME_EPOCH_DIFF = 11644473600.0
DEFAULT_LOCAL_SLOTS = 8
CANDIDATE_NAMES = {
    "lune.exe",
    "python.exe",
    "pythonw.exe",
    "server.exe",
    "ffmpeg.exe",
}

IS_64BIT = ctypes.sizeof(ctypes.c_void_p) == 8


class PROCESSENTRY32W(ctypes.Structure):
    _fields_ = [
        ("dwSize", wintypes.DWORD),
        ("cntUsage", wintypes.DWORD),
        ("th32ProcessID", wintypes.DWORD),
        ("th32DefaultHeapID", ctypes.c_void_p),
        ("th32ModuleID", wintypes.DWORD),
        ("cntThreads", wintypes.DWORD),
        ("th32ParentProcessID", wintypes.DWORD),
        ("pcPriClassBase", wintypes.LONG),
        ("dwFlags", wintypes.DWORD),
        ("szExeFile", wintypes.WCHAR * 260),
    ]


class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
    _fields_ = [
        ("cb", wintypes.DWORD),
        ("PageFaultCount", wintypes.DWORD),
        ("PeakWorkingSetSize", ctypes.c_size_t),
        ("WorkingSetSize", ctypes.c_size_t),
        ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
        ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
        ("PagefileUsage", ctypes.c_size_t),
        ("PeakPagefileUsage", ctypes.c_size_t),
    ]


class PROCESS_BASIC_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("Reserved1", ctypes.c_void_p),
        ("PebBaseAddress", ctypes.c_void_p),
        ("Reserved2_0", ctypes.c_void_p),
        ("Reserved2_1", ctypes.c_void_p),
        ("UniqueProcessId", ctypes.c_void_p),
        ("Reserved3", ctypes.c_void_p),
    ]


class UNICODE_STRING(ctypes.Structure):
    _fields_ = [
        ("Length", wintypes.USHORT),
        ("MaximumLength", wintypes.USHORT),
        ("Buffer", ctypes.c_void_p),
    ]


class FILETIME(ctypes.Structure):
    _fields_ = [
        ("dwLowDateTime", wintypes.DWORD),
        ("dwHighDateTime", wintypes.DWORD),
    ]


class MIB_TCPROW_OWNER_PID(ctypes.Structure):
    _fields_ = [
        ("dwState", wintypes.DWORD),
        ("dwLocalAddr", wintypes.DWORD),
        ("dwLocalPort", wintypes.DWORD),
        ("dwRemoteAddr", wintypes.DWORD),
        ("dwRemotePort", wintypes.DWORD),
        ("dwOwningPid", wintypes.DWORD),
    ]


if os.name == "nt":
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    ntdll = ctypes.WinDLL("ntdll", use_last_error=True)
    psapi = ctypes.WinDLL("psapi", use_last_error=True)
    iphlpapi = ctypes.WinDLL("iphlpapi", use_last_error=True)

    kernel32.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
    kernel32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    kernel32.Process32FirstW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
    kernel32.Process32FirstW.restype = wintypes.BOOL
    kernel32.Process32NextW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
    kernel32.Process32NextW.restype = wintypes.BOOL
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL
    kernel32.ReadProcessMemory.argtypes = [
        wintypes.HANDLE,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    kernel32.ReadProcessMemory.restype = wintypes.BOOL
    kernel32.GetProcessTimes.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(FILETIME),
        ctypes.POINTER(FILETIME),
        ctypes.POINTER(FILETIME),
        ctypes.POINTER(FILETIME),
    ]
    kernel32.GetProcessTimes.restype = wintypes.BOOL
    psapi.GetProcessMemoryInfo.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(PROCESS_MEMORY_COUNTERS),
        wintypes.DWORD,
    ]
    psapi.GetProcessMemoryInfo.restype = wintypes.BOOL
    ntdll.NtQueryInformationProcess.argtypes = [
        wintypes.HANDLE,
        wintypes.ULONG,
        ctypes.c_void_p,
        wintypes.ULONG,
        ctypes.POINTER(wintypes.ULONG),
    ]
    ntdll.NtQueryInformationProcess.restype = wintypes.LONG
    iphlpapi.GetExtendedTcpTable.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.BOOL,
        wintypes.ULONG,
        wintypes.ULONG,
        wintypes.ULONG,
    ]
    iphlpapi.GetExtendedTcpTable.restype = wintypes.DWORD


def pool_home() -> Path:
    override = os.environ.get("RBXSIM_POOL_HOME")
    if override:
        return Path(override)
    base = os.environ.get("LOCALAPPDATA") or str(Path.home() / ".local")
    return Path(base) / "rbxsim-pool"


def load_vm_config() -> dict | None:
    p = pool_home() / "vm.json"
    if not p.is_file():
        return None
    try:
        raw = json.loads(p.read_text(encoding="utf-8"))
        return {
            "enabled": bool(raw.get("enabled")),
            "name": raw.get("name"),
            "machineType": raw.get("machine_type"),
            "zone": raw.get("zone"),
            "provisioning": raw.get("provisioning"),
            "host": raw.get("host"),
            "localSlots": raw.get("local_slots"),
            "vmSlots": raw.get("vm_slots"),
            "hourlyUsdEst": raw.get("hourly_usd_est"),
            "idleShutdownMins": raw.get("idle_shutdown_mins"),
        }
    except Exception:
        return None


def local_slot_limit(vm_cfg: dict | None) -> int:
    raw = os.environ.get("RBXSIM_LOCAL_SLOTS") or os.environ.get("RBXSIM_CPU_SLOTS")
    if raw is not None:
        try:
            v = int(raw)
            if v >= 1:
                return v
        except ValueError:
            pass
    if vm_cfg and isinstance(vm_cfg.get("localSlots"), int) and vm_cfg["localSlots"] >= 1:
        return vm_cfg["localSlots"]
    return DEFAULT_LOCAL_SLOTS


def inspect_slots(limit: int) -> list[dict]:
    sdir = pool_home() / "slots"
    out = []
    for idx in range(limit):
        lock_path = sdir / f"slot-{idx}.lock"
        meta_path = sdir / f"slot-{idx}.meta.json"
        busy = False
        if lock_path.exists():
            fd = -1
            try:
                fd = os.open(str(lock_path), os.O_RDWR)
                os.lseek(fd, 0, os.SEEK_SET)
                msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
                msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
                busy = False
            except OSError:
                busy = True
            finally:
                if fd >= 0:
                    try:
                        os.close(fd)
                    except OSError:
                        pass
        meta = None
        if busy and meta_path.is_file():
            try:
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
            except Exception:
                meta = None
        out.append({"slot": idx, "busy": busy, "meta": meta})
    return out


def read_recent_events(limit: int = 80) -> list[dict]:
    ep = pool_home() / "events.jsonl"
    if not ep.is_file():
        return []
    try:
        with ep.open("rb") as fh:
            fh.seek(0, os.SEEK_END)
            size = fh.tell()
            chunk_size = min(size, 65536)
            fh.seek(max(0, size - chunk_size))
            data = fh.read().decode("utf-8", errors="replace")
        lines = data.splitlines()
        if size > chunk_size and lines:
            lines = lines[1:]
        events = []
        for ln in lines[-limit:]:
            ln = ln.strip()
            if not ln:
                continue
            try:
                events.append(json.loads(ln))
            except Exception:
                pass
        events.reverse()
        return events
    except Exception:
        return []


def _filetime_to_int(ft: FILETIME) -> int:
    return (ft.dwHighDateTime << 32) | ft.dwLowDateTime


def _read_remote_unicode(handle: int, struct_addr: int) -> str:
    us = UNICODE_STRING()
    read = ctypes.c_size_t(0)
    if not kernel32.ReadProcessMemory(
        handle,
        ctypes.c_void_p(struct_addr),
        ctypes.byref(us),
        ctypes.sizeof(us),
        ctypes.byref(read),
    ):
        return ""
    if not us.Buffer or us.Length == 0 or us.Length > 32768:
        return ""
    buf = ctypes.create_string_buffer(us.Length)
    if not kernel32.ReadProcessMemory(
        handle,
        ctypes.c_void_p(us.Buffer),
        buf,
        us.Length,
        ctypes.byref(read),
    ):
        return ""
    return buf.raw[: read.value].decode("utf-16-le", errors="replace").rstrip("\x00")


def _read_process_details(pid: int) -> dict:
    info = {"cmd": "", "cwd": "", "memMB": 0.0, "startedAt": None, "cpuS": 0.0}
    if os.name != "nt":
        return info
    handle = kernel32.OpenProcess(
        PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_VM_READ, False, pid
    )
    can_read_vm = bool(handle)
    if not handle:
        handle = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not handle:
        return info
    try:
        pmc = PROCESS_MEMORY_COUNTERS()
        pmc.cb = ctypes.sizeof(pmc)
        if psapi.GetProcessMemoryInfo(handle, ctypes.byref(pmc), pmc.cb):
            info["memMB"] = round(pmc.WorkingSetSize / (1024 * 1024), 1)

        ct, et, kt, ut = FILETIME(), FILETIME(), FILETIME(), FILETIME()
        if kernel32.GetProcessTimes(
            handle, ctypes.byref(ct), ctypes.byref(et), ctypes.byref(kt), ctypes.byref(ut)
        ):
            ct_int = _filetime_to_int(ct)
            if ct_int > 0:
                info["startedAt"] = round(ct_int / 10_000_000.0 - FILETIME_EPOCH_DIFF, 3)
            cpu_ticks = _filetime_to_int(kt) + _filetime_to_int(ut)
            info["cpuS"] = round(cpu_ticks / 10_000_000.0, 2)

        if can_read_vm and IS_64BIT:
            pbi = PROCESS_BASIC_INFORMATION()
            ret_len = wintypes.ULONG(0)
            status = ntdll.NtQueryInformationProcess(
                handle, 0, ctypes.byref(pbi), ctypes.sizeof(pbi), ctypes.byref(ret_len)
            )
            if status == 0 and pbi.PebBaseAddress:
                proc_params_ptr = ctypes.c_void_p(0)
                read = ctypes.c_size_t(0)
                if kernel32.ReadProcessMemory(
                    handle,
                    ctypes.c_void_p(pbi.PebBaseAddress + 0x20),
                    ctypes.byref(proc_params_ptr),
                    ctypes.sizeof(proc_params_ptr),
                    ctypes.byref(read),
                ) and proc_params_ptr.value:
                    base = proc_params_ptr.value
                    info["cwd"] = _read_remote_unicode(handle, base + 0x38).rstrip("\\/")
                    info["cmd"] = _read_remote_unicode(handle, base + 0x70)
    finally:
        kernel32.CloseHandle(handle)
    return info


def list_listening_ports() -> dict[int, list[int]]:
    ports_by_pid: dict[int, list[int]] = {}
    if os.name != "nt":
        return ports_by_pid
    size = wintypes.DWORD(0)
    iphlpapi.GetExtendedTcpTable(
        None, ctypes.byref(size), False, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0
    )
    if size.value <= 0:
        return ports_by_pid
    buf = ctypes.create_string_buffer(size.value)
    res = iphlpapi.GetExtendedTcpTable(
        buf, ctypes.byref(size), False, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0
    )
    if res != 0:
        return ports_by_pid
    count = struct.unpack_from("<I", buf.raw, 0)[0]
    row_size = ctypes.sizeof(MIB_TCPROW_OWNER_PID)
    for i in range(count):
        offset = 4 + i * row_size
        if offset + row_size > len(buf.raw):
            break
        row = MIB_TCPROW_OWNER_PID.from_buffer_copy(buf.raw, offset)
        if row.dwState != MIB_TCP_STATE_LISTEN:
            continue
        addr = socket.inet_ntoa(struct.pack("<I", row.dwLocalAddr))
        if addr not in ("127.0.0.1", "0.0.0.0"):
            continue
        port = socket.ntohs(row.dwLocalPort & 0xFFFF)
        ports_by_pid.setdefault(row.dwOwningPid, []).append(port)
    return ports_by_pid


def enumerate_win_processes(extra_pids: set[int]) -> dict[int, dict]:
    procs: dict[int, dict] = {}
    if os.name != "nt":
        return procs
    snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if snap == wintypes.HANDLE(-1).value or not snap:
        return procs
    try:
        pe = PROCESSENTRY32W()
        pe.dwSize = ctypes.sizeof(pe)
        ok = kernel32.Process32FirstW(snap, ctypes.byref(pe))
        while ok:
            pid = int(pe.th32ProcessID)
            ppid = int(pe.th32ParentProcessID)
            name = pe.szExeFile
            procs[pid] = {"pid": pid, "ppid": ppid, "name": name}
            ok = kernel32.Process32NextW(snap, ctypes.byref(pe))
    finally:
        kernel32.CloseHandle(snap)

    for pid, p in procs.items():
        if p["name"].lower() in CANDIDATE_NAMES or pid in extra_pids:
            p.update(_read_process_details(pid))
        else:
            p.update({"cmd": "", "cwd": "", "memMB": 0.0, "startedAt": None, "cpuS": 0.0})
    return procs


def classify_process(p: dict) -> str | None:
    name = p["name"].lower()
    cmd = p.get("cmd") or ""
    low = cmd.lower()
    if name in ("python.exe", "pythonw.exe"):
        if "rbxsim-pool" in low and "pool.py" in low and "--rbxsim" in low:
            return "pool"
        if "renderer" in low and "render.py" in low:
            return "renderer"
        if "bench.py" in low and ("cli.luau" in low or "rbxsim" in low):
            return "bench"
        return None
    if name == "lune.exe":
        if "reaper.luau" in low:
            return "reaper"
        if "cli.luau" in low:
            if "--_supervised" in low or "--_isolated-worker" in low:
                return "worker"
            return "supervisor"
        return "lune"
    if name == "server.exe":
        if "rbxsim_sourcemap_" in low or "luau-lsp" in low:
            return "analyzer"
        return None
    if name == "ffmpeg.exe":
        if "rbxsim" in low or "_preview" in low:
            return "ffmpeg"
        return None
    return None


def extract_subcommand_and_args(cmd: str, fallback_role: str) -> tuple[str, str]:
    m = re.search(r"cli\.luau\s+--\s+(.*)$", cmd, re.IGNORECASE)
    if not m:
        m = re.search(r"pool\.py\"?\s+--rbxsim\s+--\s+(.*)$", cmd, re.IGNORECASE)
    if m:
        tail = m.group(1).strip()
        tail = re.sub(r"\s+--_supervised\b", "", tail)
        tail = re.sub(r"\s+--_run\s+\S+", "", tail)
        parts = tail.split()
        if parts:
            sub = parts[0].lower()
            rest = " ".join(parts[1:])
            return sub, rest
    if fallback_role == "bench":
        m2 = re.search(r"bench\.py\s+(.*)$", cmd, re.IGNORECASE)
        return "bench", (m2.group(1).strip() if m2 else cmd)
    if fallback_role == "renderer":
        m3 = re.search(r"render\.py\s+(.*)$", cmd, re.IGNORECASE)
        return "render", (m3.group(1).strip() if m3 else cmd)
    if fallback_role == "lune":
        m4 = re.search(r"lune(?:\.exe)?\"?\s+run\s+(.*)$", cmd, re.IGNORECASE)
        return "lune", (m4.group(1).strip() if m4 else cmd)
    return fallback_role, cmd


def shorten_project(cwd: str, cmd: str) -> str:
    raw = (cwd or "").replace("\\", "/").strip("/")
    if raw:
        parts = raw.split("/")
        if "worktrees" in parts:
            idx = parts.index("worktrees")
            tail = parts[idx + 1 :]
            if len(tail) >= 2:
                wt = tail[1]
                wt_short = wt[:22] + ("..." if len(wt) > 25 else "")
                return f"{tail[0]} / {wt_short}"
            if tail:
                return tail[0]
        if len(parts) >= 2:
            return f"{parts[-2]}/{parts[-1]}"
        return parts[-1]
    m = re.search(r"([A-Za-z]:[/\\][^\"'\s]+)", cmd)
    if m:
        p = m.group(1).replace("\\", "/").split("/")
        return "/".join(p[-2:]) if len(p) >= 2 else p[-1]
    return "unknown"


class DashboardState:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._snapshot: dict = {}
        self._killable_pids: set[int] = set()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._poll_loop, daemon=True)

    def start(self) -> None:
        self.refresh_now()
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def _poll_loop(self) -> None:
        while not self._stop.wait(1.5):
            try:
                self.refresh_now()
            except Exception:
                pass

    def refresh_now(self) -> dict:
        t0 = time.perf_counter()
        now = time.time()
        vm_cfg = load_vm_config()
        slot_limit = local_slot_limit(vm_cfg)
        slots = inspect_slots(slot_limit)
        slot_by_pid: dict[int, dict] = {}
        extra_pids: set[int] = set()
        for s in slots:
            meta = s.get("meta")
            if s["busy"] and meta and isinstance(meta.get("pid"), int):
                slot_by_pid[meta["pid"]] = s
                extra_pids.add(meta["pid"])

        procs = enumerate_win_processes(extra_pids)
        ports_by_pid = list_listening_ports()

        roles: dict[int, str] = {}
        for pid, p in procs.items():
            role = classify_process(p)
            if role:
                roles[pid] = role
            elif pid in slot_by_pid:
                roles[pid] = "pool"

        children_map: dict[int, list[int]] = {}
        for pid, p in procs.items():
            children_map.setdefault(p["ppid"], []).append(pid)

        def collect_tracked_descendants(root_pid: int) -> list[int]:
            found = []
            stack = [root_pid]
            seen = set()
            while stack:
                cur = stack.pop()
                if cur in seen:
                    continue
                seen.add(cur)
                if cur in roles:
                    found.append(cur)
                for ch in children_map.get(cur, []):
                    if ch in roles or procs.get(ch, {}).get("name", "").lower() in (
                        "cmd.exe",
                        "timeout.exe",
                        "conhost.exe",
                    ):
                        stack.append(ch)
            return found

        tracked_roots: list[int] = []
        for pid in roles:
            cur = procs[pid]["ppid"]
            has_tracked_ancestor = False
            hops = 0
            while cur in procs and hops < 12:
                if cur in roles:
                    has_tracked_ancestor = True
                    break
                cur = procs[cur]["ppid"]
                hops += 1
            if not has_tracked_ancestor:
                tracked_roots.append(pid)

        runs: list[dict] = []
        serve_instances: list[dict] = []
        killable: set[int] = set()
        slot_run_map: dict[int, dict] = {}

        for root_pid in tracked_roots:
            tree_pids = collect_tracked_descendants(root_pid)
            tree_procs = [procs[pid] for pid in tree_pids if pid in procs]
            if not tree_procs:
                continue

            tree_roles = [roles[pid] for pid in tree_pids]
            is_rbxsim = any(
                r in ("pool", "supervisor", "worker", "reaper", "renderer", "analyzer", "bench")
                for r in tree_roles
            )

            slot_info = None
            for pid in tree_pids:
                if pid in slot_by_pid:
                    slot_info = slot_by_pid[pid]
                    break

            primary_proc = procs[root_pid]
            for preferred in ("worker", "supervisor", "pool", "bench", "renderer", "lune"):
                matched = [procs[pid] for pid in tree_pids if roles.get(pid) == preferred]
                if matched:
                    primary_proc = matched[0]
                    break

            subcmd, args_str = extract_subcommand_and_args(
                primary_proc.get("cmd") or procs[root_pid].get("cmd") or "",
                roles.get(root_pid, "lune"),
            )
            if not is_rbxsim and subcmd == "serve":
                is_rbxsim = True

            ports: list[int] = []
            for pid in tree_pids:
                ports.extend(ports_by_pid.get(pid, []))
            ports = sorted(set(ports))

            if ports and subcmd == "serve":
                phase = "serving"
            elif roles.get(root_pid) == "pool" and not any(
                r in ("supervisor", "worker") for r in tree_roles
            ):
                phase = "waiting" if slot_info is None else "starting"
            elif "analyzer" in tree_roles:
                phase = "analyzing"
            elif "renderer" in tree_roles or "ffmpeg" in tree_roles:
                phase = "rendering"
            else:
                phase = "running"

            total_mem = round(sum(p["memMB"] for p in tree_procs), 1)
            total_cpu = round(sum(p["cpuS"] for p in tree_procs), 2)
            start_times = [p["startedAt"] for p in tree_procs if p.get("startedAt")]
            started_at = min(start_times) if start_times else None
            if slot_info and slot_info.get("meta") and slot_info["meta"].get("startedAt"):
                started_at = slot_info["meta"]["startedAt"]

            cwd = ""
            if slot_info and slot_info.get("meta") and slot_info["meta"].get("cwd"):
                cwd = slot_info["meta"]["cwd"]
            if not cwd:
                for p in tree_procs:
                    if p.get("cwd"):
                        cwd = p["cwd"]
                        break

            project = shorten_project(cwd, primary_proc.get("cmd") or "")
            run_id = f"pid-{root_pid}"
            run_obj = {
                "id": run_id,
                "rootPid": root_pid,
                "kind": "rbxsim" if is_rbxsim else "lune",
                "subcommand": subcmd,
                "args": args_str,
                "cmd": primary_proc.get("cmd") or procs[root_pid].get("cmd") or "",
                "cwd": cwd,
                "project": project,
                "phase": phase,
                "slot": slot_info["slot"] if slot_info else None,
                "startedAt": started_at,
                "elapsedS": round(max(0.0, now - started_at), 1) if started_at else 0.0,
                "memMB": total_mem,
                "cpuS": total_cpu,
                "ports": ports,
                "urls": [f"http://127.0.0.1:{pt}" for pt in ports],
                "processCount": len(tree_procs),
                "processes": [
                    {
                        "pid": p["pid"],
                        "ppid": p["ppid"],
                        "name": p["name"],
                        "role": roles.get(p["pid"], "child"),
                        "memMB": p["memMB"],
                        "cpuS": p["cpuS"],
                        "cmd": p["cmd"],
                    }
                    for p in sorted(tree_procs, key=lambda x: x["pid"])
                ],
            }
            runs.append(run_obj)
            killable.add(root_pid)
            for p in tree_procs:
                killable.add(p["pid"])

            if slot_info is not None:
                slot_run_map[slot_info["slot"]] = run_obj

            if ports:
                for pt in ports:
                    serve_instances.append(
                        {
                            "pid": root_pid,
                            "port": pt,
                            "url": f"http://127.0.0.1:{pt}",
                            "project": project,
                            "subcommand": subcmd,
                            "memMB": total_mem,
                            "elapsedS": run_obj["elapsedS"],
                        }
                    )

        runs.sort(
            key=lambda r: (
                0 if r["kind"] == "rbxsim" else 1,
                0 if r["phase"] == "serving" else (1 if r["phase"] != "waiting" else 2),
                -(r["elapsedS"] or 0.0),
            )
        )

        slot_cards = []
        for s in slots:
            idx = s["slot"]
            meta = s.get("meta") or {}
            linked = slot_run_map.get(idx)
            started_at = meta.get("startedAt") or (linked["startedAt"] if linked else None)
            slot_cards.append(
                {
                    "slot": idx,
                    "busy": s["busy"],
                    "pid": linked["rootPid"] if linked else meta.get("pid"),
                    "cmd": meta.get("cmd") or (linked["cmd"] if linked else ""),
                    "subcommand": linked["subcommand"] if linked else None,
                    "project": linked["project"]
                    if linked
                    else shorten_project(meta.get("cwd", ""), meta.get("cmd", "")),
                    "cwd": meta.get("cwd") or (linked["cwd"] if linked else ""),
                    "phase": linked["phase"] if linked else ("busy" if s["busy"] else "idle"),
                    "memMB": linked["memMB"] if linked else 0.0,
                    "startedAt": started_at,
                    "elapsedS": round(max(0.0, now - started_at), 1)
                    if (s["busy"] and started_at)
                    else 0.0,
                }
            )

        events = read_recent_events(80)
        completed = [e for e in events if e.get("mode") in ("local", "local_wait", "vm")]
        pass_cnt = sum(1 for e in completed if e.get("rc") == 0)
        fail_cnt = sum(1 for e in completed if e.get("rc") not in (0, None))
        durations = [float(e["durationS"]) for e in completed if isinstance(e.get("durationS"), (int, float))]
        avg_dur = round(sum(durations) / len(durations), 1) if durations else 0.0
        vm_ok_cnt = sum(1 for e in events if e.get("mode") == "vm")
        vm_fallbacks = [e for e in events if e.get("mode") == "vm_fallback"]
        recent_fallback = vm_fallbacks[0] if vm_fallbacks else None

        rbxsim_runs = [r for r in runs if r["kind"] == "rbxsim"]
        standalone_lune = [r for r in runs if r["kind"] != "rbxsim"]
        waiting_cnt = sum(1 for r in rbxsim_runs if r["phase"] == "waiting")
        total_mem_rbxsim = round(sum(r["memMB"] for r in rbxsim_runs), 1)
        total_mem_all = round(sum(r["memMB"] for r in runs), 1)

        snapshot = {
            "timestamp": round(now, 3),
            "pollMs": round((time.perf_counter() - t0) * 1000, 1),
            "summary": {
                "activeRbxsim": len(rbxsim_runs),
                "activeLune": len(standalone_lune),
                "waiting": waiting_cnt,
                "localSlotsLimit": slot_limit,
                "localSlotsBusy": sum(1 for s in slot_cards if s["busy"]),
                "totalMemRbxsimMB": total_mem_rbxsim,
                "totalMemAllMB": total_mem_all,
                "serveCount": len(serve_instances),
                "recentTotal": len(completed),
                "recentPass": pass_cnt,
                "recentFail": fail_cnt,
                "recentAvgDurationS": avg_dur,
                "recentVmRuns": vm_ok_cnt,
                "recentVmFallbacks": len(vm_fallbacks),
                "latestVmFallback": recent_fallback,
            },
            "slots": slot_cards,
            "runs": runs,
            "serveInstances": serve_instances,
            "vm": vm_cfg,
            "events": events,
        }

        with self._lock:
            self._snapshot = snapshot
            self._killable_pids = killable
        return snapshot

    def get_snapshot(self) -> dict:
        with self._lock:
            return self._snapshot

    def kill_pid(self, pid: int) -> tuple[bool, str]:
        with self._lock:
            allowed = pid in self._killable_pids
        if not allowed:
            return False, f"PID {pid} is not an active tracked rbxsim/lune process"
        try:
            res = subprocess.run(
                ["taskkill", "/PID", str(pid), "/T", "/F"],
                capture_output=True,
                text=True,
                timeout=8,
            )
            self.refresh_now()
            if res.returncode == 0:
                return True, (res.stdout or f"Terminated process tree {pid}").strip()
            msg = (res.stderr or res.stdout or f"taskkill exited {res.returncode}").strip()
            return False, msg
        except Exception as exc:
            return False, str(exc)


def is_trusted(headers) -> bool:
    host = (headers.get("Host") or "").strip().lower()
    origin = (headers.get("Origin") or "").strip().lower()
    host_name = host.split(":")[0] if host else ""
    if host_name and host_name not in ("127.0.0.1", "localhost", "[::1]"):
        return False
    if origin and host and origin != f"http://{host}":
        return False
    return True


def make_handler(state: DashboardState, html_bytes: bytes):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args) -> None:
            return

        def _send_json(self, code: int, payload: dict) -> None:
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            if not is_trusted(self.headers):
                self._send_json(403, {"error": "forbidden host or origin"})
                return
            path = urlparse(self.path).path
            if path in ("/", "/index.html"):
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(html_bytes)))
                self.end_headers()
                self.wfile.write(html_bytes)
                return
            if path == "/api/status":
                self._send_json(200, state.get_snapshot())
                return
            if path == "/api/refresh":
                self._send_json(200, state.refresh_now())
                return
            self._send_json(404, {"error": "not found"})

        def do_POST(self) -> None:
            if not is_trusted(self.headers):
                self._send_json(403, {"error": "forbidden host or origin"})
                return
            path = urlparse(self.path).path
            if path == "/api/kill":
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(min(length, 4096)) if length > 0 else b"{}"
                try:
                    body = json.loads(raw.decode("utf-8"))
                    pid = int(body.get("pid"))
                except Exception:
                    self._send_json(400, {"ok": False, "error": "invalid pid"})
                    return
                ok, msg = state.kill_pid(pid)
                self._send_json(200 if ok else 400, {"ok": ok, "message": msg})
                return
            self._send_json(404, {"error": "not found"})

    return Handler


def bind_server(host: str, port: int, handler_cls) -> ThreadingHTTPServer:
    try:
        return ThreadingHTTPServer((host, port), handler_cls)
    except OSError:
        return ThreadingHTTPServer((host, 0), handler_cls)


def main() -> int:
    parser = argparse.ArgumentParser(description="Live dashboard for running rbxsim instances")
    parser.add_argument("--port", type=int, default=4173, help="Local port (default 4173)")
    parser.add_argument("--no-open", action="store_true", help="Do not open a browser tab")
    parser.add_argument("--once", action="store_true", help="Print JSON status once and exit")
    args = parser.parse_args()

    state = DashboardState()
    if args.once:
        snap = state.refresh_now()
        print(json.dumps(snap, indent=2))
        return 0

    html_path = Path(__file__).with_name("index.html")
    html_bytes = html_path.read_bytes()
    state.start()

    server = bind_server("127.0.0.1", args.port, make_handler(state, html_bytes))
    actual_port = server.server_address[1]
    url = f"http://127.0.0.1:{actual_port}"
    print(f"rbxsim dashboard listening at {url}", flush=True)
    if not args.no_open:
        threading.Timer(0.25, lambda: webbrowser.open(url)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        state.stop()
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
