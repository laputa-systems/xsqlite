let path = fp"{args[0]}"
let ready = fp"{args[1]}"
let file = fs.open_file(path)?
fs.set_range(file, 0, 0, .Exclusive)?
ready.write("ready")?
time.sleep(60s)?
