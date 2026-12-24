"""Sample descendants only; counters are lower bounds because processes can exit between polls."""
import csv
import ctypes as c
import os
import subprocess
import sys
import time

lib = c.CDLL('/usr/lib/libproc.dylib')
mach = c.CDLL('/usr/lib/libSystem.B.dylib')
scale = (c.c_uint32 * 2)()
if mach.mach_timebase_info(scale) or not scale[1]:
    raise RuntimeError('Cannot convert Mach ticks')
print('Mach timebase ns/tick: %d/%d' % tuple(scale), flush=True)
children = (c.c_int * 1024)()
name = c.create_string_buffer(128)
info = (c.c_uint64 * 12)()


def self_ns():
    if lib.proc_pidinfo(os.getpid(), 4, c.c_uint64(0), info, c.sizeof(info)) != c.sizeof(info):
        raise RuntimeError('No task information for sampler')
    return (info[2] + info[3]) * scale[0] // scale[1]


# Calibrate the units outside the command, independent of descendant accounting.
start_ns = self_ns()
clock_ns = time.process_time_ns()
while time.process_time_ns() - clock_ns < 100_000_000:
    pass
print('Sampler calibration: task_ns=%d process_ns=%d' %
      (self_ns() - start_ns, time.process_time_ns() - clock_ns), flush=True)
records = {}
start = time.monotonic()
root = subprocess.Popen(sys.argv[2:])
while root.poll() is None:
    todo = [(root.pid, 0)]
    seen = set()
    while todo:
        pid, parent = todo.pop()
        if pid in seen:
            continue
        seen.add(pid)
        count = lib.proc_listchildpids(pid, children, c.sizeof(children))
        if count > 0:
            todo.extend((child, pid) for child in children[:count] if child > 0)
        # PROC_PIDTASKINFO: virtual size, resident size, total user and total system time.
        if lib.proc_pidinfo(pid, 4, c.c_uint64(0), info, c.sizeof(info)) != c.sizeof(info):
            continue
        if lib.proc_name(pid, name, len(name)) <= 0:
            continue
        now = round(time.monotonic() - start, 6)
        first = records[pid][2] if pid in records else now
        user = info[2] * scale[0] // scale[1]
        system = info[3] * scale[0] // scale[1]
        records[pid] = (parent, name.value.decode(errors='replace'), first, now, user, system)
    time.sleep(0.02)
with open(sys.argv[1], 'w', newline='') as out:
    writer = csv.writer(out)
    writer.writerow(('pid', 'ppid', 'name', 'first_s', 'last_s', 'user_ns', 'sys_ns'))
    for pid, record in records.items():
        writer.writerow((pid, *record))
sys.exit(root.returncode)
