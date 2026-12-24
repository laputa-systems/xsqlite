##! Pure WAL and wal-index parsing, checksum, and encoding helpers for test scripts.

## A pair of 32-bit checksum words.
export type Cksum = { s1: Int, s2: Int }
## The 48-byte WalIndexHdr content of the -shm header copies.
export type WalIndexHdr = {
  i_version: Int,
  unused: Int,
  i_change: Int,
  is_init: Int,
  big_end_cksum: Int,
  sz_page_raw: Int,
  page_size: Int,
  mx_frame: Int,
  n_page: Int,
  frame_cksum0: Int,
  frame_cksum1: Int,
  salt: Bytes,
  a_cksum0: Int,
  a_cksum1: Int,
  checksum_ok: Bool,
  raw: Bytes,
}
## The 32-byte SQLite WAL file header.
export type WalFileHdr = {
  magic: Int,
  version: Int,
  page_size: Int,
  ckpt_seq: Int,
  salt: Bytes,
  cksum0: Int,
  cksum1: Int,
  big_end: Bool,
  checksum_ok: Bool,
  valid: Bool,
}
## A 24-byte WAL frame header.
export type FrameHdr = {
  pgno: Int,
  n_truncate: Int,
  salt: Bytes,
  cksum0: Int,
  cksum1: Int,
}
## One indexed WAL frame.
export type FrameInfo = {
  frame: Int,
  pgno: Int,
  n_truncate: Int,
  cksum0: Int,
  cksum1: Int,
}
## A parsed WAL file.
export type WalScan = { header: WalFileHdr, frames: List[FrameInfo] }

## Computes a SQLite WAL checksum over byte-order selected 32-bit words.
export pure checksum_words(data: Bytes, big_end: Bool, init1: Int, init2: Int) -> Cksum {
  let words = data.len() / 4
  var s1 = init1
  var s2 = init2
  var i = 0
  while i < words {
    let off1 = i * 4
    let off2 = (i + 1) * 4
    let w1 = if big_end {
      bytes.unpack_be(data, 4, off1 as UInt)?
    } else {
      bytes.unpack_le(data, 4, off1 as UInt)?
    }
    let w2 = if big_end {
      bytes.unpack_be(data, 4, off2 as UInt)?
    } else {
      bytes.unpack_le(data, 4, off2 as UInt)?
    }
    s1 = (s1 + w1 + s2).word_and(4294967295)
    s2 = (s2 + w2 + s1).word_and(4294967295)
    i += 2
  }
  Cksum(s1: s1, s2: s2)
}

## Computes the native little-endian wal-index header checksum.
export pure checksum_header(prefix40: Bytes) -> Cksum {
  checksum_words(prefix40, false, 0, 0)
}

## Compares two byte strings.
export pure eqbytes(a: Bytes, b: Bytes) -> Bool {
  a.hex() == b.hex()
}

## Parses and validates a 48-byte WalIndexHdr copy.
export pure parse_index_hdr(raw: Bytes) -> WalIndexHdr {
  let i_version = bytes.unpack_le(raw, 4, 0)?
  let unused = bytes.unpack_le(raw, 4, 4)?
  let i_change = bytes.unpack_le(raw, 4, 8)?
  let flags = bytes.unpack_le(raw, 4, 12)?
  let is_init = flags.word_and(255)
  let big_end_cksum = (flags / 256).word_and(255)
  let sz_page_raw = (flags / 65536).word_and(65535)
  let page_size = sz_page_raw.word_and(65024) + (sz_page_raw.word_and(1) * 65536)
  let mx_frame = bytes.unpack_le(raw, 4, 16)?
  let n_page = bytes.unpack_le(raw, 4, 20)?
  let frame_cksum0 = bytes.unpack_le(raw, 4, 24)?
  let frame_cksum1 = bytes.unpack_le(raw, 4, 28)?
  let salt = raw.slice(32, 8)
  let a_cksum0 = bytes.unpack_le(raw, 4, 40)?
  let a_cksum1 = bytes.unpack_le(raw, 4, 44)?
  let ck = checksum_header(raw.slice(0, 40))
  WalIndexHdr(
    i_version: i_version,
    unused: unused,
    i_change: i_change,
    is_init: is_init,
    big_end_cksum: big_end_cksum,
    sz_page_raw: sz_page_raw,
    page_size: page_size,
    mx_frame: mx_frame,
    n_page: n_page,
    frame_cksum0: frame_cksum0,
    frame_cksum1: frame_cksum1,
    salt: salt,
    a_cksum0: a_cksum0,
    a_cksum1: a_cksum1,
    checksum_ok: ck.s1 == a_cksum0 and ck.s2 == a_cksum1,
    raw: raw,
  )
}

## Encodes a 48-byte WalIndexHdr copy with a fresh checksum.
export pure encode_index_hdr(
  i_version: Int,
  i_change: Int,
  is_init: Int,
  big_end_cksum: Int,
  sz_page_raw: Int,
  mx_frame: Int,
  n_page: Int,
  frame_cksum0: Int,
  frame_cksum1: Int,
  salt: Bytes,
) -> Bytes {
  let flags = is_init + big_end_cksum * 256 + sz_page_raw * 65536
  let parts = [
    bytes.pack_le(i_version, 4)?,
    bytes.pack_le(0, 4)?,
    bytes.pack_le(i_change, 4)?,
    bytes.pack_le(flags, 4)?,
    bytes.pack_le(mx_frame, 4)?,
    bytes.pack_le(n_page, 4)?,
    bytes.pack_le(frame_cksum0, 4)?,
    bytes.pack_le(frame_cksum1, 4)?,
    salt,
  ]
  let prefix = bytes.concat(parts)
  let ck = checksum_header(prefix)
  let tail = [prefix, bytes.pack_le(ck.s1, 4)?, bytes.pack_le(ck.s2, 4)?]
  bytes.concat(tail)
}

## Encodes the encoded szPage field for a database page size.
export pure encode_sz_page(page_size: Int) -> Int {
  page_size.word_and(65024) + page_size.word_shr(16)
}

## Parses and validates a 32-byte WAL file header.
export pure parse_wal_file_hdr(raw: Bytes) -> WalFileHdr {
  let magic = bytes.unpack_be(raw, 4, 0)?
  let version = bytes.unpack_be(raw, 4, 4)?
  let page_size = bytes.unpack_be(raw, 4, 8)?
  let ckpt_seq = bytes.unpack_be(raw, 4, 12)?
  let salt = raw.slice(16, 8)
  let cksum0 = bytes.unpack_be(raw, 4, 24)?
  let cksum1 = bytes.unpack_be(raw, 4, 28)?
  let big_end = magic.word_and(1) == 1
  let ck = checksum_words(raw.slice(0, 24), big_end, 0, 0)
  let page_ok = page_size >= 512 and page_size <= 65536 and page_size.word_and(page_size - 1) == 0
  let valid = magic.word_and(4294967294) == 931071618 and version == 3007000 and page_ok
  WalFileHdr(
    magic: magic,
    version: version,
    page_size: page_size,
    ckpt_seq: ckpt_seq,
    salt: salt,
    cksum0: cksum0,
    cksum1: cksum1,
    big_end: big_end,
    checksum_ok: ck.s1 == cksum0 and ck.s2 == cksum1,
    valid: valid,
  )
}

## Parses a 24-byte WAL frame header.
export pure parse_frame_hdr(raw: Bytes) -> FrameHdr {
  FrameHdr(
    pgno: bytes.unpack_be(raw, 4, 0)?,
    n_truncate: bytes.unpack_be(raw, 4, 4)?,
    salt: raw.slice(8, 8),
    cksum0: bytes.unpack_be(raw, 4, 16)?,
    cksum1: bytes.unpack_be(raw, 4, 20)?,
  )
}

## Returns whether a newly accepted header went backwards in the same salt generation.
export pure is_backwards(
  prev_salt_hex: Str,
  prev_mx_frame: Int,
  prev_i_change: Int,
  salt_hex: Str,
  mx_frame: Int,
  i_change: Int,
) -> Bool {
  salt_hex == prev_salt_hex and (mx_frame < prev_mx_frame or i_change < prev_i_change)
}

## Returns whether an accepted wal-index header agrees with the WAL file.
export proc wal_agreement(wal_path: Path, h: WalIndexHdr) -> Result[Str, Error] {
  let st = fs.stat(wal_path)?
  if st.size < 32 {
    return Ok("short_wal_header")
  }
  let whraw = bytes.read_at(wal_path, 0, 32)?
  let wh = parse_wal_file_hdr(whraw)
  if !wh.valid {
    return Ok("invalid_wal_header")
  }
  if !wh.checksum_ok {
    return Ok("wal_header_checksum")
  }
  if !eqbytes(wh.salt, h.salt) {
    return Ok("salt_mismatch")
  }
  if wh.page_size != h.page_size {
    return Ok("page_size_mismatch")
  }
  if h.mx_frame == 0 {
    return Ok("ok")
  }
  let stride = h.page_size + 24
  let off = 32 + (h.mx_frame - 1) * stride
  if st.size < off + 24 + h.page_size {
    return Ok("wal_too_short")
  }
  let fraw = bytes.read_at(wal_path, off as UInt, 24)?
  let fh = parse_frame_hdr(fraw)
  if fh.pgno == 0 {
    return Ok("frame_pgno_zero")
  }
  if !eqbytes(fh.salt, wh.salt) {
    return Ok("frame_salt_mismatch")
  }
  if fh.n_truncate != h.n_page {
    return Ok("npage_mismatch")
  }
  if fh.cksum0 != h.frame_cksum0 or fh.cksum1 != h.frame_cksum1 {
    return Ok("framecksum_mismatch")
  }
  Ok("ok")
}

## Reads a WAL file's header and frame headers.
export proc scan_wal(wal_path: Path) -> Result[WalScan, Error] {
  let whraw = bytes.read_at(wal_path, 0, 32)?
  let wh = parse_wal_file_hdr(whraw)
  let st = fs.stat(wal_path)?
  var frames: List[FrameInfo] = []
  if wh.valid and wh.checksum_ok {
    let stride = wh.page_size + 24
    let count = (st.size - 32) / stride
    for i in range(count) {
      let off = 32 + i * stride
      let fraw = bytes.read_at(wal_path, off as UInt, 24)?
      let fh = parse_frame_hdr(fraw)
      frames += [
        FrameInfo(
          frame: i + 1,
          pgno: fh.pgno,
          n_truncate: fh.n_truncate,
          cksum0: fh.cksum0,
          cksum1: fh.cksum1,
        ),
      ]
    }
  }
  Ok(WalScan(header: wh, frames: frames))
}
