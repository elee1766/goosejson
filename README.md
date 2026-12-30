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

Measured on an Intel Core i9-14900 pinned to P-core 0 (`taskset -c 0`), timed **in-process after file read and 10 warmup iterations** (excludes process startup and file I/O): `10` timed runs × `100` iterations of a `654 KiB` nested `Order` / `User` / `Fill` / `Side` JSON array (`63.8 MiB` input / `65.3 MiB` output, `250,000` orders per run, identical checksum `52614325900` across all unmarshalers).

Toolchains: Goose (`clang -O2`), `simdjson 5.6.0` (C++20 `-O3 -march=native`, `haswell` AVX2+PCLMULQDQ, with inline `std::array<Fill, 8>` / `std::array<int32_t, 8>` matching Goose's zero-malloc inline arrays), Rust `serde_json 1.0.157` (`--release`), Go `1.27.5` (`GOEXPERIMENT=jsonv2`).

### Single-Threaded Unmarshal (`63.8 MiB/run`, `250,000` orders)

| Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| `simdjson 5.6` On Demand (stream, no struct) | 30.30 ± 0.47 ms | 29.39 ms | 2,105 MiB/s | 3.42× |
| `simdjson 5.6` On Demand (typed structs) | 35.36 ± 0.59 ms | 34.45 ms | 1,804 MiB/s | 2.93× |
| **`goosejson` (inline `u8[..C]`)** | **47.06 ± 1.78 ms** | **45.54 ms** | **1,355 MiB/s** | **2.20×** |
| `simdjson 5.6` DOM (parse + walk) | 48.65 ± 0.67 ms | 47.74 ms | 1,311 MiB/s | 2.13× |
| **`goosejson` (borrowed `const u8[:]`)** | **48.87 ± 1.27 ms** | **47.51 ms** | **1,305 MiB/s** | **2.12×** |
| Rust `serde_json 1.0.157` (`&'a str`) | 103.68 ± 3.06 ms | 99.35 ms | 615 MiB/s | 1.00× |
| Go `1.27.5` `encoding/json/v2` | 381.52 ± 10.88 ms | 369.58 ms | 167 MiB/s | 0.27× |

### Single-Threaded Marshal (`65.3 MiB/run`, `250,000` orders)

| Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| `simdjson 5.6` `string_builder` (handwritten `append_raw`) | 23.08 ± 1.61 ms | 21.90 ms | 2,836 MiB/s | 2.61× |
| **`goosejson::marshal` (`const for`)** | **23.18 ± 0.27 ms** | **22.68 ms** | **2,816 MiB/s** | **2.60×** |
| **`goosejson::marshal_into` (reused `u8[>..]`)** | **23.51 ± 0.80 ms** | **22.70 ms** | **2,777 MiB/s** | **2.56×** |
| Rust `serde_json 1.0.157` (`to_vec`) | 60.28 ± 1.42 ms | 56.94 ms | 1,086 MiB/s | 1.00× |
| Go `1.27.5` `encoding/json/v2` | 230.46 ± 4.81 ms | 224.45 ms | 283 MiB/s | 0.26× |

### Multi-Core NDJSON (`par for` + `chunk_at` + `simd for`)

In-process timing (excludes startup and file I/O) on `64 MiB` NDJSON (`250,000` full `OrderO` inline structs with `f64` fields, identical checksum `52624639742`):

| Operation | Time | Throughput |
|---|---:|---:|
| `split_ndjson_lines_par` (64 chunks, `par for` + `chunk_at` + `simd for`) | 3.49 ms | **18.3 GiB/s** (`18,280 MiB/s`) |
| `unmarshal_lines` (single-threaded) | 72.7 ms | 879 MiB/s |
| **`unmarshal_lines_par` (fresh `out`, incl. 112 MiB init)** | **14.06 ms** | **4.54 GiB/s** (`4,543 MiB/s`) |
| **`unmarshal_lines_par` (reused `out`)** | **11.38 ms** | **5.61 GiB/s** (`5,613 MiB/s`) |

*(Structs with integer/string/enum/bool fields run in `unmarshal_lines_par` on stock Goose `v2026.7`; structs with `f64`/`f32` fields additionally require `std::parse_flt` to be pure/stackless in Goose's stdlib.)*
