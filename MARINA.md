The `type_hll` plugin adds approximate distinct counting to MariaDB: a column type `HLL` that stores a HyperLogLog sketch, plus aggregate and scalar functions to build, merge and read those sketches.

A sketch summarizes the set of distinct values of a column in at most 12 KiB. Store one sketch per group — per day, per customer, per region — and later merge them to get the distinct count of any union, without rescanning the raw rows. Counts are exact up to 256 distinct values, then a HyperLogLog estimate with a standard error of `1.04/√16384 ≈ 0.81%` (precision `p = 14`, fixed). Hashing is deterministic, so statement-based replication rebuilds identical sketches on replicas.

For the design story, see the blog post: [What MariaDB's plugin API can carry: the HyperLogLog case](https://mariadb.org/what-mariadbs-plugin-api-can-carry-the-hyperloglog-case/).

# INSTALL

```sql
MariaDB > INSTALL SONAME 'type_hll';
```

Confirmation:

```sql
MariaDB > SELECT plugin_name, plugin_type, plugin_library, plugin_description,
plugin_author FROM information_schema.PLUGINS WHERE plugin_library LIKE 'type_hll.so';
+-----------------------+-----------+----------------+---------------------------------------+---------------+
| plugin_name           | plugin_type | plugin_library | plugin_description                  | plugin_author |
+-----------------------+-----------+----------------+---------------------------------------+---------------+
| hll                   | DATA TYPE | type_hll.so    | Data type HLL (HyperLogLog sketch)    | drrtuy        |
| hll_empty             | FUNCTION  | type_hll.so    | Function HLL_EMPTY()                  | drrtuy        |
| hll_cardinality       | FUNCTION  | type_hll.so    | Function HLL_CARDINALITY()            | drrtuy        |
| hll_cardinality_round | FUNCTION  | type_hll.so    | Function HLL_CARDINALITY_ROUND()      | drrtuy        |
| hll_union             | FUNCTION  | type_hll.so    | Function HLL_UNION()                  | drrtuy        |
| hll_format_version    | FUNCTION  | type_hll.so    | Function HLL_FORMAT_VERSION()         | drrtuy        |
| hll_info              | FUNCTION  | type_hll.so    | Function HLL_INFO()                   | drrtuy        |
| hll_build_agg         | FUNCTION  | type_hll.so    | Aggregate function HLL_BUILD_AGG()    | drrtuy        |
| hll_union_agg         | FUNCTION  | type_hll.so    | Aggregate function HLL_UNION_AGG()    | drrtuy        |
+-----------------------+-----------+----------------+---------------------------------------+---------------+
9 rows in set (0.002 sec)
```

# USAGE

Basic usage — a daily rollup table that stores one sketch per day:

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

The result of `HLL_BUILD_AGG` over all rows is byte-for-byte identical to `HLL_UNION_AGG` over sketches of any partition of these rows.

## The `HLL` data type

A column of type `HLL` stores one sketch. It has no length or character set attributes, and its implicit default value is `HLL_EMPTY()`.

```sql
CREATE TABLE daily_users (
  day   DATE NOT NULL,
  users HLL NOT NULL,
  PRIMARY KEY (day)
);
```

- Every value is validated when written (`INSERT`, `UPDATE`, `INSERT ... SELECT`, `LOAD DATA`, `ALTER TABLE ... MODIFY col HLL`, `CAST(... AS HLL)`, row-based replication). An invalid value is always an error, even in non-strict `sql_mode` and with `INSERT IGNORE`.
- `CREATE TABLE ... AS SELECT`, views, derived and temporary tables, `COALESCE` and `UNION` keep the `HLL` type.
- Clients receive the raw bytes as a binary string with the extended type name `hll`. For a lossless logical dump use `mariadb-dump --hex-blob`.
- `HLL` is opaque: comparison, `MIN`/`MAX`/`GREATEST`, arithmetic, `SUM`/`AVG`, numeric or temporal `CAST`, and indexes of any kind are rejected.

## Aggregate functions

### HLL_BUILD_AGG(expr)

Hashes the values of `expr` and builds a sketch (`HLL NOT NULL`). `NULL` inputs are skipped; an empty or all-`NULL` input gives `HLL_EMPTY()`, never `NULL`.

```sql
INSERT INTO daily_users
SELECT day, HLL_BUILD_AGG(user_id) FROM visits GROUP BY day;
```

### HLL_UNION_AGG(hll)

Merges stored sketches into one (`HLL NOT NULL`). `NULL` sketches are skipped.

```sql
SELECT HLL_CARDINALITY_ROUND(HLL_UNION_AGG(users))
  FROM daily_users
 WHERE day BETWEEN '2026-10-01' AND '2026-10-31';
```

Both aggregates work with `GROUP BY`, `HAVING`, `WITH ROLLUP`, CTEs, derived tables, prepared statements and `FILTER (WHERE ...)`:

```sql
SELECT HLL_CARDINALITY(HLL_BUILD_AGG(user_id) FILTER (WHERE country = 'DE'))
  FROM visits;
```

Both can also be used as window functions. A sketch cannot remove a value, so moving frames are recomputed per row (correct, but slower on large frames):

```sql
SELECT day,
       HLL_CARDINALITY(HLL_UNION_AGG(users) OVER (ORDER BY day
                       ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)) AS weekly
  FROM daily_users;
```

`HLL_BUILD_AGG(DISTINCT expr)` is allowed and gives the same sketch as `HLL_BUILD_AGG(expr)`. `HLL_UNION_AGG(DISTINCT ...)` is not supported.

## Scalar functions

Arguments of the scalar functions (and of `HLL_UNION_AGG`) can be `HLL`, `NULL` or a binary string — binary strings are needed because user variables and statement parameters do not keep the `HLL` type. The bytes are always validated; numbers, text and temporal values are rejected.

### HLL_EMPTY()

Returns an empty sketch (`HLL`, one byte `0x11`).

```sql
SELECT HLL_CARDINALITY(HLL_EMPTY());
-- 0
```

### HLL_UNION(a, b)

Merges two sketches (`HLL`). Returns `NULL` if either argument is `NULL`.

```sql
SELECT HLL_CARDINALITY(HLL_UNION(
         HLL_BUILD_AGG(user_id) FILTER (WHERE day = '2026-10-01'),
         HLL_BUILD_AGG(user_id) FILTER (WHERE day = '2026-10-02')))
  FROM visits;
```

### HLL_CARDINALITY(hll)

Exact or estimated distinct count as `DOUBLE`. Returns `NULL` for a `NULL` argument.

```sql
SELECT HLL_CARDINALITY((SELECT HLL_BUILD_AGG(n) FROM (SELECT 1 n UNION SELECT 2 UNION SELECT 3) s));
-- 3
```

### HLL_CARDINALITY_ROUND(hll)

Nearest integer distinct count as `BIGINT UNSIGNED`: `floor(HLL_CARDINALITY(hll) + 0.5)`.

```sql
SELECT HLL_CARDINALITY_ROUND(users) FROM daily_users WHERE day = '2026-10-01';
-- 41234
```

### HLL_INFO(hll)

Human-readable summary (`VARCHAR(64)`), one of:

```text
version=1 representation=EMPTY
version=1 representation=EXPLICIT elements=<n>
version=1 representation=FULL zero_registers=<n>
```

```sql
SELECT HLL_INFO(HLL_BUILD_AGG(user_id)) FROM visits;
-- version=1 representation=FULL zero_registers=16115
```

### HLL_FORMAT_VERSION(hll)

Version of the stored format as `INT` (currently `1`). Returns `NULL` for a `NULL` argument.

```sql
SELECT HLL_FORMAT_VERSION(users) FROM daily_users LIMIT 1;
-- 1
```

## Supported input types of `HLL_BUILD_AGG`

| SQL type | Notes |
|---|---|
| All integer types, `BOOLEAN` | One domain: `TINYINT 5`, `INT 5` and `BIGINT UNSIGNED 5` are the same element |
| `FLOAT`, `DOUBLE` | `-0` equals `+0`; all NaN values are one element |
| `DATE`, `TIME`, `DATETIME`, `TIMESTAMP`, `YEAR` | Fractional precision is not part of the value; `TIMESTAMP` does not depend on `@@time_zone`; zero dates are ordinary values |
| `BINARY`, `VARBINARY`, `BLOB` types, binary strings | Exact bytes |
| `UUID`, `INET4`, `INET6` | |

Each type domain has its own tag in the hash input. The same SQL value in different domains counts as different elements: `5` and `CAST(5 AS DOUBLE)` are two elements, and so are `INET4 '1.2.3.4'` and `INET6 '::ffff:1.2.3.4'`. Text with a character set (`CHAR`, `VARCHAR`, `TEXT`), `DECIMAL`, `BIT`, `JSON`, `ENUM`, `SET`, geometry and other pluggable types are not supported; choose a byte form explicitly:

```sql
SELECT HLL_BUILD_AGG(CAST(email AS BINARY)) FROM users;
```
