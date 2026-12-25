let path = fp"{args[0]}"
let file = fs.open_file(path)?
match fs.set_range(file, 0, 0, .Exclusive) {
  Ok(_) => {
    print "acquired"
    fs.set_range(file, 0, 0, .Unlocked)?
  }
  Err(e) => {
    print f"blocked errno={e.errno ?? -1}"
    exit 1
  }
}
