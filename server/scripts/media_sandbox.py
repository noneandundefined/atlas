"""Restrictions inherited by native decoders. Enter before reading any attachments."""
import ctypes as c
import errno
import os
import resource
import sys


def restrict(voice=False):
    os.closerange(3, 65536)
    # Kaldi reserves per-thread virtual address space while loading i-vectors.
    address_space = (2048 if voice else 1280) << 20
    for limit, value in ((resource.RLIMIT_AS, address_space), (resource.RLIMIT_CPU, 16),
                         (resource.RLIMIT_FSIZE, 16 << 20), (resource.RLIMIT_NOFILE, 64),
                         (resource.RLIMIT_CORE, 0)):
        resource.setrlimit(limit, (value, value))
    libc = c.CDLL(None, use_errno=True)
    sec = c.CDLL("libseccomp.so.2")
    if not sys.platform.startswith("linux") or libc.prctl(38, 1, 0, 0, 0):
        raise RuntimeError("no_new_privs")

    # Landlock ABI 3 covers reads, writes, execution, rename and truncation.
    if libc.syscall(444, 0, 0, 1) < 3:
        raise RuntimeError("Landlock unavailable")
    access = c.c_uint64((1 << 15) - 1)
    rules = libc.syscall(444, c.byref(access), c.sizeof(access), 0)
    if rules < 0:
        raise RuntimeError("Landlock initialization")

    class PathRule(c.Structure):
        _pack_ = 1
        _fields_ = [("access", c.c_uint64), ("fd", c.c_int32)]

    for path in ("/usr/lib", "/usr/share", "/etc/fonts", "/etc/ld.so.cache",
                 "/var/cache/fontconfig", "/opt/atlas-voice", "/dev/null",
                 "/usr/bin/pdfinfo", "/usr/bin/pdftotext", "/usr/bin/pdftoppm", "/usr/bin/tesseract"):
        if not os.path.exists(path):
            continue
        fd = os.open(path, os.O_PATH | os.O_CLOEXEC)
        rights = 4 | (8 if os.path.isdir(path) else 0)
        if path.startswith("/usr/bin/") or path == "/usr/lib":
            rights |= 1
        rule = PathRule(rights, fd)
        if libc.syscall(445, rules, 1, c.byref(rule), 0):
            raise RuntimeError("Landlock rule")
        os.close(fd)
    if libc.syscall(446, rules, 0):
        raise RuntimeError("Landlock activation")
    os.close(rules)

    sec.seccomp_init.restype = c.c_void_p
    ctx = c.c_void_p(sec.seccomp_init(0x7fff0000))
    if not ctx:
        raise RuntimeError("seccomp initialization")
    for syscall in (b"socket", b"connect", b"ptrace", b"process_vm_readv", b"process_vm_writev",
                    b"mount", b"unshare", b"setns", b"kill", b"pidfd_getfd"):
        number = sec.seccomp_syscall_resolve_name(syscall)
        if number >= 0 and sec.seccomp_rule_add(ctx, 0x50000 | errno.EPERM, number, 0):
            raise RuntimeError("seccomp rule")
    if sec.seccomp_load(ctx):
        raise RuntimeError("seccomp activation")
    sec.seccomp_release(ctx)
