let p = fp"{args[0]}"
let magic = bytes.read_at(p, 0, 4)?
assert magic.hex() == "57414c31", "shared file magic visible to child"
let _ = bytes.write_at(p, 8, bytes.from_text("child"))?
print "shm_child ok"
