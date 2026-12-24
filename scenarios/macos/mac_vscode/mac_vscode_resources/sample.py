"""Sample descendants only; counters are lower bounds because processes can exit between polls."""
import csv
import ctypes as c
import subprocess
import sys
import time

lib = c.CDLL('/usr/lib/libproc.dylib')
children = (c.c_int * 1024)()
name = c.create_string_buffer(128)
info = (c.c_uint64 * 12)()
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
        records[pid] = (parent, name.value.decode(errors='replace'), first, now, info[2], info[3])
    time.sleep(0.02)
with open(sys.argv[1], 'w', newline='') as out:
    writer = csv.writer(out)
    writer.writerow(('pid', 'ppid', 'name', 'first_s', 'last_s', 'user_ns', 'sys_ns'))
    for pid, record in records.items():
        writer.writerow((pid, *record))
sys.exit(root.returncode)
