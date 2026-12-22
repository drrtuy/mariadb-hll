# HLL: HyperLogLog data type and functions for MariaDB

The `type_hll` plugin adds approximate distinct counting to MariaDB:

- a data type `HLL` that stores a HyperLogLog sketch;
- aggregate functions that build and merge sketches;
- scalar functions that read and combine sketches.

A sketch summarizes the set of distinct values of a column in at most 12 KiB.
You can store sketches per group (per day, per customer, per partition), merge
them later and get the distinct count of the union without scanning the raw
data again.

## Installation

```sql
INSTALL SONAME 'type_hll';
```

or in the server configuration:

```ini
[mariadb]
plugin-load-add=type_hll
```

One shared library registers the data type `hll` and all functions listed
below.

## Quick start

```sql
CREATE TABLE visits (day DATE, user_id BIGINT);

-- One sketch per day
CREATE TABLE daily_users AS
  SELECT day, HLL_BUILD_AGG(user_id) AS users
  FROM visits GROUP BY day;

-- Distinct users per day
SELECT day, HLL_CARDINALITY_ROUND(users) FROM daily_users;

-- Distinct users over a whole month, from the stored sketches only
SELECT HLL_CARDINALITY_ROUND(HLL_UNION_AGG(users))
FROM daily_users
WHERE day BETWEEN '2026-10-01' AND '2026-10-31';
```

The result of `HLL_BUILD_AGG` over all rows is byte-for-byte identical to
`HLL_UNION_AGG` over sketches of any partition of these rows.

## Accuracy

The plugin uses classic HyperLogLog with precision `p = 14`
(16384 six-bit registers):

- up to 256 distinct values the count is **exact**;
- above 256 the count is an estimate with a standard error of
  `1.04 / sqrt(16384) ≈ 0.81%`. Small ranges use linear counting.

Precision is fixed; it cannot be configured.

## Functions

| Function | Kind | Result | Description |
|---|---|---|---|
| `HLL_BUILD_AGG(expr)` | aggregate | `HLL NOT NULL` | Hashes the values of `expr` and builds a sketch |
| `HLL_UNION_AGG(hll)` | aggregate | `HLL NOT NULL` | Merges sketches |
| `HLL_EMPTY()` | scalar | `HLL` | Empty sketch |
| `HLL_UNION(a, b)` | scalar | `HLL` | Merges two sketches |
| `HLL_CARDINALITY(hll)` | scalar | `DOUBLE` | Exact or estimated distinct count |
| `HLL_CARDINALITY_ROUND(hll)` | scalar | `BIGINT UNSIGNED` | `floor(HLL_CARDINALITY(hll) + 0.5)` |
| `HLL_FORMAT_VERSION(hll)` | scalar | `INT` | Version of the stored format (currently `1`) |
| `HLL_INFO(hll)` | scalar | `VARCHAR(64)` | Diagnostic summary |

`HLL_INFO()` returns one of:

```text
version=1 representation=EMPTY
version=1 representation=EXPLICIT elements=<n>
version=1 representation=FULL zero_registers=<n>
```

### NULL handling

- Both aggregates skip `NULL`. An empty input or an input of only `NULL`
  values gives `HLL_EMPTY()`, never `NULL`.
- Scalar functions return `NULL` if any argument is `NULL`. For example,
  `HLL_UNION(NULL, x)` is `NULL`.
- `HLL_CARDINALITY(HLL_EMPTY())` is `0`.

### Aggregate features

Both aggregates work with `GROUP BY`, `HAVING`, `WITH ROLLUP`, CTEs, derived
tables, prepared statements and `FILTER (WHERE ...)`:

```sql
SELECT HLL_CARDINALITY(HLL_BUILD_AGG(user_id) FILTER (WHERE country = 'DE'))
FROM visits;
```

`HLL_BUILD_AGG(DISTINCT expr)` is allowed and gives the same sketch as
`HLL_BUILD_AGG(expr)`. `HLL_UNION_AGG(DISTINCT ...)` is not supported.

Both aggregates can be used as window functions:

```sql
SELECT day,
       HLL_CARDINALITY(HLL_UNION_AGG(users) OVER (ORDER BY day
                       ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)) AS weekly
FROM daily_users;
```

A sketch cannot remove a value, so moving frames are recomputed from the
frame rows for each row. They give correct results but can be slow on large
frames. A window aggregate with `DISTINCT` is not supported.

### Function arguments

Arguments of `HLL_UNION_AGG` and of the scalar functions can be `HLL`, `NULL`
or a binary string. Binary strings are needed because user variables and
statement parameters do not keep the `HLL` type. The bytes are always
validated; an invalid value is an error:

```sql
SET @h = (SELECT HLL_BUILD_AGG(user_id) FROM visits);
SELECT HLL_CARDINALITY(@h);
```

Numbers, text and temporal values are rejected.

## Supported input types of `HLL_BUILD_AGG`

| SQL type | Notes |
|---|---|
| All integer types, `BOOLEAN` | One domain: `TINYINT 5`, `INT 5` and `BIGINT UNSIGNED 5` are the same element |
| `FLOAT`, `DOUBLE` | `-0` equals `+0`; all NaN values are one element |
| `DATE`, `TIME`, `DATETIME`, `TIMESTAMP`, `YEAR` | Fractional precision is not part of the value; `TIMESTAMP` does not depend on `@@time_zone`; zero dates are ordinary values |
| `BINARY`, `VARBINARY`, `BLOB` types, binary strings | Exact bytes |
| `UUID`, `INET4`, `INET6` | |

Each type domain has its own tag in the hash input. The same SQL value in
different domains counts as different elements: `5` and `CAST(5 AS DOUBLE)`
are two elements, and so are `INET4 '1.2.3.4'` and `INET6 '::ffff:1.2.3.4'`.
Use an explicit `CAST` when you build sketches that will be merged later
from columns of different types.

Not supported: `DECIMAL`, `BIT`, `JSON`, `ENUM`, `SET`, geometry types,
other pluggable types, and **text with a character set** (`CHAR`, `VARCHAR`,
`TEXT`). Text has no single byte form, so choose one explicitly:

```sql
SELECT HLL_BUILD_AGG(CAST(email AS BINARY)) FROM users;
```

The hash is deterministic: the same values always give the same sketch on
every server, independent of session settings. Statement-based replication
therefore rebuilds identical sketches on replicas.

## The `HLL` data type

```sql
CREATE TABLE t (id INT, h HLL);
INSERT INTO t VALUES (1, HLL_EMPTY());
INSERT INTO t SELECT 2, HLL_BUILD_AGG(user_id) FROM visits;
SELECT id, CAST(h AS HLL) FROM t;
```

- `HLL` has no length or character set attributes.
- Every value is validated when it is written: `INSERT`, `UPDATE`,
  `INSERT ... SELECT`, `LOAD DATA`, `ALTER TABLE ... MODIFY col HLL`,
  `CAST(... AS HLL)` and row-based replication. An invalid value is always an
  error, also in non-strict `sql_mode` and with `INSERT IGNORE`.
- The implicit default value is `HLL_EMPTY()`.
- `CREATE TABLE ... AS SELECT`, views, derived and temporary tables,
  `COALESCE` and `UNION` keep the `HLL` type.
- Clients receive the raw bytes as a binary string with the extended type
  name `hll`. For a lossless logical dump use `mariadb-dump --hex-blob`.

`HLL` is an opaque type. Not supported:

- comparison (`=`, `<`, ...), `MIN`, `MAX`, `GREATEST`;
- arithmetic, `SUM`, `AVG` and numeric or temporal `CAST`;
- indexes and keys of any kind.

Use the HLL functions to work with sketch values.

## Storage format

Every value starts with one header byte: format version in the high 4 bits,
representation in the low 4 bits.

| Representation | Header | Payload | Size |
|---|---|---|---|
| `EMPTY` | `0x11` | none | 1 byte |
| `EXPLICIT` | `0x12` | 1..256 distinct 64-bit hashes, ascending, big-endian | 9..2049 bytes |
| `FULL` | `0x13` | 16384 six-bit registers, packed LSB-first | 12289 bytes |

A sketch starts as `EMPTY`, becomes `EXPLICIT` with the first value and
becomes `FULL` with the 257th distinct value. The format is canonical: the
same set of values always gives the same bytes, independent of input order.

Hash function: XXH3-64 with seed `0` over a type tag plus a canonical byte
form of the value. The format version fixes the hash function, the seed,
the canonical forms, the precision and the representation thresholds.
Changing any of them requires a new format version.

## Limitations

- Precision is fixed at `p = 14`; there is no sparse representation.
- There is no import or export of `pg_hll`, ClickHouse or Redis sketches.
- There is no function to hash a value without adding it to a sketch.
- A temporal value that cannot be converted is skipped like `NULL`, without
  an error or warning.

## Building

The plugin is built outside the MariaDB server tree against an installed MariaDB plugin SDK (`find_package(mariadb-plugin)`, MDEV-40608+, MariaDB 13.2+ for Pluggable Aggregate Functions).

```bash
# Build only + run unit tests
./build.sh -c -u -t RelWithDebInfo

# Build + install into local MariaDB (keeping existing datadir)
./build.sh -n -t RelWithDebInfo

# Build packages
./build.sh -t RelWithDebInfo -p tgz
./build.sh -t RelWithDebInfo -p deb
./build.sh -t RelWithDebInfo -p rpm
```

## Source layout

| File | Content |
|---|---|
| `hll.h`, `hll.cc` | Sketch state and algorithm (add, merge, cardinality) |
| `hll_codec.h`, `hll_codec.cc` | Validation and encoding of the storage format |
| `sql_type_hll.h`, `sql_type_hll.cc` | Data type `HLL`, `CAST(... AS HLL)` |
| `item_hllfunc.h`, `item_hllfunc.cc` | Hash contract, scalar and aggregate functions |
| `plugin.cc` | Plugin declarations |
| `hll-t.cc` | Unit test of codec and algorithm |
| `mysql-test/type_hll/` | MTR suite |
| `docs/HLL_CPP_PDT_PAF_PLAN.md` | Design and specification document |

## Tests

```bash
# Unit test
./build.sh -c -u -t RelWithDebInfo

# MTR suite (after installing the plugin with ./build.sh -n -t RelWithDebInfo)
./run_mtr.sh -a
```
