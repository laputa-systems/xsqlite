##! SQL values, storage classes, affinities and collations shared by every engine module.

## One SQL value. SqlText holds raw UTF-8 database bytes, which SQLite does not require to be valid.
export enum Value { SqlNull, SqlInt(Int), SqlReal(Float), SqlText(Bytes), SqlBlob(Bytes) }

## Column or expression affinity. NoAffinity applies no conversion; BlobAffinity is the declared-type rule for BLOB or no type.
export enum Affinity { NoAffinity, BlobAffinity, TextAffinity, NumericAffinity, IntegerAffinity, RealAffinity }

## Built-in collating sequences.
export enum Collation { Binary, NoCase, RTrim }

## The outcome of a three-valued logical expression.
export enum Truth { IsTrue, IsFalse, IsUnknown }
