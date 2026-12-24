##! Cell payload assembly across overflow chains. The chain is bounded by the declared payload size and by the snapshot page count; cycles, early ends, extra pages and out-of-range pages are typed Corrupt, and a payload over the caller's max_payload limit fails TooBig before any allocation or page read.

use src.contracts.failure
use src.contracts.page as page
use src.storage.codec.page as pagecodec
use src.storage.tree.source

## Assembles the full payload for a cell by appending overflow pages to local_payload; refuses payload_size over max_payload before allocating or reading.
export proc assemble_payload(snapshot: page.Snapshot, page_number: Int, payload_size: Int, local_payload: Bytes, overflow_page: Int?, max_payload: Int) -> Result[Bytes, failure.DbError] {
  if max_payload < 0 {
    return Err(failure.DbError.Range(message: "maximum payload size must not be negative"))
  }
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"negative payload size {payload_size}"))
  }
  if payload_size > max_payload {
    return Err(failure.DbError.TooBig(message: f"payload size {payload_size} exceeds limit {max_payload}"))
  }
  let local_len = local_payload.len()
  if local_len > payload_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"local payload {local_len} exceeds declared payload size {payload_size}"))
  }
  if local_len == payload_size {
    if overflow_page != null {
      return Err(failure.DbError.Corrupt(page: page_number, message: "local payload covers the declared size but still links to an overflow page"))
    }
    return Ok(local_payload)
  }
  let usable_size = snapshot.format.usable_size
  if usable_size < 480 or usable_size > snapshot.format.page_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"usable size {usable_size} is invalid for payload assembly"))
  }
  let capacity = usable_size - 4
  let remaining_initial = payload_size - local_len
  let max_pages = (remaining_initial + capacity - 1) / capacity
  if overflow_page == null {
    return Err(failure.DbError.Corrupt(page: page_number, message: "overflow chain is missing"))
  }
  var chunks: List[Bytes] = [local_payload]
  var collected = local_len
  var next_page = overflow_page ?? 0
  var seen: Map[Bool] = {}
  var steps = 0
  while collected < payload_size {
    steps += 1
    if steps > max_pages {
      return Err(failure.DbError.Corrupt(page: page_number, message: "overflow chain is longer than the declared payload size"))
    }
    let current = next_page
    if current < 1 or current > snapshot.page_count {
      return Err(failure.DbError.Corrupt(page: current, message: f"overflow page {current} is outside 1..{snapshot.page_count}"))
    }
    let key = f"{current}"
    match seen.get(key) {
      Ok(_) => { return Err(failure.DbError.Corrupt(page: current, message: f"overflow chain revisits page {current}")) }
      Err(_) => {}
    }
    seen[key] = true
    let image = source.read_page(snapshot, current)?
    let decoded = pagecodec.decode_overflow_page(image, current, usable_size)?
    let remaining = payload_size - collected
    let take = if decoded.data.len() < remaining { decoded.data.len() } else { remaining }
    if take <= 0 {
      return Err(failure.DbError.Corrupt(page: current, message: "overflow page holds no data for the declared payload"))
    }
    chunks += [decoded.data[..take]]
    collected += take
    if collected == payload_size {
      if decoded.next_page != 0 {
        return Err(failure.DbError.Corrupt(page: current, message: "overflow chain has extra pages past the declared payload size"))
      }
    } else {
      if decoded.next_page == 0 {
        return Err(failure.DbError.Corrupt(page: current, message: "overflow chain ends before the declared payload size"))
      }
      next_page = decoded.next_page
    }
  }
  let full = bytes.concat(chunks)
  if full.len() != payload_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"assembled payload has {full.len()} bytes, expected {payload_size}"))
  }
  Ok(full)
}
