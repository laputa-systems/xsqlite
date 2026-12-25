##! The host file implementation of the fault-model operation interface over XSH open-file handles.
##!
##! Every read, write, sync, truncate and byte-range lock acts on the open descriptor inside HostHandle(FsFile) and never reopens a path; renaming, unlinking or replacing the path keeps I/O on the opened inode. Path operations (open, rename, unlink, sync_dir) call the host filesystem directly, never the sqlite module or a subprocess. Host failures keep their operating-system errno in IoError.code and use the matching IoError family. Argument checks match src/io/model.xsh. Simulated stores and handles fail with Unsupported.

use src.io.model as model

pure unsupported_store(operation: model.Operation) -> model.IoError {
  model.IoError.Unsupported(operation: operation, code: 0, message: "the host file implementation cannot operate on a simulated store")
}

pure unsupported_handle(operation: model.Operation) -> model.IoError {
  model.IoError.Unsupported(operation: operation, code: 0, message: "the host file implementation cannot operate on a simulated handle")
}

const ERRNO_EIO = 5
const ERRNO_ENOENT = 2
const ERRNO_EBADF = 9
const ERRNO_EACCES = 13
const ERRNO_EEXIST = 17
const ERRNO_ENOTDIR = 20
const ERRNO_EISDIR = 21
const ERRNO_EINVAL = 22
const ERRNO_ENOSPC = 28
const ERRNO_EPERM = 1
const ERRNO_ENAMETOOLONG_LINUX = 36
const ERRNO_ELOOP_LINUX = 40
const ERRNO_ENOTSUP_DARWIN = 45
const ERRNO_ELOOP_DARWIN = 62
const ERRNO_ENAMETOOLONG_DARWIN = 63
const ERRNO_EOPNOTSUPP_LINUX = 95

pure classify_host_error(operation: model.Operation, error: Error) -> model.IoError {
  let message = error.message
  if error is WouldBlock {
    return model.IoError.WouldBlock(operation: operation, code: error.errno ?? 0, message: message)
  }
  if error is NotFound {
    return model.IoError.NotFound(operation: operation, code: error.errno ?? 0, message: message)
  }
  if error is PermissionDenied {
    return model.IoError.Invalid(operation: operation, code: error.errno ?? 0, message: message)
  }
  let maybe_code = error.errno
  if maybe_code == null {
    return model.IoError.Invalid(operation: operation, code: 0, message: message)
  }
  let code = maybe_code
  if code == ERRNO_EIO {
    return model.IoError.Device(operation: operation, code: code, message: message)
  }
  if code == ERRNO_ENOSPC {
    return model.IoError.Full(operation: operation, code: code, message: message)
  }
  if code == ERRNO_EEXIST {
    return model.IoError.Exists(operation: operation, code: code, message: message)
  }
  if code == ERRNO_ENOENT {
    return model.IoError.NotFound(operation: operation, code: code, message: message)
  }
  if code == ERRNO_ENOTSUP_DARWIN or code == ERRNO_EOPNOTSUPP_LINUX {
    return model.IoError.Unsupported(operation: operation, code: code, message: message)
  }
  if code == ERRNO_EPERM or code == ERRNO_EACCES or code == ERRNO_ENOTDIR or code == ERRNO_EISDIR or code == ERRNO_EINVAL or code == ERRNO_ENAMETOOLONG_LINUX or code == ERRNO_ELOOP_LINUX or code == ERRNO_ELOOP_DARWIN or code == ERRNO_ENAMETOOLONG_DARWIN {
    return model.IoError.Invalid(operation: operation, code: code, message: message)
  }
  model.IoError.Device(operation: operation, code: code, message: message)
}

pure handle_error(operation: model.Operation, error: Error) -> model.IoError {
  if error is WouldBlock {
    return model.IoError.WouldBlock(operation: operation, code: error.errno ?? 0, message: error.message)
  }
  let maybe_code = error.errno
  if maybe_code == null {
    return model.IoError.Closed(operation: operation, code: 0, message: error.message)
  }
  let code = maybe_code
  if code == ERRNO_EBADF and operation == model.OpWrite {
    return model.IoError.ReadOnly(operation: operation, code: code, message: error.message)
  }
  if code == ERRNO_EINVAL and operation == model.OpTruncate {
    return model.IoError.ReadOnly(operation: operation, code: code, message: error.message)
  }
  if code == ERRNO_EBADF {
    return model.IoError.Closed(operation: operation, code: code, message: error.message)
  }
  classify_host_error(operation, error)
}

pure require_host_handle(handle: model.Handle, operation: model.Operation) -> Result[FsFile, model.IoError] {
  match handle {
    model.HostHandle(file) => Ok(file)
    else => Err(unsupported_handle(operation))
  }
}

pure fs_range_mode(mode: model.RangeMode) -> fs.RangeMode {
  match mode {
    model.RangeShared => .Shared
    model.RangeExclusive => .Exclusive
    model.RangeUnlocked => .Unlocked
  }
}

pure to_byte_count(value: Int, operation: model.Operation) -> Result[UInt, model.IoError] {
  match value.require(UInt) {
    Ok(converted) => Ok(converted)
    Err(error) => Err(model.IoError.Invalid(operation: operation, code: 0, message: error.message))
  }
}

pure check_range(operation: model.Operation, offset: Int, length: Int) -> Result[Unit, model.IoError] {
  if offset < 0 or length < 0 {
    return Err(model.IoError.Invalid(operation: operation, code: 0, message: "lock offset and length must be nonnegative"))
  }
  if length > 0 and offset > 9223372036854775807 - length {
    return Err(model.IoError.Invalid(operation: operation, code: 0, message: "lock range overflows"))
  }
  Ok(())
}

proc open_inner(path: Path, options: model.OpenOptions) -> Result[model.Handle, model.IoError] {
  if options.exclusive and !options.create {
    return Err(model.IoError.Invalid(operation: model.OpOpen, code: 0, message: "exclusive open requires create"))
  }
  match fs.open_file(path, writable: options.writable, create: options.create, exclusive: options.exclusive) {
    Ok(file) => Ok(model.HostHandle(file))
    Err(error) => Err(classify_host_error(model.OpOpen, error))
  }
}

proc close_inner(handle: model.Handle) -> Result[Unit, model.IoError] {
  let file = require_host_handle(handle, model.OpClose)?
  match file.close() {
    Ok(_) => Ok(())
    Err(error) => Err(handle_error(model.OpClose, error))
  }
}

proc identity_inner(handle: model.Handle) -> Result[model.FileIdentity, model.IoError] {
  let file = require_host_handle(handle, model.OpIdentity)?
  match file.identity() {
    Ok(value) => Ok(model.FileIdentity(dev: value.dev, ino: value.ino))
    Err(error) => Err(handle_error(model.OpIdentity, error))
  }
}

proc size_inner(handle: model.Handle) -> Result[Int, model.IoError] {
  let file = require_host_handle(handle, model.OpSize)?
  match file.size() {
    Ok(value) => Ok(value)
    Err(error) => Err(handle_error(model.OpSize, error))
  }
}

proc read_inner(handle: model.Handle, offset: Int, length: Int) -> Result[Bytes, model.IoError] {
  let file = require_host_handle(handle, model.OpRead)?
  if offset < 0 or length < 0 {
    return Err(model.IoError.Invalid(operation: model.OpRead, code: 0, message: "read offset and length must be nonnegative"))
  }
  if offset > 9223372036854775807 - length {
    return Err(model.IoError.Invalid(operation: model.OpRead, code: 0, message: "read range overflows"))
  }
  let read_offset = to_byte_count(offset, model.OpRead)?
  let read_length = to_byte_count(length, model.OpRead)?
  match file.read_at(read_offset, read_length) {
    Ok(data) => Ok(data)
    Err(error) => Err(handle_error(model.OpRead, error))
  }
}

proc write_inner(handle: model.Handle, offset: Int, data: Bytes) -> Result[Int, model.IoError] {
  let file = require_host_handle(handle, model.OpWrite)?
  if offset < 0 {
    return Err(model.IoError.Invalid(operation: model.OpWrite, code: 0, message: "write offset must be nonnegative"))
  }
  if data.len() > 0 and offset > 9223372036854775807 - data.len() {
    return Err(model.IoError.Invalid(operation: model.OpWrite, code: 0, message: "write range overflows"))
  }
  let write_offset = to_byte_count(offset, model.OpWrite)?
  match file.write_at(write_offset, data) {
    Ok(_) => Ok(data.len())
    Err(error) => Err(handle_error(model.OpWrite, error))
  }
}

proc sync_inner(handle: model.Handle) -> Result[Unit, model.IoError] {
  let file = require_host_handle(handle, model.OpSync)?
  match file.sync(durability: .Full) {
    Ok(_) => Ok(())
    Err(error) => Err(handle_error(model.OpSync, error))
  }
}

proc truncate_inner(handle: model.Handle, size: Int) -> Result[Unit, model.IoError] {
  let file = require_host_handle(handle, model.OpTruncate)?
  if size < 0 {
    return Err(model.IoError.Invalid(operation: model.OpTruncate, code: 0, message: "truncate size must be nonnegative"))
  }
  let target_size = to_byte_count(size, model.OpTruncate)?
  match file.resize(target_size) {
    Ok(_) => Ok(())
    Err(error) => Err(handle_error(model.OpTruncate, error))
  }
}

proc lock_inner(handle: model.Handle, offset: Int, length: Int, mode: model.RangeMode) -> Result[Unit, model.IoError] {
  let operation = if mode == model.RangeUnlocked { model.OpUnlock } else { model.OpLock }
  let file = require_host_handle(handle, operation)?
  check_range(operation, offset, length)?
  let range_offset = to_byte_count(offset, operation)?
  let range_length = to_byte_count(length, operation)?
  match fs.set_range(file, range_offset, range_length, fs_range_mode(mode)) {
    Ok(_) => Ok(())
    Err(error) => Err(handle_error(operation, error))
  }
}

proc blocked_inner(handle: model.Handle, offset: Int, length: Int, mode: model.RangeMode) -> Result[Bool, model.IoError] {
  let file = require_host_handle(handle, model.OpBlocked)?
  check_range(model.OpBlocked, offset, length)?
  if mode == model.RangeUnlocked {
    return Ok(false)
  }
  let range_offset = to_byte_count(offset, model.OpBlocked)?
  let range_length = to_byte_count(length, model.OpBlocked)?
  match fs.range_blocked(file, range_offset, range_length, fs_range_mode(mode)) {
    Ok(blocked) => Ok(blocked)
    Err(error) => Err(handle_error(model.OpBlocked, error))
  }
}

proc rename_inner(from: Path, to: Path, mode: model.RenameMode) -> Result[Unit, model.IoError] {
  let outcome = match mode {
    model.RenameNoReplace => fs.rename_noreplace(from, to)
    model.RenameReplace => from.rename(to: to, overwrite: true)
  }
  match outcome {
    Ok(_) => Ok(())
    Err(error) => Err(classify_host_error(model.OpRename, error))
  }
}

proc unlink_inner(path: Path) -> Result[Unit, model.IoError] {
  match path.unlink() {
    Ok(_) => Ok(())
    Err(error) => Err(classify_host_error(model.OpUnlink, error))
  }
}

proc sync_dir_inner(path: Path) -> Result[Unit, model.IoError] {
  match fs.stat(path, follow_symlinks: false) {
    Ok(metadata) => {
      if metadata.kind != "dir" {
        return Err(model.IoError.Invalid(operation: model.OpSyncDir, code: 0, message: f"{path.display()} is not a directory"))
      }
      match fs.fsync(path) {
        Ok(_) => Ok(())
        Err(error) => Err(classify_host_error(model.OpSyncDir, error))
      }
    }
    Err(error) => Err(classify_host_error(model.OpSyncDir, error))
  }
}

proc host_open(store: model.Store, path: Path, options: model.OpenOptions) -> model.OpCall[model.Handle] {
  match store {
    model.HostStore => model.OpCall(store: store, result: open_inner(path, options))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpOpen)))
  }
}

proc host_close(store: model.Store, handle: model.Handle) -> model.OpCall[Unit] {
  match store {
    model.HostStore => model.OpCall(store: store, result: close_inner(handle))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpClose)))
  }
}

proc host_identity(store: model.Store, handle: model.Handle) -> model.OpCall[model.FileIdentity] {
  match store {
    model.HostStore => model.OpCall(store: store, result: identity_inner(handle))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpIdentity)))
  }
}

proc host_size(store: model.Store, handle: model.Handle) -> model.OpCall[Int] {
  match store {
    model.HostStore => model.OpCall(store: store, result: size_inner(handle))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpSize)))
  }
}

proc host_read(store: model.Store, handle: model.Handle, offset: Int, length: Int) -> model.OpCall[Bytes] {
  match store {
    model.HostStore => model.OpCall(store: store, result: read_inner(handle, offset, length))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpRead)))
  }
}

proc host_write(store: model.Store, handle: model.Handle, offset: Int, data: Bytes) -> model.OpCall[Int] {
  match store {
    model.HostStore => model.OpCall(store: store, result: write_inner(handle, offset, data))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpWrite)))
  }
}

proc host_sync(store: model.Store, handle: model.Handle) -> model.OpCall[Unit] {
  match store {
    model.HostStore => model.OpCall(store: store, result: sync_inner(handle))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpSync)))
  }
}

proc host_truncate(store: model.Store, handle: model.Handle, size: Int) -> model.OpCall[Unit] {
  match store {
    model.HostStore => model.OpCall(store: store, result: truncate_inner(handle, size))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpTruncate)))
  }
}

proc host_lock(store: model.Store, handle: model.Handle, offset: Int, length: Int, mode: model.RangeMode) -> model.OpCall[Unit] {
  let operation = if mode == model.RangeUnlocked { model.OpUnlock } else { model.OpLock }
  match store {
    model.HostStore => model.OpCall(store: store, result: lock_inner(handle, offset, length, mode))
    else => model.OpCall(store: store, result: Err(unsupported_store(operation)))
  }
}

proc host_blocked(store: model.Store, handle: model.Handle, offset: Int, length: Int, mode: model.RangeMode) -> model.OpCall[Bool] {
  match store {
    model.HostStore => model.OpCall(store: store, result: blocked_inner(handle, offset, length, mode))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpBlocked)))
  }
}

proc host_rename(store: model.Store, from: Path, to: Path, mode: model.RenameMode) -> model.OpCall[Unit] {
  match store {
    model.HostStore => model.OpCall(store: store, result: rename_inner(from, to, mode))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpRename)))
  }
}

proc host_unlink(store: model.Store, path: Path) -> model.OpCall[Unit] {
  match store {
    model.HostStore => model.OpCall(store: store, result: unlink_inner(path))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpUnlink)))
  }
}

proc host_sync_dir(store: model.Store, path: Path) -> model.OpCall[Unit] {
  match store {
    model.HostStore => model.OpCall(store: store, result: sync_dir_inner(path))
    else => model.OpCall(store: store, result: Err(unsupported_store(model.OpSyncDir)))
  }
}

## The real file operation implementation over XSH open-file handles. Only HostStore and HostHandle values are accepted; simulated values fail with Unsupported.
export proc host_operations() -> model.Ops {
  model.Ops(open: host_open, close: host_close, identity: host_identity, size: host_size, read: host_read, write: host_write, sync: host_sync, truncate: host_truncate, lock: host_lock, blocked: host_blocked, rename: host_rename, unlink: host_unlink, sync_dir: host_sync_dir)
}
