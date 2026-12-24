let p = fp"{args[0]}"
let shared = args.len() > 1 and args[1] == "shared"
match fs.lock(p, shared: shared, nonblocking: true) {
  Ok(held) => {
    print "acquired"
    fs.unlock(held)?
  }
  Err(e) => {
    print f"blocked errno={e.errno ?? -1}"
    exit 1
  }
}
