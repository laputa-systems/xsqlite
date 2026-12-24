let lp = fp"{args[0]}"
let ready = fp"{args[1]}"
with held = fs.lock(lp)? {
  ready.write("ready")?
  time.sleep(60s)?
}
