# goosejson

An idiomatic [Goose](https://aardappel.github.io/goose/) JSON library modeled on Go's two-layer **`encoding/json/jsontext`** + **`encoding/json/v2`** architecture.

## Architecture

- **`jsontext` (syntax layer)** — RFC 8259 / 7493 / 8785 syntactic JSON processing with zero knowledge of Goose structs:
  - `Kind` and value-typed `Token` enums (zero heap allocation, zero-copy `const u8[:]` string slices).
  - Zero-copy streaming `Decoder` (`peek_kind`, `read_token`, `read_value`, `skip_value`, plus direct register-cursor readers) and `Encoder` (`write_token`, `write_value`, pretty/compact formatting, HTML/JS escaping, exact shortest round-trip IEEE-754 floats with integer + 1–4 decimal fast paths and 8/4/2/1-digit Ryu fallback, `itoa`-style 2-digit integers, 8-byte SWAR + `OUT_CLASS` string checking).
  - Implicit `:` and `,` enforced by a compact container state machine (`cur_state` + `frames: u8[..128]`) with on-demand RFC 6901 JSON Pointer reconstruction on error (zero happy-path pointer overhead).
  - Hybrid in-place 8-byte SWAR + stack-chunked `simd for` (AVX2/AVX-512 auto-dispatched, zero heap temporaries) for long strings, long whitespace runs, output string validation, and NDJSON newline splitting — plus `scan_build` for full-document `jsontext` scans.
  - Raw value operations: `is_valid`, `compact`, `indent`, and RFC 8785 `canonicalize` (JCS).
- **`jsonv2` (semantic layer)** — macro-free typed `marshal` / `unmarshal` over `jsontext` using Goose `const for` + `const if !has_default<A>`:
  - Plain structs unmarshal by value (`let u, err = jsonv2::unmarshal<User>(src);`), in-place (`jsonv2::unmarshal(src, ord)` for `root struct` and loop reuse), or in NDJSON batches (`jsonv2::unmarshal_lines` / multi-core `jsonv2::unmarshal_lines_par` using `par for` + `chunk_at` + `simd for`).
  - Speculative in-order `const for` struct unmarshaling directly on a zero-`cls` register cursor (`pos`), with inline `<= 7`-byte SWAR string scanning and seamless handoff to a register-cursor unordered loop on reordered, missing, extra, escaped, or duplicate keys — zero per-field `StateMachine` traffic and stackless unmarshal path.
  - Zero-copy compact marshaling directly onto Goose's bump-pointer data stack (`u8[>..]`) via direct `out: u8[>..]&` parameter hoisting (`marshal_struct_compact`) and out-of-line cold paths (`marshal_struct_general`).
  - Strict Go `json/v2` defaults: exact case-sensitive field matching, duplicate object key rejection (RFC 7493), empty slices as `[]`, strict UTF-8 & surrogate validation, and RFC 6901 JSON Pointer error reporting (`jsonv2: unmarshal /fills/0: missing required field 'tx'`).
  - Automatic required vs. optional fields via `const if !has_default<A>` (fields without `= ...` are required; defaulted fields retain their declared defaults).
  - Zero-vtable custom codecs via UFCS overloads (`jsonv2::unmarshal_json_from` / `jsonv2::marshal_json_to`), optional field rename/ignore (`jsonv2::field_name`), `jsonv2::RawValue`, `jsonv2::Nullable<T>`, enums (`variants<E>`), `omit_zero_struct_fields`, `stringify_numbers`, and `reject_unknown_members`.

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

let u, err = jsonv2::unmarshal<User>(payload);
assert(jsonv2::is_ok(err));

let pretty, merr = jsonv2::marshal(u, jsonv2::Options {
    text: jsontext::Options { multiline: true, indent: "  ", .. },
    ..
});
```

## Testing & Conformance

Requires Goose `v2026.7+`.

```sh
./test.sh
```

Passes **100% of [`nst/JSONTestSuite`](https://github.com/nst/JSONTestSuite)** (`318 / 318` `test_parsing` cases) across `jsontext::is_valid`, `jsontext::compact`, `jsontext::read_token` + `unescape_into`, and `jsonv2::unmarshal<RawValue>`:
- **`y_*` (must accept):** `95 / 95` (0 failures)
- **`n_*` (must reject):** `188 / 188` (0 failures)
- **`i_*` (implementation-defined):** `35 / 35` (0 crashes — 10 huge-number cases accepted; 25 invalid UTF-8 / lone-surrogate / BOM / 500-deep nesting cases rejected per RFC 7493 / Go `json/v2` strict defaults)

## Benchmarks

Measured on an Intel Core i9-14900 with `hyperfine --warmup 3 --runs 10` (wall time includes process startup + file read) on nested `Order` / `User` / `Fill` / `Side` JSON with identical checksums across all implementations.

### Single-Threaded vs. `simdjson 5.6.0` (C++20 `-O3 -march=native`, `haswell` AVX2+PCLMULQDQ)

`100 × 654 KiB` (`63.8 MiB` input / `65.3 MiB` output, `250,000` orders, identical checksum `52614325900`; C++ `Order` uses inline `std::array<Fill, 8>` / `std::array<int32_t, 8>` to match Goose's zero-malloc inline arrays):

| Operation & Implementation | Wall Time (mean ± σ) | Loop Time / Throughput | Peak RSS |
|---|---:|---:|---:|
| Unmarshal — `simdjson 5.6` On Demand (stream, no struct) | 40.7 ± 5.6 ms | — | 5.1 MiB |
| Unmarshal — `simdjson 5.6` On Demand (typed structs) | 50.2 ± 8.3 ms | 51.6 ms (1,237 MB/s) | 6.0 MiB |
| **Unmarshal — `goosejson` (inline `u8[..C]`, P-core)** | **54.8 ± 1.3 ms** | **48.8 ms (1,306 MB/s)** | **3.2 MiB** |
| **Unmarshal — `goosejson` (borrowed `const u8[:]`, P-core)** | **59.2 ± 5.9 ms** | **50.2 ms (1,271 MB/s)** | **3.1 MiB** |
| Unmarshal — `simdjson 5.6` DOM (parse + walk) | 63.3 ± 6.2 ms | 57.8 ms (1,104 MB/s) | 6.7 MiB |
| **Marshal — `goosejson::marshal` (`const for`, P-core)** | **29.6 ± 0.7 ms** | **24.7 ms (2,641 MB/s)** | **4.0 MiB** |
| **Marshal — `goosejson::marshal_into` (reused `u8[>..]`, P-core)** | **29.8 ± 0.7 ms** | **24.7 ms (2,648 MB/s)** | **4.0 MiB** |
| Marshal — `simdjson 5.6` `string_builder` (handwritten `append_raw`) | 34.9 ± 6.8 ms | 24.1 ms (2,713 MB/s) | 7.2 MiB |

### Single-Threaded vs. Rust `serde_json` & Go `1.27` `encoding/json/v2`

`100 × 722.6 KiB` (`68.9 MiB` input / `70.4 MiB` output, identical checksum `65762638600`; Goose `clang -O2`, Rust `serde_json 1.0.157` `--release`, Go `1.27.5` `GOEXPERIMENT=jsonv2`):

| Operation & Implementation | Wall Time (mean ± σ) | Loop Throughput | Peak RSS | Speedup vs Rust |
|---|---:|---:|---:|---:|
| **Unmarshal — `goosejson` (borrowed `const u8[:]`)** | **63.9 ± 4.6 ms** | **1,201 MB/s** | **3.0 MiB** | **2.0× faster** |
| **Unmarshal — `goosejson` (inline `u8[..C]`)** | **64.5 ± 11.7 ms** | **1,170 MB/s** | **2.9 MiB** | **2.0× faster** |
| Unmarshal — Rust `serde_json 1.0.157` (`&'a str`) | 126.9 ± 6.0 ms | 592 MB/s | 3.1 MiB | 1.0× |
| Unmarshal — Go 1.27 `encoding/json/v2` | 487.8 ± 30.0 ms | 146 MB/s | 9.5 MiB | 0.26× |
| **Marshal — `goosejson::marshal`** | **38.6 ± 4.4 ms** | **2,128 MB/s** | **3.8 MiB** | **1.9× faster** |
| **Marshal — `goosejson::marshal_into`** (reused `u8[>..]`) | **38.7 ± 4.9 ms** | **2,288 MB/s** | **3.7 MiB** | **1.9× faster** |
| Marshal — Rust `serde_json 1.0.157` (`to_vec`) | 73.3 ± 7.3 ms | 1,187 MB/s | 3.9 MiB | 1.0× |
| Marshal — Go 1.27 `encoding/json/v2` | 249.2 ± 15.6 ms | 285 MB/s | 11.6 MiB | 0.29× |

*(Before the latest `marshal_struct_compact` + zero-`cls` SWAR pass above, which further improved `goosejson` marshal by ~25% and unmarshal by ~15%.)*

### Multi-Core NDJSON (`par for` + `chunk_at` + `simd for`)

`64 MiB` NDJSON (`250,000` full `OrderO` inline structs with `f64` fields, identical checksum `52624639742`):

| Operation | Time | Throughput |
|---|---:|---:|
| `split_ndjson_lines_par` (64 chunks, `par for` + `chunk_at` + `simd for`) | 3.49 ms | **18.3 GB/s** (`18,280 MB/s`) |
| `unmarshal_lines` (single-threaded) | 72.7 ms | 879 MB/s |
| **`unmarshal_lines_par` (fresh `out`, incl. 112 MiB init)** | **14.06 ms** | **4.54 GB/s** (`4,543 MB/s`) |
| **`unmarshal_lines_par` (reused `out`)** | **11.38 ms** | **5.61 GB/s** (`5,613 MB/s`) |

*(Structs with integer/string/enum/bool fields run in `unmarshal_lines_par` on stock Goose `v2026.7`; structs with `f64`/`f32` fields additionally require `std::parse_flt` to be pure/stackless in Goose's stdlib.)*
