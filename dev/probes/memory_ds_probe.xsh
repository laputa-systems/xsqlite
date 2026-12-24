let base = bytes.zero(8)?
let base_alias = base
let patched = bytes.concat([base.slice(0, 2), bytes.from_ints([255, 255])?, base.slice(4)])?
assert base.hex() == "0000000000000000", "Bytes edit leaves original unchanged"
assert base_alias.hex() == "0000000000000000", "Bytes alias unchanged"
assert patched.hex() == "0000ffff00000000", "Bytes edit builds new buffer"
assert patched.len() == 8 and base.len() == 8, "Bytes lengths stay independent"
let sliced = base.slice(4)
assert sliced.len() == 4 and sliced.hex() == "00000000", "Bytes.slice returns owned range"

var xs = [1, 2, 3]
let xs_alias = xs
xs += [4]
assert xs.len() == 4 and xs_alias.len() == 3, "list += leaves alias unchanged"
assert xs_alias[0] == 1, "list alias content unchanged"
let pushed = xs.push(5)
assert pushed.len() == 5 and xs.len() == 4, "List.push returns new list"
xs[0] = 99
assert xs[0] == 99 and xs_alias[0] == 1, "list element assignment leaves alias unchanged"
let xs_slice = xs[1..3]
assert xs_slice.len() == 2 and xs_slice[0] == 2, "list slice is independent"

var m: Map[Int] = {}
let m_alias = m
m["a"] = 1
m["b"] = 2
assert m.len() == 2 and m_alias.len() == 0, "map set leaves alias unchanged"
assert (m.get("a") ?? -1) == 1 and (m_alias.get("a") ?? -1) == -1, "map alias value unchanged"
let m_removed = m.remove("a")
assert m_removed.len() == 1 and m.len() == 2, "Map.remove returns new map"
assert (m_removed.get("a") ?? -1) == -1, "removed key absent in new map"
assert m_alias.len() == 0, "map alias unchanged after remove"

proc build_list(n: Int) [time, error] -> Result[Int, Error] {
  let t0 = time.monotonic()?
  var out: List[Int] = []
  for i in range(n) {
    out += [i]
  }
  let t1 = time.monotonic()?
  Ok(t1 - t0)
}
proc build_list_shared(n: Int) [time, error] -> Result[Int, Error] {
  let t0 = time.monotonic()?
  var out: List[Int] = []
  for i in range(n) {
    let alias = out
    out += [i]
    if alias.len() != i { fail "shared alias mutated" }
  }
  let t1 = time.monotonic()?
  Ok(t1 - t0)
}
proc build_map(n: Int) [time, error] -> Result[Int, Error] {
  let t0 = time.monotonic()?
  var out: Map[Int] = {}
  for i in range(n) {
    out[f"k{i}"] = i
  }
  let t1 = time.monotonic()?
  Ok(t1 - t0)
}
let n1 = 1000
let n2 = 10000
let unique1 = build_list(n1)?
let unique2 = build_list(n2)?
let shared1 = build_list_shared(n1)?
let shared2 = build_list_shared(n2)?
let map1 = build_map(n1)?
let map2 = build_map(n2)?
let unique_per1 = unique1 / n1
let unique_per2 = unique2 / n2
let shared_per1 = shared1 / n1
let shared_per2 = shared2 / n2
let map_per1 = map1 / n1
let map_per2 = map2 / n2
assert unique_per2 <= unique_per1 * 4 + 1, "unique list growth is linear per appended item"
assert shared_per2 >= shared_per1 * 2, "shared list per-item cost grows with size"
assert shared_per2 > unique_per2 * 5, "shared list copies on append while unique list does not"
assert map_per2 <= map_per1 * 4 + 1, "map growth is linear per inserted item"

let exe = applet.current_exe()?
let rec_child = process.script_path()?.parent() / "helpers" / "recursion_child.xsh"
let ok_small = run.capture --text $exe $rec_child 1000
assert (ok_small.status.exit_code() ?? -99) == 0, "recursion depth 1000 succeeds"
assert ok_small.stdout.trim() == "depth_ok=1000", "recursion depth 1000 result"
let ok_limit = run.capture --text $exe $rec_child 99999
assert (ok_limit.status.exit_code() ?? -99) == 0, "recursion 99999 frames succeeds"
assert ok_limit.stdout.trim() == "depth_ok=99999", "recursion 99999 result"
let over = run.capture --text $exe $rec_child 100000
assert (over.status.exit_code() ?? -99) == 3, "recursion past call limit exits 3"
assert over.stderr.find("stack-overflow") != null, "recursion past call limit reports stack-overflow"
assert over.stderr.find("100000 calls") != null, "recursion error names call limit"

print f"memory_ds_probe: Bytes copy-per-edit, list/map COW growth unique/1000={unique_per1}ns shared/1000={shared_per1}ns shared/10000={shared_per2}ns map/1000={map_per1}ns; recursion limit 100000"
