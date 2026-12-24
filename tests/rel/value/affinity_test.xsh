use src.contracts.value
use src.contracts.failure
use src.rel.value.affinity

test affinity_substrings_follow_sqlite_rules { |_|
  assert affinity.affinity_from_declared_type(b"") == value.BlobAffinity, "no declared type is BLOB affinity"
  assert affinity.affinity_from_declared_type(b"INT") == value.IntegerAffinity, "INT is integer affinity"
  assert affinity.affinity_from_declared_type(b"varchar(255)") == value.TextAffinity, "VARCHAR contains CHAR"
  assert affinity.affinity_from_declared_type(b"BLOB") == value.BlobAffinity, "BLOB is blob affinity"
  assert affinity.affinity_from_declared_type(b"REAL") == value.RealAffinity, "REAL is real affinity"
  assert affinity.affinity_from_declared_type(b"DOUBLE PRECISION") == value.RealAffinity, "DOUB is real affinity"
  assert affinity.affinity_from_declared_type(b"NUMERIC") == value.NumericAffinity, "unmatched types default to numeric"
  assert affinity.affinity_from_declared_type(b"CHARINT") == value.IntegerAffinity, "INT wins and stops scanning"
  assert affinity.affinity_from_declared_type(b"TEXTBLOB") == value.TextAffinity, "BLOB does not override TEXT"
}

test storage_affinity_converts_values { |_|
  assert affinity.apply_for_storage(value.TextAffinity, value.SqlInt(12)) == value.SqlText(b"12"), "text affinity stringifies integers"
  assert affinity.apply_for_storage(value.TextAffinity, value.SqlBlob(b"12")) == value.SqlBlob(b"12"), "text affinity leaves blobs alone"
  assert affinity.apply_for_storage(value.NumericAffinity, value.SqlText(b"48.00")) == value.SqlInt(48), "numeric affinity folds integral text to integer"
  assert affinity.apply_for_storage(value.NumericAffinity, value.SqlText(b"12abc")) == value.SqlText(b"12abc"), "numeric affinity requires the whole string"
  assert affinity.apply_for_storage(value.RealAffinity, value.SqlInt(2)) == value.SqlReal(2.0), "real affinity converts integers to real"
  assert affinity.apply_for_storage(value.NumericAffinity, value.SqlReal(2.0)) == value.SqlInt(2), "numeric affinity folds integral reals to integer"
}

test strict_checks_accept_matching_types { |_|
  assert affinity.strict_check(b"INTEGER", value.SqlText(b"12")) == Ok(value.SqlInt(12)), "strict INTEGER accepts lossless text"
  assert affinity.strict_check(b"REAL", value.SqlInt(2)) == Ok(value.SqlReal(2.0)), "strict REAL converts integers"
  let wrong = affinity.strict_check(b"INTEGER", value.SqlText(b"12.5"))
  assert wrong is Err(failure.DbError.Constraint {kind: failure.DatatypeConstraint, ..}), "a fraction fails strict INTEGER with DatatypeConstraint"
  let text_reject = affinity.strict_check(b"BLOB", value.SqlText(b"x"))
  assert text_reject is Err(failure.DbError.Constraint {kind: failure.DatatypeConstraint, ..}), "strict BLOB rejects text"
  assert affinity.strict_check(b"ANY", value.SqlText(b"x")) == Ok(value.SqlText(b"x")), "strict ANY accepts anything"
}

test cast_follows_affinity_names { |_|
  assert affinity.cast_value(value.SqlText(b"12abc"), b"INTEGER") == Ok(value.SqlInt(12)), "cast integer uses the numeric prefix"
  assert affinity.cast_value(value.SqlText(b"12.5abc"), b"REAL") == Ok(value.SqlReal(12.5)), "cast real uses the numeric prefix"
  assert affinity.cast_value(value.SqlText(b"12.5"), b"NUMERIC") == Ok(value.SqlReal(12.5)), "cast numeric keeps a fraction"
  assert affinity.cast_value(value.SqlText(b"abc"), b"NUMERIC") == Ok(value.SqlInt(0)), "cast numeric maps non-numeric text to zero"
  assert affinity.cast_value(value.SqlInt(12), b"TEXT") == Ok(value.SqlText(b"12")), "cast text stringifies an integer"
  assert affinity.cast_value(value.SqlText(b"12"), b"BLOB") == Ok(value.SqlBlob(b"12")), "cast blob takes the text bytes"
  assert affinity.cast_value(value.SqlBlob(b"12"), b"TEXT") == Ok(value.SqlText(b"12")), "cast text takes the blob bytes"
  assert affinity.cast_value(value.SqlNull, b"INTEGER") == Ok(value.SqlNull), "NULL stays NULL through cast"
}
