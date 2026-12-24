proc depth(n: Int) -> Int {
  if n == 0 { 0 } else { 1 + depth(n - 1) }
}
let n = args[0] as Int
let r = try { depth(n) }
print (match r { Ok(v) => f"depth_ok={v}", Err(e) => f"depth_err={e.message}" })
