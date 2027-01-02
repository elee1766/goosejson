# goosejson

An idiomatic [Goose](https://aardappel.github.io/goose/) JSON library modeled on Go's two-layer **`encoding/json/jsontext`** + **`encoding/json/v2`** architecture.

## Architecture

- **`jsontext` (syntax layer)** — RFC 8259 / 7493 / 8785 syntactic JSON processing with zero knowledge of Goose structs:
  - `Kind` and value-typed `Token` enums (zero heap allocation, zero-copy `const u8[:]` string slices).
  - Zero-copy streaming `Decoder` (`peek_kind`, `read_token`, `read_value`, `skip_value`, plus direct register-cursor readers) and `Encoder` (`write_token`, `write_value`, pretty/compact formatting, HTML/JS escaping, exact shortest round-trip IEEE-754 floats with integer + 1–4 decimal fast paths and 8/4/2/1-digit Ryu fallback, `itoa`-style 2-digit integers, 8-byte SWAR + `OUT_CLASS` string checking).
  - Implicit `:` and `,` enforced by a compact container state machine (`cur_state` + `frames: u8[..128]`) with on-demand RFC 6901 JSON Pointer reconstruction on error (zero happy-path pointer overhead).
  - Lazy L1-block 64-byte SIMD + SWAR bitmask structural scanner (`jsontext/mask.goose`: `classify_block64`, `find_escaped`, `prefix_xor`, `skip_container_masked`, `is_valid_fast`) for zero-allocation full-document validation and fast container skipping without allocating a document tape or `cls` buffer, plus 8-byte SWAR + stack-chunked `simd for` for strings, whitespace, and NDJSON splitting.
  - Raw value operations: `is_valid`, `compact`, `indent`, and RFC 8785 `canonicalize` (JCS).
- **`json` (semantic layer)** — macro-free typed `marshal` / `unmarshal` over `jsontext` using Goose `const for` + `const if !has_default<A>`:
  - Plain structs unmarshal by value (`let u, err = json::unmarshal<User>(src);`), in-place (`json::unmarshal(src, ord)` for `root struct` and loop reuse), or in NDJSON batches (`json::unmarshal_lines` / multi-core `json::unmarshal_lines_par` using `par for` + `chunk_at` + `simd for`).
  - Speculative in-order `const for` struct unmarshaling directly on a zero-`cls` register cursor (`pos`), with inline `<= 7`-byte SWAR string scanning and seamless handoff to a register-cursor unordered loop on reordered, missing, extra, escaped, or duplicate keys — zero per-field `StateMachine` traffic and stackless unmarshal path.
  - Zero-copy compact marshaling directly onto Goose's bump-pointer data stack (`u8[>..]`) via direct `out: u8[>..]&` parameter hoisting (`marshal_struct_compact`) and out-of-line cold paths (`marshal_struct_general`).
  - Strict Go `json/v2` defaults: exact case-sensitive field matching, duplicate object key rejection (RFC 7493), empty slices as `[]`, strict UTF-8 & surrogate validation, and RFC 6901 JSON Pointer error reporting (`json: unmarshal /fills/0: missing required field 'tx'`).
  - Automatic required vs. optional fields via `const if !has_default<A>` (fields without `= ...` are required; defaulted fields retain their declared defaults).
  - Zero-vtable custom codecs via UFCS overloads (`json::unmarshal_json_from` / `json::marshal_json_to`), optional field rename/ignore (`json::field_name`), `json::RawValue`, `json::Nullable<T>`, enums (`variants<E>`), `omit_zero_struct_fields`, `stringify_numbers`, and `reject_unknown_members`.
  - **Parallel multi-core JSON array & NDJSON pipelines** (`json/parallel.goose`): 2-pass stackless `par for` + `chunk_at` marshalers (`marshal_array_par`, `marshal_lines_par`) and a 2-state speculative 64-byte SIMD bracket/quote prefix-scan array unmarshaler (`unmarshal_array_par`, `unmarshal_field_array_par`) that splits any single large JSON array at exact depth-0 commas and decodes directly into a flat `T[>..]`.
  - **Variable-size packed structs** (`json/packed.goose`): direct in-place unmarshaling into `u8[varint]` / `T[varint]` / `u8[]` / `T[]` fields (`unmarshal_packed_array`, `unmarshal_packed_field_array`, `unmarshal_packed_struct`) with zero capacity caps, zero heap pointers, ~2.3× smaller memory footprint than `[..C]` structs, and native `to_bytes` / `from_bytes` binary snapshots.
  - **Compact position-independent DOMs** (`json/dom.goose` & `json/tree.goose`):
    - **Linkless single-array tree (`json::Value..` / `json::Member`, `json/tree.goose`)**: uses Goose's *"trees in one array"* recursive in-place construction (`Arr { elems: Value..[] }`, `Obj { members: Member[] }`) with zero heap pointers and zero `next`/`first` links (**12.5 B/node**, `1.08×` raw JSON, `1.57×` smaller than `PackedNode`), O(1) subtree skipping, built-in `copy(subtree)` / `==`, direct `to_bytes` / zero-link `from_bytes`, `marshal_value`, and embeddable dynamic `json::Value..` fields inside typed packed structs.
    - **Linked DOMs (`json/dom.goose`)**: a zero-copy borrowed DOM (`root struct Dom` with 4-byte self-relative `DomNode&<u32>?` links and O(1) bulk drop) and a flat linked binary DOM (`PackedNode` with `PackedVal..` + `&<u32>?` links, **19.7 B/node**).

## Example

```goose
import goosejson from "elee1766/goosejson@master";

struct User {
    uid:      const u8[:] = "",     // zero-copy borrowed slice into input JSON
    tier:     u8[..16]    = "free", // inline buffer; defaults to "free" if omitted
    verified: bool        = false,
    score:    f64,                  // no default => required field
    email:    u8[>..]     = [],     // owned buffer (full \uXXXX + surrogate unescaping)
}

let u, err = json::unmarshal<User>(payload);
assert(json::is_ok(err));

let pretty, merr = json::marshal(u, json::Options {
    text: jsontext::Options { multiline: true, indent: "  ", .. },
    ..
});
```

## Testing & Conformance

Requires Goose `v2026.7+`.

```sh
./test.sh
```

Passes **100% of [`nst/JSONTestSuite`](https://github.com/nst/JSONTestSuite)** (`318 / 318` `test_parsing` cases) across `jsontext::is_valid`, `jsontext::compact`, `jsontext::read_token` + `unescape_into`, `json::unmarshal<RawValue>`, `json::dom_parse`, `json::parse_packed_dom`, and `json::parse_tree` (including `to_bytes` / `from_bytes` round-trip verification):
- **`y_*` (must accept):** `95 / 95` (0 failures)
- **`n_*` (must reject):** `188 / 188` (0 failures)
- **`i_*` (implementation-defined):** `35 / 35` (0 crashes — 10 huge-number cases accepted; 25 invalid UTF-8 / lone-surrogate / BOM / 500-deep nesting cases rejected per RFC 7493 / Go `json/v2` strict defaults)

## Benchmarks

Measured on an Intel Core i9-14900 pinned to P-core 0 (`taskset -c 0`) for single-threaded runs, timed **in-process after file read and 10 warmup iterations** (excludes process startup and file I/O): `10` timed runs × `100` iterations of a `681 KiB` nested `Order` / `User` / `Fill` / `Side` JSON array (`66.5 MiB` input / `66.3–66.5 MiB` output, `250,000` orders per run, identical checksum `499906369687000` across all full unmarshalers and `112937700` across all sparse unmarshalers).

Toolchains: Goose (`clang -O2`), `simdjson 5.6.0` (C++20 `-O3 -march=native`, `haswell` AVX2+PCLMULQDQ, with inline `std::array<Fill, 8>` / `std::array<int32_t, 8>` matching Goose's zero-malloc inline arrays), Rust `serde_json 1.0.157` (`--release`), Go `1.27.5` (`GOEXPERIMENT=jsonv2`).

### Single-Threaded Unmarshal — Ordered vs. Randomly-Shuffled Keys (`66.5 MiB/run`, `250,000` orders)

**Ordered keys** have fields in struct declaration order (typical Go/Rust/API JSON). **Randomly-shuffled keys** independently permute every `Order`, `User`, and `Fill` object's keys (`random.Random(42)`).

#### Ordered Keys

| Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| **`goosejson` (inline `u8[..C]`)** | **29.19 ± 0.71 ms** | **28.10 ms** | **2,277 MiB/s** | **3.68×** |
| `simdjson 5.6` On Demand (`o["key"]` lookup) | 33.31 ± 0.77 ms | 32.27 ms | 1,996 MiB/s | 3.23× |
| **`goosejson` (borrowed `const u8[:]`)** | **33.98 ± 1.17 ms** | **32.60 ms** | **1,956 MiB/s** | **3.16×** |
| `simdjson 5.6` DOM (parse + walk) | 47.91 ± 1.08 ms | 45.68 ms | 1,388 MiB/s | 2.24× |
| `simdjson 5.6` On Demand (`for (auto f : o)` loop) | 49.53 ± 1.04 ms | 47.90 ms | 1,342 MiB/s | 2.17× |
| Rust `serde_json 1.0.157` (`&'a str`) | 107.46 ± 6.47 ms | 101.54 ms | 619 MiB/s | 1.00× |
| Go `1.27.5` `encoding/json/v2` | 396.74 ± 16.00 ms | 380.57 ms | 168 MiB/s | 0.27× |

#### Randomly-Shuffled Keys

| Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| **`goosejson` (inline `u8[..C]`)** | **88.35 ± 3.25 ms** | **84.92 ms** | **752 MiB/s** | **1.68×** |
| `simdjson 5.6` On Demand (`for (auto f : o)` loop) | 88.97 ± 3.57 ms | 82.15 ms | 747 MiB/s | 1.66× |
| **`goosejson` (borrowed `const u8[:]`)** | **90.87 ± 2.38 ms** | **88.58 ms** | **732 MiB/s** | **1.63×** |
| `simdjson 5.6` DOM (parse + walk) | 124.82 ± 3.41 ms | 120.27 ms | 533 MiB/s | 1.19× |
| `simdjson 5.6` On Demand (`o["key"]` lookup) | 137.27 ± 2.32 ms | 133.17 ms | 484 MiB/s | 1.08× |
| Rust `serde_json 1.0.157` (`&'a str`) | 148.09 ± 6.87 ms | 142.51 ms | 449 MiB/s | 1.00× |
| Go `1.27.5` `encoding/json/v2` | 446.63 ± 15.26 ms | 424.96 ms | 149 MiB/s | 0.33× |

### Sparse Projection & Full-Document Validation (`66.5 MiB/run`, P-core 0)

**Sparse projection** decodes only `symbol` + `price` per order while skipping `side`, `qty`, `user`, `fills`, and `flags` (exercising `jsontext/mask.goose` `skip_container_masked`). **Validation** checks full RFC 8259 / 7493 validity (`jsontext::is_valid`).

| Workload & Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| Sparse (ordered) — `simdjson 5.6` On Demand* | 18.64 ± 0.75 ms | 17.80 ms | 3,566 MiB/s | 3.21× |
| **Sparse (ordered) — `goosejson` (`mask.goose`)** | **54.21 ± 1.37 ms** | **52.28 ms** | **1,226 MiB/s** | **1.10×** |
| Sparse (ordered) — Rust `serde_json 1.0.157` | 59.80 ± 2.51 ms | 56.11 ms | 1,112 MiB/s | 1.00× |
| Sparse (ordered) — Go `1.27.5` `encoding/json/v2` | 238.84 ± 8.96 ms | 231.37 ms | 278 MiB/s | 0.25× |
| Sparse (random) — `simdjson 5.6` On Demand* | 40.20 ± 1.44 ms | 37.72 ms | 1,654 MiB/s | 2.20× |
| **Sparse (random) — `goosejson` (`mask.goose`)** | **82.69 ± 3.67 ms** | **78.38 ms** | **804 MiB/s** | **1.07×** |
| Sparse (random) — Rust `serde_json 1.0.157` | 88.50 ± 1.70 ms | 86.40 ms | 751 MiB/s | 1.00× |
| Sparse (random) — Go `1.27.5` `encoding/json/v2` | 285.36 ± 9.54 ms | 271.81 ms | 233 MiB/s | 0.31× |
| Validate — `simdjson 5.6` DOM (`parser.parse`) | 33.72 ± 0.76 ms | 32.84 ms | 1,972 MiB/s | 1.66× |
| Validate — Rust `serde_json` (`IgnoredAny`) | 56.00 ± 1.06 ms | 54.23 ms | 1,187 MiB/s | 1.00× |
| **Validate — `goosejson` (`jsontext::is_valid`)** | **56.80 ± 1.96 ms** | **54.62 ms** | **1,170 MiB/s** | **0.99×** |
| Validate — Go `1.27.5` `jsontext.Value.IsValid` | 113.41 ± 2.61 ms | 110.43 ms | 586 MiB/s | 0.49× |

*(\*`simdjson` On Demand skips unread subtrees on its Stage-1 tape without validating their syntax/numbers/escapes; `goosejson`, Rust `serde_json`, and Go `json/v2` fully validate every skipped value per RFC 8259 / 7493.)*

### Single-Threaded Marshal (`66.3–66.5 MiB/run`, `250,000` orders, P-core 0)

| Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| **`goosejson::marshal_into` (reused `u8[>..]`)** | **24.15 ± 0.37 ms** | **23.51 ms** | **2,747 MiB/s** | **2.71×** |
| `simdjson 5.6` `string_builder` (handwritten `append_raw`) | 24.34 ± 1.12 ms | 23.11 ms | 2,731 MiB/s | 2.69× |
| **`goosejson::marshal` (`const for`)** | **24.93 ± 0.49 ms** | **24.25 ms** | **2,661 MiB/s** | **2.62×** |
| Rust `serde_json 1.0.157` (`to_vec`) | 65.37 ± 2.51 ms | 60.37 ms | 1,017 MiB/s | 1.00× |
| Go `1.27.5` `encoding/json/v2` | 246.38 ± 11.23 ms | 237.74 ms | 269 MiB/s | 0.27× |

### NDJSON vs. `simdjson 5.6.0` — Ordered & Random Keys (`66.5 MiB`, `250,000` orders)

In-process timing (excludes startup and file I/O), identical checksum `499906369687000`, 10 runs. Single-core runs pinned to P-core 0 (`taskset -c 0`); multi-core runs use all cores on the Intel Core i9-14900.

| Mode & Implementation | Ordered (mean / min / MiB/s) | Random Keys (mean / min / MiB/s) |
|---|---:|---:|
| **1-Core — `goosejson::unmarshal_lines` (inline, fresh)** | **28.04 ms / 27.41 ms / 2,371 MiB/s** | **88.09 ms / 85.11 ms / 755 MiB/s** |
| 1-Core — `simdjson 5.6` `iterate_many` (reused `vector`*) | 34.03 ms / 33.76 ms / 1,954 MiB/s | 88.88 ms / 85.20 ms / 748 MiB/s |
| 1-Core — `simdjson 5.6` `iterate_many` (`o["key"]` lookup) | 34.03 ms / 33.76 ms / 1,954 MiB/s | 137.11 ms / 133.32 ms / 485 MiB/s |
| **Multi-Core — `goosejson::unmarshal_lines_par` (reused, flat)** | **7.49 ms / 6.55 ms / 8.67 GiB/s** | **11.47 ms / 10.30 ms / 5.66 GiB/s** |
| **Multi-Core — `goosejson::unmarshal_lines_par` (fresh, flat)** | **12.98 ms / 11.56 ms / 5.00 GiB/s** | **18.12 ms / 16.09 ms / 3.58 GiB/s** |
| Multi-Core — `simdjson 5.6` `iterate_many` (32× `std::thread`†) | 11.84 ms / 10.71 ms / 5.48 GiB/s | 17.68 ms / 14.52 ms / 3.67 GiB/s |
| Multi-Core — `simdjson 5.6` (`SIMDJSON_THREADS_ENABLED=1`, 2T) | 28.03 ms / 26.58 ms / 2.32 GiB/s | 75.90 ms / 73.21 ms / 876 MiB/s |

*(\*For `simdjson`, the best On Demand strategy is shown per column: `o["key"]` lookup on ordered keys and single-pass `for (auto f : o)` on random keys, using a pre-allocated reused `std::vector<Order>`. †Spawns 32 `std::thread`s per run into 32 sharded vectors; `goosejson`'s `par for` + `chunk_at` reuses its runtime worker pool and writes directly into a single flat `OrderO[>..]`. Structs with integer/string/enum/bool fields run in `unmarshal_lines_par` on stock Goose `v2026.7`; structs with `f64`/`f32` fields additionally require `std::parse_flt` to be pure/stackless in Goose's stdlib.)*

### Parallel Single-Document JSON & Marshal (`66.3–66.5 MiB`, `250,000` orders, all cores)

Timed in-process over 10 runs on a single `66.5 MiB` `{"orders":[...]}` JSON document (`250,000` orders, checksum `499906369687000`):

| Workload & Implementation | Mean ± σ | Min | Throughput | Speedup vs. 1-Core |
|---|---:|---:|---:|---:|
| **Marshal — `goosejson::marshal_lines_par` (`par for` + `chunk_at`)** | **10.14 ± 1.35 ms** | **7.79 ms** | **6.39 GiB/s** | **2.63×** |
| **Marshal — `goosejson::marshal_array_par` (`par for` + `chunk_at`)** | **10.49 ± 1.75 ms** | **7.04 ms** | **6.17 GiB/s** | **2.54×** |
| Marshal (1-core) — `goosejson::marshal_into` | 26.63 ± 1.24 ms | 24.74 ms | 2.43 GiB/s | 1.00× |
| **Array Unmarshal (ordered) — `goosejson::unmarshal_field_array_par`** | **17.60 ± 2.48 ms** | **15.29 ms** | **3.69 GiB/s** | **1.70×** (`2.02×` vs. `simdjson`) |
| Array Unmarshal (ordered, 1-core) — `goosejson` inline | 29.86 ± 0.28 ms | 29.60 ms | 2.17 GiB/s | 1.00× |
| Array Unmarshal (ordered, 1-core) — `simdjson 5.6` On Demand | 35.59 ± 1.14 ms | 34.60 ms | 1.82 GiB/s | 0.84× |
| **Array Unmarshal (random) — `goosejson::unmarshal_field_array_par`** | **26.21 ± 2.48 ms** | **22.57 ms** | **2.48 GiB/s** | **3.48×** (`3.26×` vs. `simdjson`) |
| Array Unmarshal (random, 1-core) — `simdjson 5.6` On Demand (`for` loop) | 85.44 ± 2.03 ms | 82.29 ms | 778 MiB/s | 1.07× |
| Array Unmarshal (random, 1-core) — `goosejson` inline | 91.27 ± 2.28 ms | 88.27 ms | 728 MiB/s | 1.00× |

### Variable-Size Packed Structs & Compact Position-Independent DOMs (`66.5 MiB/run`, P-core 0)

Single-core runs pinned to P-core 0 (`100 × 2,500` orders, identical checksum `499906369687000`). Packed structs (`OrderP` using `u8[varint]`, `Fill[varint]`, `i32[varint]`) and `PackedNode` DOMs have zero external pointers and serialize directly via Goose's built-in `to_bytes` / verified `from_bytes`.

| Representation & Operation | Footprint | Ordered (mean / MiB/s) | Random Keys (mean / MiB/s) |
|---|---:|---:|---:|
| **`OrderP` packed JSON unmarshal (`u8[varint]` + `T[varint]`)** | **119 B/order** (`0.43×` JSON, `2.29×` smaller than `OrderO`) | **35.62 ms / 1,866 MiB/s** | 194.65 ms / 342 MiB/s |
| **`OrderP` verified binary reload (`from_bytes<OrderP[>..]>`)** | **28.4 MiB** for 250k orders | **6.82 ms / 4,163 MiB/s** *(9.75 GiB/s JSON-eq)* | — |
| `simdjson 5.6` DOM (parse + walk) | tape + string buf | 55.48 ms / 1,198 MiB/s | 121.76 ms / 546 MiB/s |
| **`json::PackedNode` DOM (`PackedVal..` + `&<u32>?`, parse + walk)** | **19 B/node** (`1.13 MiB` / 60k nodes) | **64.94 ms / 1,024 MiB/s** | **122.15 ms / 544 MiB/s** |
| **`json::PackedNode` verified binary DOM reload (`from_bytes`)** | **19 B/node** (self-relative links verified) | **50.21 ms / 2,249 MiB/s** | — |
| **`json::Dom` zero-copy borrowed DOM (`root struct`, parse + walk)** | 4-byte `&<u32>?` links, O(1) drop | **89.17 ms / 746 MiB/s** | 127.58 ms / 521 MiB/s |

### Linkless Single-Array Tree (`json::Value..`) vs. Linked DOMs (`bench/bench_tree.goose`, P-core 0)

Same `100 × 2,500` orders benchmark (`63.6 MiB/run`, `57,497` nodes/doc, bit-identical walk checksum `501889304200` and lookup checksum `104750000`, `clang -O2`):

| Representation & Operation | Footprint | Ordered (mean / MiB/s) | Random Keys (mean / MiB/s) |
|---|---:|---:|---:|
| **`json::Value..` parse + full walk** | **720 KiB** (**12.5 B/node**, `1.08×` JSON, **1.57× smaller** than `PackedNode`) | **84.53 ms / 752 MiB/s** | **142.93 ms / 445 MiB/s** |
| `json::PackedNode` parse + full walk | 1,133 KiB (19.7 B/node, `1.70×` JSON) | 91.85 ms / 693 MiB/s | 145.58 ms / 437 MiB/s |
| `json::Dom` parse + full walk | borrowed slices + 4B `&<u32>?` links | 84.39 ms / 754 MiB/s | 140.12 ms / 454 MiB/s |
| **`json::Value..` verified binary reload (`from_bytes` + walk)** | **720 KiB** (zero links to verify) | **33.70 ms / 2,038 MiB/s** (**1.69× faster**) | **81.63 ms / 841 MiB/s** (**1.57× faster**) |
| `json::PackedNode` verified binary reload (`from_bytes` + walk) | 1,133 KiB (self-relative links verified) | 56.80 ms / 1,902 MiB/s | 128.21 ms / 842 MiB/s |
| **`json::Value..` compact marshal (`marshal_value`)** | untyped DOM → JSON | **54.12 ms / 1,172 MiB/s** | **91.20 ms / 695 MiB/s** |
| `json::Value..` sparse lookup (`symbol` + `price`) | sequential `for` + O(1) subtree skip | **1.51 ms / 42.2 GiB/s** | 10.84 ms / 5.87 GiB/s |
| `json::PackedNode` sparse lookup (`symbol` + `price`) | branchless `next` link offset | **1.32 ms / 48.0 GiB/s** | **4.82 ms / 13.2 GiB/s** |
| `json::Dom` sparse lookup (`symbol` + `price`) | borrowed slices + `next` link | 1.50 ms / 42.3 GiB/s | 12.81 ms / 4.97 GiB/s |
