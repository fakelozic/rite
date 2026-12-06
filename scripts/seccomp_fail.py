"""Run a program with one system call failing, through a seccomp filter (x86_64 only).
   python3 -I scripts/seccomp_fail.py clone3 ENOSYS -- PROGRAM ARGS...
   python3 -I scripts/seccomp_fail.py fsync ENOSPC 5 -- PROGRAM ARGS...   (only when fd == 5)
clone3/ENOSYS is what Docker's default profile does. Exits 3 if the filter didn't take."""
import ctypes
import errno
import os
import struct
import sys

CALLS = {"clone3": 435, "fsync": 74}
sep = sys.argv.index("--")
name, err, *fd = sys.argv[1:sep]
nr, en = CALLS[name], getattr(errno, err)
ret_errno, allow = 0x00050000 | en, 0x7FFF0000
# BPF over struct seccomp_data: nr at 0, arch at 4, args[0] (low half) at 16
filt = [(0x20, 0, 0, 4), (0x15, 0, 4 if fd else 3, 0xC000003E), (0x20, 0, 0, 0)]
if fd:
    filt += [(0x15, 0, 3, nr), (0x20, 0, 0, 16), (0x15, 0, 1, int(fd[0]))]
else:
    filt += [(0x15, 0, 1, nr)]
filt += [(0x06, 0, 0, ret_errno), (0x06, 0, 0, allow)]
# the jump to "allow" from the arch check must land on the last instruction
filt[1] = (0x15, 0, len(filt) - 3, 0xC000003E)

libc = ctypes.CDLL(None, use_errno=True)
libc.prctl.argtypes = [ctypes.c_int] + [ctypes.c_ulong] * 4
code = ctypes.create_string_buffer(b"".join(struct.pack("HBBI", *f) for f in filt))
prog = ctypes.create_string_buffer(struct.pack("HxxxxxxQ", len(filt), ctypes.addressof(code)))
if libc.prctl(38, 1, 0, 0, 0) != 0:  # PR_SET_NO_NEW_PRIVS
    sys.exit("PR_SET_NO_NEW_PRIVS failed")
if libc.prctl(22, 2, ctypes.addressof(prog), 0, 0) != 0:  # PR_SET_SECCOMP, FILTER
    sys.exit("seccomp filter refused: errno %d" % ctypes.get_errno())
libc.syscall.restype = ctypes.c_long
libc.syscall.argtypes = [ctypes.c_long, ctypes.c_long, ctypes.c_ulong]
probe = int(fd[0]) if fd else 0
if libc.syscall(nr, probe, 0) != -1 or ctypes.get_errno() != en:
    sys.exit(3)
os.execv(sys.argv[sep + 1], sys.argv[sep + 1:])
