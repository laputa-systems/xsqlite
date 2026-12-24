let a = unix.pread_fd(0, 0, 4)
let b = unix.pwrite_fd(0, 0, bytes.from_text("x"))
