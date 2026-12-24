import fcntl
import os
import sys
import time

op = sys.argv[1]
path = sys.argv[2]
kind = sys.argv[3]
start = int(sys.argv[4])
length = int(sys.argv[5])
lock_kind = fcntl.LOCK_SH if kind == "sh" else fcntl.LOCK_EX
fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
try:
    fcntl.lockf(fd, lock_kind | fcntl.LOCK_NB, length, start)
except OSError as error:
    print(f"fcntl-{kind}-blocked errno={error.errno}")
    sys.exit(1)
if op == "hold":
    with open(sys.argv[6], "w") as ready:
        ready.write("ready")
    time.sleep(60)
else:
    print(f"fcntl-{kind}-acquired")
