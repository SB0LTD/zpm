# SQL-standard feature status

This scoreboard covers the 755 records of PostgreSQL's SQL-standard feature list
(`tests/sql_conformance/postgres18_features.json`, from `sql_features.txt`). It is
measured, not estimated: each in-scope feature has probe programs in
`tests/sql_conformance/features/`, recorded from native PostgreSQL 18.7 and executed
in-process against ZPM through its PostgreSQL wire session by `contract-sql-features`.
A feature is **closed** only when all of its probes match, **partial** when some do
and **open** when none do. Parent records aggregate their subfeatures.
The machine-readable form is `tests/sql_conformance/postgres18_feature_status.json`.

## Totals

- In scope: **453** of 755 records (302 out of scope: 296 that PostgreSQL does not support, 6 reviewed deviations).
- Closed: **453**
- Partial: **0**
- Open: **0**
- Probes: 434 of 434 match native PostgreSQL 18.7.

## Per family

| Family | Records | In scope | Closed | Partial | Open | Not applicable |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| B | 44 | 2 | 2 | 0 | 0 | 42 |
| E | 107 | 106 | 106 | 0 | 0 | 1 |
| F | 199 | 162 | 162 | 0 | 0 | 37 |
| M | 25 | 0 | 0 | 0 | 0 | 25 |
| R | 3 | 0 | 0 | 0 | 0 | 3 |
| S | 50 | 14 | 14 | 0 | 0 | 36 |
| T | 190 | 121 | 121 | 0 | 0 | 69 |
| X | 137 | 48 | 48 | 0 | 0 | 89 |

## Reviewed deviations

PostgreSQL lists these as supported, but they are out of scope here:

- `B012` Embedded C: Embedded C is the ECPG client precompiler; it reaches the engine through the wire protocol.
- `E182` Host language binding: Host language binding is provided by client libraries and precompilers, not the engine.
- `F181` Multiple module support: Multiple module support concerns SQL module/ECPG compilation units, not the engine.
- `F611` Indicator data types: Indicator data types belong to embedded SQL host variables (ECPG).
- `F771` Connection management: CONNECT / SET CONNECTION / DISCONNECT are embedded SQL client statements (ECPG).
- `T627` Window framed COUNT DISTINCT: Native PostgreSQL 18.7 rejects DISTINCT in window aggregates with 0A000 although sql_features.txt lists T627; probe T627.window_count_distinct records the rejection.

## Ranked work list

Open and partial in-scope features, grouped by engine area. Areas are ordered by how
much applications use them; inside an area, partial features (closest to closing) come
first, then core families (E, F) before T, S and X. Each line names the first
mismatching probe statement, with the native PostgreSQL 18.7 response first.

## Reproducing

```
python tests/sql_conformance/verify_feature_oracle.py          # native PostgreSQL 18.x on 55491
python tests/sql_conformance/generate_feature_contract.py      # writes tests/test_sql_features.sig
sig build run-contract-sql-features -Doptimize=ReleaseSafe -j1  # or build-exe and capture stdout
python tests/sql_conformance/feature_status.py --results <ndjson>
```

The contract fails only when a probe that this scoreboard records as passing stops
passing. Newly passing probes print as improvements; rerun `feature_status.py` and
`generate_feature_contract.py` to fold them in.
