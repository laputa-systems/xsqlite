##! Fsyncs one file or directory fully. Used after publishing an atomic
##! per-file qualification receipt so a host crash cannot lose a completed row.
use fs

proc main(...argv: List[Str]) {
  if argv.len() != 1 {
    eprint "usage: fsync.xsh PATH"
    exit 2
  }
  let target = fp"{argv[0]}"
  match fs.fsync(target, durability: .Full) {
    Ok(_) => {},
    Err(error) => {
      eprint f"fsync: {target.display()}: {error.message}"
      exit 1
    },
  }
}
