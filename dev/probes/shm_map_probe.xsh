##! Evidence for the scoped shared-memory mapping primitive: fs.map_shared over a writable FsFile, byte and aligned u32 operations with memory orders, atomic and byte visibility between two mappings and the file, range, alignment and order refusals, and in-process truncation refusal while a mapping is live.

let dir = p".work/tmp/probes/shm-map"
dir.mkdir() ?? { |_| () }
let path = dir / "map.bin"
path.unlink() ?? { |_| () }

let file = fs.open_file(path, create: true)?
file.resize(4096)?
file.write_at(0, "seed")?
file.sync(durability: .Full)?

let ro = fs.open_file(path, writable: false)?
let ro_message = match fs.map_shared(ro, 4096) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert ro_message == "mapping requires a writable file handle", "read-only map refusal: " + ro_message
ro.close()?
let zero_message = match fs.map_shared(file, 0) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert zero_message == "mapping length must be greater than zero", "zero length refusal: " + zero_message
let past_end_message = match fs.map_shared(file, 8192) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert past_end_message == "mapping length exceeds the current file size", "length past file end refusal: " + past_end_message

let first = fs.map_shared(file, 4096)?
assert first.length()? == 4096, "mapping length"
first.write_at(0, b"hello")?
assert first.read_at(0, 5)? == b"hello", "write_at and read_at round trip"
assert first.read_at(4090, 6)?.hex() == "000000000000", "read_at reaches the last mapped byte"
let past_read_message = match first.read_at(4096, 1) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert past_read_message == "range exceeds the mapped length", "read past mapped length: " + past_read_message
let past_write_message = match first.write_at(4096, b"x") {
  Ok(_) => "",
  Err(e) => e.message,
}
assert past_write_message == "range exceeds the mapped length", "write past mapped length: " + past_write_message
let crossing_message = match first.write_at(4094, b"xyz") {
  Ok(_) => "",
  Err(e) => e.message,
}
assert crossing_message == "range exceeds the mapped length", "write crossing mapped end: " + crossing_message
assert first.read_at(4094, 2)?.hex() == "0000", "a refused write did not touch memory"

let unaligned_message = match first.load_u32(2, .Relaxed) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert unaligned_message == "load_u32 offset must be aligned to 4 bytes", "unaligned load_u32: " + unaligned_message
let unaligned_store_message = match first.store_u32(6, 7, .Relaxed) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert unaligned_store_message == "store_u32 offset must be aligned to 4 bytes", "unaligned store_u32: " + unaligned_store_message
let tail_message = match first.load_u32(4096, .SeqCst) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert tail_message == "range exceeds the mapped length", "load_u32 past mapped length: " + tail_message
let load_order_message = match first.load_u32(0, .Release) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert load_order_message == "load_u32 requires Relaxed, Acquire or SeqCst memory order", "load order refusal: " + load_order_message
let store_order_message = match first.store_u32(0, 1, .Acquire) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert store_order_message == "store_u32 requires Relaxed, Release or SeqCst memory order", "store order refusal: " + store_order_message
let fence_order_message = match first.fence(.Relaxed) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert fence_order_message == "fence requires Acquire, Release, AcqRel or SeqCst memory order", "fence order refusal: " + fence_order_message

first.store_u32(8, 4294967295, .Release)?
assert first.load_u32(8, .SeqCst)? == 4294967295, "full u32 round trip keeps all 32 bits"
let overflow_value = match first.store_u32(12, 4294967296, .Relaxed) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert overflow_value != "", "store_u32 refuses a value above 32 bits"
first.store_u32(12, 305419896, .Relaxed)?
assert first.load_u32(12, .Acquire)? == 305419896, "relaxed store read by an acquire load"
first.store_u32(16, 1, .SeqCst)?
first.fence(.AcqRel)?
first.fence(.SeqCst)?
assert first.load_u32(16, .Relaxed)? == 1, "fences leave the stored word intact"

let second_file = fs.open_file(path)?
let second = fs.map_shared(second_file, 4096)?
assert second.read_at(0, 5)? == b"hello", "second mapping sees the first mapping's bytes"
assert second.load_u32(8, .Acquire)? == 4294967295, "second mapping sees the atomic store"
second.store_u32(20, 77, .Release)?
second.write_at(32, b"from-second")?
assert first.load_u32(20, .Acquire)? == 77, "first mapping sees the second mapping's atomic store"
assert first.read_at(32, 11)? == b"from-second", "first mapping sees the second mapping's bytes"
assert file.read_at(0, 5)? == b"hello", "the underlying handle reads the mapped stores"

let shrink_message = match file.resize(1024) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert shrink_message == "cannot truncate a file below a live shared mapping of it", "resize below a live mapping: " + shrink_message
let write_message = match path.write(b"x") {
  Ok(_) => "",
  Err(e) => e.message,
}
assert write_message.find("cannot truncate a file below a live shared mapping of it") != null, "Path.write below a live mapping: " + write_message
let truncate_message = match path.truncate(8) {
  Ok(_) => "",
  Err(e) => e.message,
}
assert truncate_message.find("cannot truncate a file below a live shared mapping of it") != null, "Path.truncate below a live mapping: " + truncate_message
assert bytes.read_at(path, 0, 5)? == b"hello", "refused truncations left the file intact"

second.close()?
second_file.close()?
first.close()?
file.resize(1024)?
file.sync(durability: .Full)?
file.close()?
assert fs.stat(path)?.size == 1024, "after maps close, resize shrinks the file"
assert bytes.read_at(path, 0, 5)? == b"hello", "shrunk file keeps the mapped prefix"
path.unlink()?

print "shm_map_probe: fs.map_shared scoped shared mapping, ordered u32 ops, range, alignment and order refusals, cross-mapping visibility, live-map truncation refusal"
