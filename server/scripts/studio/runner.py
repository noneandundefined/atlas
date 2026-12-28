"""Isolated subprocess. stdin is a bounded internal render ticket. No credentials."""
import ctypes as c
import errno
import json
import os
from pathlib import Path
import resource
import shutil
import sys
import uuid

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
STORE = Path("/studio")


def restrict(directory, previous):
    if os.getuid() == 0:
        raise PermissionError("privilege")
    for limit, value in ((resource.RLIMIT_AS, 3072 << 20), (resource.RLIMIT_CPU, 600),
                         (resource.RLIMIT_FSIZE, 96 << 20), (resource.RLIMIT_NOFILE, 96),
                         (resource.RLIMIT_CORE, 0)):
        resource.setrlimit(limit, (value, value))
    libc = c.CDLL(None, use_errno=True)
    sec = c.CDLL("libseccomp.so.2")
    if libc.prctl(38, 1, 0, 0, 0) or libc.syscall(444, 0, 0, 1) < 3:
        raise PermissionError("sandbox")
    access = c.c_uint64((1 << 15) - 1)
    rules = libc.syscall(444, c.byref(access), c.sizeof(access), 0)
    if rules < 0:
        raise PermissionError("rules")

    class PathRule(c.Structure):
        _pack_ = 1
        _fields_ = [("access", c.c_uint64), ("fd", c.c_int32)]

    # No read access to siblings, home, credential mounts or the dispatcher's environment.
    paths = {"/usr/lib": 13, "/usr/share": 12, "/etc/fonts": 12, "/etc/ld.so.cache": 4,
             "/var/cache/fontconfig": 12, "/dev/null": 6, "/usr/bin/ffmpeg": 5,
             "/usr/bin/ffprobe": 5, "/usr/bin/espeak-ng": 5, SCRIPTS: 8, SCRIPTS / "studio": 12,
             SCRIPTS.parent / "examples/studio": 12, directory: 2+4+8+32+128+256+8192+16384}
    if previous:
        paths[previous] = 12
    for path, rights in paths.items():
        if not os.path.exists(path):
            continue
        fd = os.open(path, os.O_PATH | os.O_CLOEXEC)
        try:
            rule = PathRule(rights, fd)
            if libc.syscall(445, rules, 1, c.byref(rule), 0):
                raise PermissionError("rule")
        finally:
            os.close(fd)
    if libc.syscall(446, rules, 0):
        raise PermissionError("landlock")
    os.close(rules)
    sec.seccomp_init.restype = c.c_void_p
    ctx = c.c_void_p(sec.seccomp_init(0x7fff0000))
    if not ctx:
        raise PermissionError("seccomp")
    for name in (b"socket", b"connect", b"ptrace", b"process_vm_readv", b"process_vm_writev", b"pidfd_getfd",
                 b"mount", b"setns", b"unshare", b"bpf", b"keyctl", b"open_by_handle_at", b"io_uring_setup"):
        nr = sec.seccomp_syscall_resolve_name(name)
        if nr >= 0 and sec.seccomp_rule_add(ctx, 0x50000 | errno.EPERM, nr, 0):
            raise PermissionError("filter")
    if sec.seccomp_load(ctx):
        raise PermissionError("seccomp")
    sec.seccomp_release(ctx)


def artifact(value):
    if not isinstance(value, str) or str(uuid.UUID(value)) != value:
        raise ValueError("invalid_id")
    path = STORE / value
    if path.is_symlink():
        raise ValueError("symlink")
    return path


def run(ticket, pcm=None):
    directory = artifact(ticket["artifact"])
    previous = ticket.get("previous")
    cache = artifact(previous["artifact"]) if previous else None
    if shutil.disk_usage(STORE).free < (512 << 20):
        raise OSError(errno.ENOSPC, "disk")
    directory.mkdir(mode=0o700)
    restrict(directory, cache)
    from studio.render import render, dump
    from studio.planner import compile_plan

    def progress(stage, frame):
        row = directory / "next.json"
        dump(row, dict(stage=stage, frame=frame))
        row.replace(directory / "progress.json")

    brief = ticket["brief"]
    if ticket["mode"] == "ideas":
        result = dict(plan=compile_plan(brief))
    else:
        result = render(brief, directory, width=ticket["width"], progress=progress,
                        limit=ticket["limit"], cache=cache, previous=previous, clip=ticket["mode"] == "sample",
                        owner_pcm=pcm)
    dump(directory / "result.json", result)


if __name__ == "__main__":
    try:
        ticket = json.loads(sys.stdin.buffer.readline(32769))
        pcm = sys.stdin.buffer.read(960001) if "owner_sha256" in ticket["brief"] else None
        run(ticket, pcm)
    except Exception as error:
        # Logs must not contain input, paths, request text or a traceback.
        label = "disk" if getattr(error, "errno", None) == errno.ENOSPC else type(error).__name__
        print("studio render failed", label, file=sys.stderr)
        sys.exit(3 if label == "disk" else 2 if isinstance(error, ValueError) else 1)
