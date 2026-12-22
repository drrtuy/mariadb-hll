# HLL для MariaDB на C++ через Pluggable Data Type и Pluggable Aggregate Function

> Документ актуализирован по коду `plugin/type_hll/` ветки `MDEV-4167-hll-13.3`
> (рабочее дерево, включая незакоммиченные изменения). Пометки
> **[не реализовано]** и **[не покрыто тестами]** означают расхождение между
> планом и текущим кодом.

## 1. Цель

HyperLogLog реализован как серверный C++ plugin MariaDB `type_hll`, использующий:

- Pluggable Data Type (PDT) `HLL` для хранения скетчей;
- Pluggable Aggregate Function (PAF, `Item_sum_plugin`) для построения и
  объединения скетчей;
- native function plugin API (`MariaDB_FUNCTION_PLUGIN`) для скалярных операций;
- unit test (`hll-t.cc`) для codec и алгоритма;
- MTR для проверки типа, функций, агрегатов, оконного выполнения и репликации.

Бинарная совместимость с `pg_hll`, ClickHouse, Redis и DuckDB не требуется.
Формат компактный, канонический, версионированный и не зависит от layout
C++-структур.

## 2. Основные решения v1

Первая версия фиксирует:

- классический HyperLogLog с linear-counting correction;
- precision `p = 14` (`HLL_P`);
- `m = 2^14 = 16384` регистров (`HLL_M`);
- ширину регистра 6 бит, максимальный rank `51` (`HLL_MAX_RANK`);
- 64-битный детерминированный hash XXH3;
- один фиксированный hash seed `0`;
- одну версию канонизации SQL-входа;
- representations `EMPTY`, `EXPLICIT`, `FULL`;
- порог 256 hash-значений в `EXPLICIT` (`HLL_EXPLICIT_MAX`);
- variable-length binary storage (LONGBLOB-совместимый `Field_blob`);
- отсутствие inverse transition/removal.

Ожидаемая стандартная ошибка FULL HLL:

```text
1.04 / sqrt(2^14) ≈ 0.8125%
```

`SPARSE` representation, параметризуемая precision и HLL с разными hash
contracts не входят в v1. Они могут быть добавлены новой format version, если
измерения покажут практическую необходимость.

## 3. Выбор representations

### 3.1. `EMPTY`

Пустой скетч не содержит payload и занимает один байт version/type tag `0x11`.

### 3.2. `EXPLICIT`

До 256 уникальных значений хранятся как отсортированный массив 64-битных hash.
Это даёт:

- точную cardinality малых множеств;
- компактное значение для типичных малых групп;
- канонический порядок, не зависящий от порядка входных строк;
- простой deterministic merge.

При добавлении 257-го уникального hash состояние повышается в `FULL`. Порог 256
является частью format v1 и ограничивает EXPLICIT payload размером 2048 байт.

### 3.3. `FULL`

Содержит `16384` bit-packed шестибитных регистров:

```text
16384 * 6 / 8 = 12288 bytes
```

Merge выполняется поэлементным максимумом регистров.

### 3.4. Почему в v1 нет `SPARSE`

`pg_hll` использует `EMPTY -> EXPLICIT -> SPARSE -> FULL`, а ClickHouse
`uniqCombined` использует small exact set, medium hash table и FULL HLL.
Для первой MariaDB-версии достаточно `EMPTY -> EXPLICIT -> FULL`:

- `EXPLICIT` уже решает точность и размер малых значений;
- persisted hash table не является каноническим форматом;
- `SPARSE` добавляет bitstream format, validation и promotion rules;
- его можно добавить позже без изменения SQL API.

## 4. Persisted binary format

### 4.1. Однобайтовый header

Первый байт объединяет format version и representation:

```text
bits 7..4: format version
bits 3..0: representation
```

Значения v1:

```text
format version = 1   (HLL_FORMAT_V1)

representation (enum Hll_state::Repr):
  0 = reserved/invalid
  1 = EMPTY
  2 = EXPLICIT
  3 = FULL
  4..15 = reserved
```

Кодирование:

```cpp
tag = (format_version << 4) | representation;
```

Декодирование:

```cpp
format_version = tag >> 4;
representation = tag & 0x0f;
```

### 4.2. Почему header только один байт

Не нужны:

- magic: значение уже принадлежит PDT `HLL`;
- payload length: длина известна из BLOB container;
- header length: layout определяется format version;
- precision и register width: в v1 они фиксированы format contract;
- hash ID: hash contract также фиксирован format version;
- checksum: целостность хранения обеспечивает storage engine, а structural
  validation выполняет decoder.

Если в будущем понадобится несколько hash contracts или precision внутри одной
schema version, новая format version может ввести расширенный header.

Четырёх бит для version достаточно: даже `pg_hll` extension версии 2.21 всё ещё
использует storage schema version 1. При исчерпании диапазона одна из versions
может быть escape для extended version number.

### 4.3. Layout representations

```text
EMPTY:
  byte 0: 0x11

EXPLICIT:
  byte 0: 0x12
  bytes 1..N: sorted unique UInt64 hashes, big-endian

FULL:
  byte 0: 0x13
  bytes 1..12288: 16384 packed 6-bit registers
```

Размеры:

```text
EMPTY:    1 byte
EXPLICIT: 1 + 8 * cardinality bytes, cardinality 1..256
FULL:     12289 bytes (HLL_MAX_ENCODED_LENGTH)
```

Количество элементов `EXPLICIT` выводится из payload length. Отдельный count не
нужен.

### 4.4. Packing FULL registers

Register `i` начинается с bit offset `i * 6`. Биты регистра записываются от
младших к старшим (LSB-first); соседние регистры уплотняются без промежутков.
Для `p=14` общая длина `16384 * 6` кратна восьми, поэтому padding bits
отсутствуют.

Чтение (`read_register()` в `hll_codec.cc`):

```cpp
bit = i * 6;
byte = bit / 8; shift = bit % 8;
window = payload[byte];
if (shift > 2)                      // register spans two bytes
  window |= payload[byte + 1] << 8;
rank = (window >> shift) & 0x3f;
```

Второй байт читается только когда регистр действительно пересекает границу
байта, поэтому последний register не читает за пределами payload.

### 4.5. Что не хранится

Persisted value не содержит производные cache:

- harmonic denominator;
- количество нулевых регистров;
- histogram ranks;
- cached cardinality.

ClickHouse сериализует часть таких cache в aggregate state для быстрого
восстановления, но это связывает формат с внутренней C++-реализацией. MariaDB
PDT хранит только логическое состояние. Runtime state их тоже не кэширует:
denominator и число нулевых регистров пересчитываются при каждом вызове
`Hll_state::cardinality()` и `HLL_INFO()`.

## 5. Versioning

### 5.1. Независимые версии

Нужно различать:

- plugin version — версия shared object (`"1.0"`, `0x0100`);
- format version — layout persisted `HLL` value;
- hash contract — hash algorithm, seed и input canonicalization;
- aggregate internal state — runtime-представление PAF.

Plugin version не записывается в каждое значение. Format v1 полностью определяет
hash contract и HLL parameters.

### 5.2. Central codec

Все пути чтения и записи HLL bytes используют один codec (`hll_codec.h`):

```cpp
class Hll_codec
{
public:
  /* state == NULL: only validate. Returns true on malformed/unsupported value */
  static bool decode(const uchar *data, size_t length, Hll_state *state);
  /* out: buffer of at least HLL_MAX_ENCODED_LENGTH bytes; returns bytes written */
  static size_t encode(const Hll_state &state, uint8 target_version,
                       uchar *out);
private:
  static bool decode_v1(uint repr, const uchar *payload, size_t length,
                        Hll_state *state);
  static size_t encode_v1(const Hll_state &state, uchar *out);
};
```

`decode()` проверяет непустую длину, читает tag и dispatch-ит по version:

```cpp
switch (version)
{
case HLL_FORMAT_V1:
  return decode_v1(repr, data + 1, length - 1, state);
default:
  return true;
}
```

Codec не сообщает ошибку сам: он только возвращает `true`. Ошибку
`ER_WRONG_VALUE` ("Incorrect HLL value: '...'") выдают вызывающие стороны —
`Field_hll::store()`, `Item_hll_typecast::val_str()` и `decode_arg()` в
`item_hllfunc.cc`. Unknown version и malformed value дают одну и ту же ошибку.

`encode()` в v1 принимает только `target_version == HLL_FORMAT_V1`
(`DBUG_ASSERT`).

Algorithm code работает только с version-independent `Hll_state`. Version-specific
logic находится в `decode_v1()` / `encode_v1()`.

### 5.3. Validation v1

Decoder проверяет:

- нулевая длина отвергается;
- `EMPTY`: payload отсутствует;
- `EXPLICIT`: payload непуст, кратен 8, содержит не более 256 hashes;
- `EXPLICIT`: hashes строго возрастают и не содержат дубликатов;
- `FULL`: payload имеет ровно 12288 байт;
- каждый FULL register находится в диапазоне `0..51`;
- reserved representation отвергается;
- unknown format version (включая `0`) отвергается.

Проверки размера выполняются до чтения полей payload. Decoder не выделяет
память: `Hll_state` имеет фиксированный размер (раздел 11).

### 5.4. Upgrade policy

При появлении v2 безопасная последовательность:

1. новая версия plugin читает v1 и v2, но пишет v1;
2. обновляются все primary/replica nodes;
3. output format переключается на v2;
4. v1 decoder сохраняется для старых строк и backup.

Операции над v1 и v2 сначала декодируют оба значения, проверяют semantic
compatibility и возвращают результат в current output version. Равенство format
versions само по себе не является условием merge.

Для диагностики доступна только metadata function:

```sql
HLL_FORMAT_VERSION(hll) -> INT
```

Публичной `HLL_UPGRADE()` нет. `SELECT` не выполняет скрытый write-back.
Массовая миграция будущего format выполняется internal conversion во время
явного table rebuild/ALTER или отдельной серверной maintenance operation.

Session-level output version, подобный `pg_hll_set_output_version`, в v1 не
нужен: он усложняет statement replication и детерминизм generated expressions.

## 6. Hash contract

V1 использует XXH3-64 из bundled `mysys/xxhash.h` (подключается с
`XXH_INLINE_ALL` в `item_hllfunc.cc`) с seed `0`:

```cpp
static constexpr uint64 HLL_HASH_SEED_V1= 0;
```

Для фиксированных domains используется `XXH3_64bits_withSeed()` над буфером
`tag + canonical bytes`; для binary strings — streaming API
(`XXH3_64bits_reset_withSeed` / `update` / `digest`) над тем же логическим
входом `tag + length + bytes`, без копирования строки.

Seed не является session/plugin setting и не может изменяться без новой format
version.

Format version 1 также фиксирует canonical input encoding. Два HLL совместимы
для merge только если они построены с одинаковыми:

```text
hash contract
precision
register width
```

В v1 все три параметра фиксированы format version, поэтому любые два
корректно декодированные значения совместимы, и код отдельной проверки не
выполняет.

Изменение hash algorithm, seed или canonicalization требует новой format version.
Регистры старого sketch невозможно корректно перехешировать без исходных данных.

### 6.1. Канонизация входа v1

V1 использует typed canonical bytes: каждый hash input начинается со стабильного
однобайтового type tag. Одинаковые payload bytes разных encoding domains
считаются разными элементами множества (MTR: `HLL_BUILD_AGG(5)` и
`HLL_BUILD_AGG(CAST(5 AS DOUBLE))` дают cardinality 2).

Domain определяется один раз при `fix_length_and_dec()` функцией
`hll_input_domain()` по `real_type_handler()` аргумента (`enum class
Hll_domain`). Неподдержанный тип отвергается на этапе подготовки запроса с
`ER_ILLEGAL_PARAMETER_DATA_TYPE_FOR_OPERATION`.

Поддерживаемые domains:

- все integer types, включая `BOOLEAN` и boolean-выражения (`INT_RESULT`, кроме
  `YEAR` и `BIT`);
- `FLOAT` и `DOUBLE`;
- `DATE`, `TIME`, `DATETIME`, `TIMESTAMP`, `YEAR`;
- string types (`CHAR`, `VARCHAR`, `BINARY`, `VARBINARY`, `*BLOB`, hex literals)
  только с binary collation (`my_charset_bin`);
- PDT `UUID`, `INET4`, `INET6`.

Зафиксированные tags (`enum Hll_tag`):

```text
0x00  reserved/invalid
0x01  non-negative integer
0x02  negative integer
0x03  binary string/blob
0x04  reserved
0x05  float32
0x06  float64
0x07  reserved (BIT)
0x08  date
0x09  time
0x0a  datetime
0x0b  timestamp
0x0c  year
0x10  UUID
0x11  INET4
0x12  INET6
```

Tags `0x04`, `0x07` и диапазоны `0x0d..0x0f`, `0x13..0xff` зарезервированы.
Назначенные значения tags не могут переиспользоваться или менять смысл внутри
hash contract v1.

Canonical encodings закреплены byte-level vectors в MTR `hll_hash.test`:

- integer: единый domain для всех signed и unsigned integer types; значение
  `>= 0` (или любое значение с `unsigned_flag`) — tag `0x01` + unsigned 64-bit
  big-endian, значение `< 0` — tag `0x02` + signed 64-bit big-endian. Ширина и
  signedness типа в hash input не входят: `TINYINT 5`, `INT 5` и
  `BIGINT UNSIGNED 5` совпадают, как и при SQL-сравнении;
- binary string/blob: tag `0x03` + unsigned 64-bit byte length big-endian +
  точные bytes; `CAST('abc' AS BINARY)` и `0x616263` совпадают;
- boolean: отдельного domain нет; колонка `BOOLEAN` в MariaDB — это
  `TINYINT(1)`, а boolean-выражения кодируются как integer, поэтому
  `flag_col`, `5 > 1` и `1` совпадают;
- FLOAT: tag `0x05` + canonical IEEE-754 binary32 big-endian;
- DOUBLE: tag `0x06` + canonical IEEE-754 binary64 big-endian;
- known PDT: выделенный tag + canonical adapter payload (раздел 6.2).

Для FLOAT/DOUBLE `-0` нормализуется в `+0`, все NaN — в один canonical quiet NaN
соответствующей ширины (`0x7fc00000` / `0x7ff8000000000000`); infinities и
остальные finite bits сохраняются.

Temporal values кодируются в два шага: сначала семантическое значение
извлекается через temporal API сервера, затем записывается в собственный
фиксированный layout. Физический формат `Field` и длина `val_native()` в hash
input не попадают.

| Тип | Источник значения | Canonical encoding |
|---|---|---|
| `DATE` | `Date(thd, item, opts)` → `MYSQL_TIME` | tag `0x08` + signed 64-bit BE `P(y,mo,d,0,0,0,0)` |
| `TIME` | `Time(thd, item, opts, DATETIME_TO_TIME_DISALLOW)` → `MYSQL_TIME` | tag `0x09` + signed 64-bit BE `P(0,0,0,h,mi,s,us)`, знак из `neg` |
| `DATETIME` | `Datetime(thd, item, opts)` → `MYSQL_TIME` | tag `0x0a` + signed 64-bit BE `P(y,mo,d,h,mi,s,us)` |
| `TIMESTAMP` | `Timestamp_or_zero_datetime_native_null` | tag `0x0b` + uint8 kind + uint64 BE seconds + uint32 BE microseconds |
| `YEAR` | `val_int()` | tag `0x0c` + uint16 BE year |

`opts` для `Date`/`Time`/`Datetime` фиксированы: `TIME_INVALID_DATES` и
`TIME_FRAC_TRUNCATE`. Они не зависят от `@@sql_mode`.

`P` определяется формулой, совпадающей с серверным `pack_time()`
(`hll_packed_time()` в `item_hllfunc.cc`):

```text
P = ((((((y*13 + mo)*32 + d)*24 + h)*60 + mi)*60 + s)*1000000 + us)
    * (neg ? -1 : 1)
```

Hash contract ссылается на формулу, а не на вызов `pack_time()`: изменение
серверной функции не должно незаметно изменить hashes; расхождение ловят test
vectors.

Правила (подтверждены MTR `hll_hash.test`):

- precision в hash input не входит: `DATETIME(0)` и `DATETIME(6)`, а также
  `TIMESTAMP(0)` и `TIMESTAMP(6)` с одинаковым значением дают одинаковый hash;
- `TIMESTAMP` не проходит через `MYSQL_TIME`, поэтому hash не зависит от
  `@@time_zone`;
- `TIMESTAMP` kind: `0` — zero datetime, seconds и microseconds равны `0`;
  `1` — реальное значение;
- для `TIME` дни уже переведены в часы: валидный `Time` имеет нулевые
  `YYYYMMDD`, поэтому `TIME'-34 22:59:59'` и `TIME'-838:59:59'` совпадают;
- `DATE` в полночь, `DATETIME` и `TIMESTAMP` различаются tags;
- literal `TIMESTAMP'...'` в MariaDB имеет тип `DATETIME` и получает tag `0x0a`;
- zero date `0000-00-00` кодируется как обычное значение с нулевыми
  компонентами, в том числе при `NO_ZERO_DATE,NO_ZERO_IN_DATE`.

Значение, которое temporal API не смог преобразовать (`is_valid_*()` ложно),
обрабатывается как SQL `NULL` и пропускается без ошибки и warning.
**[не покрыто тестами]**

Tags участвуют только в XXH3 input; они не сохраняются на каждый элемент
`EXPLICIT` или `FULL`, поэтому persisted и runtime HLL state не увеличиваются.

V1 явно не поддерживает (MTR `hll_aggregate.test`):

- `DECIMAL`/`NUMERIC`, включая decimal literals (`1.5`);
- `BIT`;
- `JSON`;
- arrays, rows и collection values;
- `CHAR`, `VARCHAR`, `TEXT`, `ENUM`, `SET` и другие collatable text values;
- geometry и произвольные PDT без известного adapter;
- сам `HLL` (`HLL_BUILD_AGG(HLL_EMPTY())` отвергается).

Для текста пользователь обязан явно выбрать byte representation:

```sql
HLL_BUILD_AGG(CAST(text_value AS BINARY))
```

Неявного fallback через `Item::val_str()` нет; неподдержанный тип приводит к
`ER_ILLEGAL_PARAMETER_DATA_TYPE_FOR_OPERATION`.

### 6.2. Pluggable Data Types

V1 не хеширует произвольный PDT через `val_str()` или неверсионированные
`val_native()` bytes. Поддерживаются только PDT с явным adapter. Adapter
выбирается по имени type handler (`th->name()` равно `uuid`, `inet4` или
`inet6`) для типов, у которых `is_traditional_scalar_type()` ложно.

Adapters:

- `UUID`: tag `0x10` + 16 bytes, полученные разбором текстового значения
  (`val_str()`), то есть в порядке байтов текстовой записи RFC 4122, а не в
  порядке физического хранения MariaDB. Дефисы игнорируются; ровно 32
  hex-цифры, иначе `ER_WRONG_VALUE`;
- `INET4`: tag `0x11` + 4-byte address из `val_native()` (network byte order);
- `INET6`: tag `0x12` + 16-byte address из `val_native()` (network byte order).
  Неожиданная длина native value даёт `ER_WRONG_VALUE`.

`INET4` и `INET6` — разные domains: `INET4 '1.2.3.4'` и
`INET6 '::ffff:1.2.3.4'` дают разные hashes (MTR), хотя SQL-сравнение считает
их равными, а `UNION` и `ALTER ... MODIFY inet4_col INET6` преобразуют INET4 в
IPv4-mapped INET6. Поэтому sketch, построенный по колонке до такого `ALTER`,
нельзя корректно объединять со sketch, построенным после него: общие адреса
будут посчитаны дважды. Пользователь, которому нужна единая адресная семантика,
явно приводит значения: `HLL_BUILD_AGG(CAST(addr AS INET6))`.

Неизвестный PDT приводит к unsupported-type error. Как явный escape hatch
пользователь может передать стабильный binary cast, принимая ответственность
за его contract:

```sql
HLL_BUILD_AGG(CAST(custom_value AS BINARY))
```

Generic stable-encoding callback для PDT может быть спроектирован отдельно, но
не входит в v1.

### 6.3. Публичная граница hashing

V1 предоставляет только `HLL_BUILD_AGG(expr)`. Отдельные PDT `HLL_HASHVAL`,
scalar `HLL_HASH()` и `HLL_ADD_AGG(HLL_HASHVAL)` в v1 не реализуются.

Hashing не встроен в класс PAF: aggregate вызывает свободные функции из
`item_hllfunc.h`, пригодные для будущего scalar API без изменения hash contract:

```cpp
Hll_domain hll_input_domain(const Item *item);
bool hll_hash_item(THD *thd, Item *item, Hll_domain domain, String *buf,
                   uint64 *hash, bool *null);
```

`hll_hash_item()` возвращает `true` при ошибке (уже reported) и выставляет
`*null` для SQL `NULL`.

### 6.4. Совместимость с будущим `HLL_HASHVALUE`

Typed canonical encoding проектируется так, чтобы позднее можно было добавить:

```sql
HLL_HASH(expr) -> HLL_HASHVALUE
HLL_ADD_AGG(HLL_HASHVALUE) -> HLL
```

`HLL_HASH()` обязан вызывать тот же `hll_hash_item()` и применять type tag ровно
один раз. `HLL_ADD_AGG()` принимает готовый 64-bit hash и не добавляет новый tag
и не хеширует его повторно. Для любого поддержанного input должно выполняться:

```text
HLL_BUILD_AGG(value)
=
HLL_ADD_AGG(HLL_HASH(value))
```

включая побитно одинаковый serialized HLL result.

Если `HLL_HASHVALUE` станет persistable PDT, его native format должен включать
hash contract version и 64-bit hash, например:

```text
byte 0: hash contract version = 1
bytes 1..8: UInt64 hash, big-endian
```

При добавлении hashvalue в HLL contract version проверяется. Обычный `BIGINT` не
принимается неявно, чтобы нельзя было смешать raw values, другой hash algorithm
или другой seed.

## 7. HLL algorithm

Реализация — `Hll_state` в `hll.h` / `hll.cc`, без зависимостей от
`THD`/`Item`/`Field`.

### 7.1. Добавление hash

Для 64-битного hash (`add_to_registers()`):

1. младшие `p=14` бит выбирают register: `index = hash & (HLL_M - 1)`;
2. `tail = hash >> 14` содержит оставшиеся 50 бит;
3. для ненулевого tail `rank = my_find_first_bit(tail) + 1` (число младших
   нулевых бит + 1);
4. для нулевого tail `rank = 51`;
5. register обновляется через `max(old, rank)`.

Такое определение исключает undefined behavior при подсчёте нулей и фиксирует
совместимость register vectors между реализациями.

### 7.2. Promotion

```text
EMPTY + first hash -> EXPLICIT
EXPLICIT + existing hash -> unchanged
EXPLICIT + new hash, count < 256 -> sorted insert (lower_bound + memmove)
EXPLICIT (256) + new hash -> FULL: replay all hashes, then add the new one
FULL + hash -> register update
```

### 7.3. Merge

`Hll_state::merge(other)`:

```text
x U EMPTY = x
x U EXPLICIT = add() каждого explicit hash из other (promote при >256)
EMPTY U FULL = копия registers other
EXPLICIT U FULL = promote this в FULL, затем register-wise max
FULL U FULL = register-wise max
```

Merge коммутативен, ассоциативен и идемпотентен на уровне serialized bytes
(unit test `test_merge`), а `HLL_BUILD_AGG` полного набора побайтно совпадает с
`HLL_UNION_AGG` его частей (MTR).

### 7.4. Cardinality

```text
EMPTY -> 0
EXPLICIT -> exact element count
FULL -> HLL estimate
```

FULL использует:

```text
alpha_m = 0.7213 / (1 + 1.079 / m)
E = alpha_m * m^2 / sum(2^-register[i])
```

Если `E <= 2.5 * m` и есть пустые registers, применяется linear counting:

```text
E_linear = m * log(m / V)
```

где `V` — количество нулевых registers. Large-range correction не применяется
(64-битный hash).

`HLL_CARDINALITY()` возвращает `DOUBLE`, чтобы не терять дробную часть оценки.
`HLL_CARDINALITY_ROUND()` возвращает ближайшее целое как `BIGINT UNSIGNED`.
Округление выполняется как `floor(estimate + 0.5)`; non-finite значение или
значение `>= 2^64` приводит к ошибке `ER_DATA_OUT_OF_RANGE` (SQLSTATE 22003), а
не saturation. MTR проверяет это на FULL со всеми регистрами `51`.

## 8. Pluggable Data Type `HLL`

Тип имеет variable-length binary storage (`sql_type_hll.h` / `.cc`):

- `Type_handler_hll` наследуется от `Type_handler_long_blob`;
- `Field_hll` наследуется от `Field_blob` с 4-байтовой длиной (как `LONGBLOB`);
- charset всегда binary; `get_column_attributes()` возвращает `ATTR_NONE`,
  поэтому `HLL(10)` и `HLL CHARACTER SET ...` отвергаются;
- native value равен stable serialized HLL format;
- numeric operations запрещены.

`FixedBinTypeStorage` не используется: значение variable-length, а FULL 12 KiB
не должен становиться inline fixed-width table field.

Validation через `Hll_codec::decode()` выполняется на всех input paths:

- `Field_hll::store()` — INSERT/UPDATE, INSERT ... SELECT, LOAD DATA,
  prepared statement parameters;
- `Field_hll::get_copy_func()` / `memcpy_field_possible()` — копирование из
  не-HLL field идёт через `store()`, поэтому `ALTER TABLE ... MODIFY blob_col HLL`
  валидирует существующие строки;
- `Field_hll::unpack()` — row-based replication;
- `CAST(expr AS HLL)` (`Item_hll_typecast`).

Ошибка malformed value — всегда error, а не warning: ни non-strict
`sql_mode`, ни `INSERT IGNORE` не превращают её в warning. Для
нетранзакционных engines строки, записанные до ошибочной, остаются (MTR на
MyISAM).

Implicit default: `Field_hll::reset()` записывает `HLL_EMPTY` (`0x11`), а не
пустую строку, поэтому неявные defaults (non-strict INSERT, записи temporary
tables) всегда валидны. `make_empty_rec_reset()` использует `Field_blob::reset()`,
чтобы default record в `.frm` не содержал data pointer.

Присваивание: `Type_collection_hll::aggregate_for_result()` объединяет `HLL` с
`NULL`, `VARCHAR`, `CHAR`, `*BLOB` и hex literal в `HLL`; значение затем
валидируется в `store()`. Поэтому `COALESCE(h, h)`, `UNION ALL` и CTAS из
`HLL` сохраняют тип `HLL`.

### 8.1. Client protocol и dump/restore

PDT отдаёт raw versioned HLL bytes как binary string:

```text
protocol type: как у LONGBLOB (Type_handler_long_blob)
charset: binary (63)
extended type name: hll (Type_handler_hll::name_on_client)
```

`val_str()` не строит summary, hex или base64. Человекочитаемая диагностика
доступна только через `HLL_INFO(hll)`. Lossless logical dump выполняется
стандартным:

```bash
mariadb-dump --hex-blob database table
```

который записывает HLL как `0x...`; restore передаёт raw bytes в
`Field_hll::store()`, где codec повторно валидирует значение. Собственные
`HLL_TO_HEX()` / `HLL_FROM_HEX()` в v1 не нужны.

Protocol metadata, dump и restore **[не покрыты тестами]**. Binary round trip
через SQL проверяется в `type_hll.test` (`MD5(h)` до и после CTAS, temporary
tables, views, derived tables).

### 8.2. Comparison и indexes

V1 определяет `HLL` как opaque non-key type:

- `Type_collection_hll` возвращает `NULL` из `aggregate_for_comparison()`,
  `aggregate_for_min_max()` и `aggregate_for_num_op()`; `Type_handler_hll`
  переопределяет `Item_*_fix_length_and_dec()` для `ROUND`, `CEILING`/`FLOOR`,
  `ABS`, unary `-`, `SUM`, `AVG`, variance, `MIN`/`MAX`, `CAST AS SIGNED/
  UNSIGNED/DOUBLE/FLOAT/DECIMAL/DATE/TIME/DATETIME` через
  `Item_func_or_sum_illegal_param`. MTR проверяет отказ для `=`, `<`, `+`,
  unary `-`, `ABS`, `SUM`, `MIN`, `MAX`, `GREATEST`, `CAST AS SIGNED/DOUBLE`;
- PRIMARY, UNIQUE, обычные, FOREIGN и SPATIAL keys отвергаются с
  `ER_ILLEGAL_PARAMETER_DATA_TYPE_FOR_OPERATION ... 'KEY'`, включая
  `ALTER TABLE ... ADD KEY`; FULLTEXT отвергается сервером.

`ORDER BY`, `GROUP BY`, `DISTINCT` и `PARTITION BY` над значением `HLL`
**[не покрыты тестами]**; поведение этих путей в коде отдельно не задано.

Raw-byte comparison неверен для будущих format versions и разных
representations одного logical sketch. Semantic comparison/hash и `HLL_EQ()` не
входят в v1; операции над скетчами выполняются только HLL-функциями.

## 9. SQL API

| Function | Kind | Result | Meaning |
|---|---|---|---|
| `HLL_EMPTY()` | scalar | `HLL` | empty v1 sketch `0x11` |
| `HLL_CARDINALITY(hll)` | scalar | `DOUBLE` | exact/estimated cardinality |
| `HLL_CARDINALITY_ROUND(hll)` | scalar | `BIGINT UNSIGNED` | nearest integer cardinality |
| `HLL_UNION(a,b)` | scalar | `HLL` | merge two sketches |
| `HLL_BUILD_AGG(expr)` | PAF | `HLL NOT NULL` | hash and add raw SQL values |
| `HLL_UNION_AGG(hll)` | PAF | `HLL NOT NULL` | merge stored sketches |
| `HLL_FORMAT_VERSION(hll)` | scalar | `INT` | inspect format version |
| `HLL_INFO(hll)` | scalar | `VARCHAR(64)` latin1 | human-readable diagnostic summary |

Аргументы HLL-функций: `HLL`, `NULL` или binary-collation string. Последнее
нужно потому, что user variables и statement parameters не сохраняют тип `HLL`
и становятся `LONGBLOB`. Bytes в любом случае валидируются codec. Числа, text,
temporal values отвергаются с `ER_ILLEGAL_PARAMETER_DATA_TYPE_FOR_OPERATION`;
неверное число аргументов — `ER_WRONG_PARAMCOUNT_TO_NATIVE_FCT`.

Формат `HLL_INFO()`:

```text
version=1 representation=EMPTY
version=1 representation=EXPLICIT elements=<n>
version=1 representation=FULL zero_registers=<n>
```

### 9.1. NULL semantics

- `HLL_BUILD_AGG` пропускает SQL `NULL`;
- empty input и input только из NULL возвращают `HLL_EMPTY()`;
- `HLL_UNION_AGG` пропускает SQL `NULL`;
- empty union aggregate возвращает `HLL_EMPTY()`;
- результат обоих aggregates никогда не `NULL` (CTAS создаёт `hll NOT NULL`);
- `HLL_CARDINALITY(NULL)`, `HLL_CARDINALITY_ROUND(NULL)`,
  `HLL_FORMAT_VERSION(NULL)` и `HLL_INFO(NULL)` возвращают SQL `NULL`;
- `HLL_UNION(NULL,x)` и `HLL_UNION(x,NULL)` возвращают SQL `NULL`;
- `HLL_CARDINALITY(HLL_EMPTY())` возвращает `0`.

Это сознательно отличается от текущего `pg_hll_union_agg`, который для
полностью пустого union state может вернуть SQL NULL.

## 10. Pluggable Aggregate Functions

Оба агрегата наследуются от общего `Item_sum_hll`, который наследуется от
`Item_sum_plugin`.

Регистрация (`plugin.cc`): один `maria_declare_plugin(type_hll)` объявляет
data type plugin `hll` и восемь `MariaDB_FUNCTION_PLUGIN` — по одному на каждую
функцию из раздела 9. Builder — шаблон:

```cpp
template<class T, uint ARG_COUNT, bool AGGREGATE= false>
class Create_func_hll: public Create_native_func
{
  bool is_aggregate() const override { return AGGREGATE; }
  Item *create_native(THD *, const LEX_CSTRING *, List<Item> *) override;
  static Plugin_function *descriptor();
};
```

`create_native()` проверяет точное число аргументов; aggregates создаются из
единственного аргумента. Отдельный `CREATE AGGREGATE FUNCTION ... SONAME` не
используется.

Правила PAF, которым следует реализация:

- читать строку через `aggregation_arg(i)`, а не `args[i]`;
- реализовать `clear()`, `add_row()`, result accessors и `copy_or_same()`;
  `add()` финален в `Item_sum_plugin` и применяет `FILTER (WHERE ...)` до
  вызова `add_row()`;
- вызвать `aggr->endup()` перед выдачей результата (`Item_sum_hll::val_str()`);
- возвращать PDT через `type_handler_hll` и `val_native()`;
- не освобождать plugin references вручную;
- не разделять mutable state между Item copies: `copy_or_same()` создаёт новый
  объект, state выделяется лениво для каждого экземпляра.

`val_real()`, `val_int()`, `val_decimal()`, `get_date()` у aggregates
недостижимы: `Type_handler_hll::can_return_*()` возвращают `false`.

`FILTER (WHERE ...)` поддерживается (MTR).

### 10.1. DISTINCT

`HLL_BUILD_AGG(DISTINCT expr)` поддерживается: DISTINCT обрабатывается по
comparison semantics исходного типа `expr`, а aggregate получает replay
уникальных значений через `aggregation_arg()`. MTR подтверждает побайтное
совпадение с `HLL_BUILD_AGG(expr)`.

`HLL_UNION_AGG(DISTINCT hll)` не поддерживается и возвращает
`ER_NOT_SUPPORTED_YET` ("DISTINCT for plugin aggregate hll_union_agg()"),
поскольку PDT `HLL` в v1 не имеет equality/comparison contract. Сам union
идемпотентен, поэтому DISTINCT для него также не даёт логического выигрыша.
Build aggregate наследует `supports_distinct() == true`, union aggregate
переопределяет его в `false`.

### 10.2. Window functions

`supports_removal()` не переопределяется и остаётся `false` (значение по
умолчанию в `Item_sum`): HLL нельзя инвертировать без дополнительного state.
MariaDB window executor в этом случае пересчитывает moving frame вместо вызова
`remove()`.

Следовательно (MTR `hll_aggregate.test`):

- unbounded/running frames поддерживаются;
- moving frames поддерживаются корректным rescan и побайтно совпадают с
  `HLL_BUILD_AGG` по тем же строкам, но могут иметь существенно худшую
  сложность;
- plugin не реализует приблизительный или некорректный `remove()`;
- window над grouped derived table работает (default record temporary table
  содержит валидный `HLL_EMPTY`);
- plugin aggregate с `DISTINCT` как window function запрещён executor с
  `ER_NOT_SUPPORTED_YET`.

## 11. Runtime aggregate state

Runtime state не равен persisted format. В v1 это одна структура
фиксированного размера для всех representations:

```cpp
class Hll_state
{
public:
  enum Repr { EMPTY= 1, EXPLICIT= 2, FULL= 3 };
  Repr repr;
  uint n_explicit;                           // valid when repr == EXPLICIT
  uint64 explicit_hashes[HLL_EXPLICIT_MAX];  // sorted, unique
  uint8 regs[HLL_M];                         // valid when repr == FULL
  ...
};
```

- explicit hashes — отсортированный массив на 256 элементов;
- FULL — unpacked byte-per-register массив на 16384 байт;
- cached denominator/zero count отсутствуют;
- размер ≈ 18.4 KB независимо от representation.

State выделяется лениво на `thd->mem_root` (`alloc_state()` / `lazy_state()`);
`cleanup()` сбрасывает указатель, и следующее выполнение выделяет новый state. `HLL_UNION_AGG` держит два state: накопитель и
буфер декодированного аргумента. Скалярные функции держат один или два state
на Item.

Final result всегда проходит через `Hll_codec::encode()` и становится
canonical. Никакие STL/container bytes не сериализуются напрямую в PDT.

ClickHouse aggregate states сериализуют internal container discriminator,
hash-table state и HLL cache без HLL-specific version tag. Это допустимо для
implementation-specific `AggregateFunction(...)`, но не подходит для
самостоятельного MariaDB PDT.

## 12. Plugin layout

```text
plugin/type_hll/
+-- CMakeLists.txt
+-- hll.h              # Hll_state, constants, algorithm
+-- hll.cc
+-- hll_codec.h        # Hll_codec, persisted format v1
+-- hll_codec.cc
+-- hll-t.cc           # unit test (codec, promotion, packing, merge, accuracy)
+-- sql_type_hll.h     # Type_handler_hll, Type_collection_hll, Field_hll,
+-- sql_type_hll.cc    #   Item_hll_typecast
+-- item_hllfunc.h     # hash contract, scalar functions, aggregates
+-- item_hllfunc.cc
+-- plugin.cc          # plugin declarations, Create_func_hll
+-- mysql-test/type_hll/
    +-- suite.pm
    +-- suite.opt               # --plugin-load-add=$TYPE_HLL_SO
    +-- type_hll.test/.result   # PDT
    +-- hll_function.test/.result
    +-- hll_aggregate.test/.result
    +-- hll_hash.test/.result   # hash contract vectors
    +-- type_hll_rpl.test/.result        # row-based replication
    +-- type_hll_rpl_stmt.test/.result   # statement-based replication
```

Запланированные `hll_version.test` и `hll_negative.test` не созданы: negative
codec cases находятся в `type_hll.test` и `hll-t.cc`, проверка unknown version —
в `hll_function.test`.

`CMakeLists.txt` собирает `type_hll` как `MODULE_ONLY RECOMPILE_FOR_EMBEDDED`.
При `WITH_UNIT_TESTS` `hll.cc` и `hll_codec.cc` дополнительно собираются в
convenience library `hll_core`, с которой линкуется unit test `hll-t`.

Один `type_hll.so` регистрирует PDT и все scalar/aggregate functions.
Установка:

```sql
INSTALL SONAME 'type_hll';
```

## 13. Tests

### 13.1. Codec vectors

Закреплены exact bytes (`hll-t.cc`, `type_hll.test`, `hll_hash.test`):

- empty value `0x11`;
- explicit values с 1, 2 и 256 hashes;
- promotion 256 -> 257, включая равенство promoted FULL и FULL, построенного
  напрямую;
- FULL register packing на границах байтов и последнего register;
- rank для нулевого tail (`51`);
- fixed SQL input -> canonical bytes -> XXH3 hash для всех domains;
- merge outputs;
- v1 round trip.

### 13.2. Negative codec tests

Проверено (`hll-t.cc`, `type_hll.test`):

- zero-length value;
- unknown version и version `0`;
- reserved representations `0` и `4`;
- EMPTY с payload;
- EXPLICIT без payload и с некратной восьми длиной;
- EXPLICIT с duplicate/descending hashes;
- EXPLICIT с более чем 256 hashes;
- FULL короче и длиннее 12288 байт;
- register вне диапазона `0..51`;
- unsupported SQL input types (`hll_aggregate.test`).

### 13.3. PDT tests

Проверено (`type_hll.test`, `type_hll_rpl*.test`):

- `CREATE TABLE t(h HLL)`, `SHOW CREATE TABLE`, `information_schema.columns`;
- отказ от LENGTH и CHARACTER SET attributes;
- INSERT/SELECT/NULL и binary round trip;
- CTAS из scalar, `CAST AS HLL`, `COALESCE`, `UNION ALL` и aggregate results
  сохраняет `HLL`;
- temporary tables, derived tables, views, prepared statements;
- malformed input отвергается в INSERT, UPDATE, INSERT IGNORE, non-strict mode,
  INSERT ... SELECT, LOAD DATA, ALTER из BLOB, CAST и prepared parameters;
- row-based и statement-based replication round trip;
- numeric operations, comparison и keys отклоняются.

**[не покрыто тестами]**:

- plugin unload блокируется persistent/active references;
- protocol metadata, `mariadb-dump --hex-blob` и restore;
- `ORDER BY` / `GROUP BY` / `DISTINCT` / `PARTITION BY` по `HLL`.

### 13.4. PAF tests

Проверено (`hll_aggregate.test`):

- GROUP BY, HAVING, ROLLUP, CTE и derived materialization;
- empty input и all-NULL input;
- `DISTINCT` replay и отказ `HLL_UNION_AGG(DISTINCT ...)`;
- `FILTER (WHERE ...)`;
- prepared statement re-execution;
- CTAS/INSERT SELECT с результатом `HLL`;
- `HLL_BUILD_AGG` полного набора совпадает с union его частей;
- running и moving window frames, отказ DISTINCT в window;
- unsupported input types.

Merge идемпотентен, коммутативен и ассоциативен — проверено в `hll-t.cc`.
Значения разных versions невозможно проверить, пока существует только v1;
unknown version отвергается.

### 13.5. Statistical tests

Для cardinalities 10, 100, 256 проверяется точный `EXPLICIT` результат (MTR).
Для 1K, 10K, 30K, 50K, 80K, 100K (MTR) и 1K, 10K, 100K, 1M (`hll-t.cc`)
проверяется относительная ошибка меньше `4 * 0.8125%` на фиксированных
deterministic inputs. Тесты не требуют одного хрупкого estimate, кроме
специально зафиксированных algorithm vectors.

## 14. Этапы реализации

1. Зафиксировать byte-level v1 specification и hash seed — выполнено.
2. Написать codec unit tests и failing malformed-input cases — выполнено.
3. Реализовать `EMPTY`, `EXPLICIT`, `FULL`, add, merge и cardinality — выполнено.
4. Реализовать variable-length PDT и validation на всех input paths — выполнено.
5. Добавить scalar functions — выполнено.
6. Добавить `HLL_BUILD_AGG` и `HLL_UNION_AGG` через PAF — выполнено.
7. Добавить MTR для PDT, PAF, window, binlog и lifecycle — выполнено, кроме
   plugin lifecycle и dump/restore (раздел 13.3).
8. Запустить debug/release build, MTR и ASan/UBSan — статус по коду не
   определяется.

## 15. Критерии готовности

Реализация готова, когда:

- empty HLL занимает один байт — выполнено;
- малая cardinality до 256 считается точно — выполнено;
- FULL занимает 12289 байт вместе с header — выполнено;
- persisted format не содержит C++ layout или derived cache — выполнено;
- decoder централизован и отвергает malformed/unknown values — выполнено;
- PAF возвращает настоящий PDT через `val_native()` — выполнено;
- CTAS, prepared statements, DISTINCT, binlog и plugin lifetime покрыты MTR —
  выполнено, кроме plugin lifetime;
- version, representation, bit packing, hash contract и promotion threshold
  закреплены test vectors — выполнено;
- rolling-upgrade policy не требует автоматической перезаписи таблиц —
  выполнено (v1 не делает write-back).

## 16. Явные non-goals v1

В первую версию не входят:

- import/export binary format `pg_hll`;
- совместимость с ClickHouse aggregate states;
- PDT `HLL_HASHVALUE` и отдельный prehashed aggregate API;
- произвольные PDT без явного canonical adapter;
- `SPARSE` representation и параметризуемая precision;
- comparison, indexes и partitioning по `HLL`.
