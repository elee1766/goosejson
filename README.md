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

Measured on an Intel Core i9-14900 pinned to P-core 0 (`taskset -c 0`), timed **in-process after file read and 10 warmup iterations** (excludes process startup and file I/O): `10` timed runs × `100` iterations of a `681 KiB` nested `Order` / `User` / `Fill` / `Side` JSON array (`66.5 MiB` input / `66.3–66.5 MiB` output, `250,000` orders per run, identical checksum `499906369687000` across all unmarshalers).

Toolchains: Goose (`clang -O2`), `simdjson 5.6.0` (C++20 `-O3 -march=native`, `haswell` AVX2+PCLMULQDQ, with inline `std::array<Fill, 8>` / `std::array<int32_t, 8>` matching Goose's zero-malloc inline arrays), Rust `serde_json 1.0.157` (`--release`), Go `1.27.5` (`GOEXPERIMENT=jsonv2`).

### Single-Threaded Unmarshal (`66.5 MiB/run`, `250,000` orders)

| Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| **`goosejson` (inline `u8[..C]`)** | **33.79 ± 1.12 ms** | **32.09 ms** | **1,967 MiB/s** | **3.53×** |
| **`goosejson` (borrowed `const u8[:]`)** | **35.26 ± 0.36 ms** | **34.57 ms** | **1,885 MiB/s** | **3.38×** |
| `simdjson 5.6` On Demand (stream, no struct) | 38.35 ± 2.89 ms | 34.63 ms | 1,733 MiB/s | 3.11× |
| `simdjson 5.6` On Demand (typed structs) | 41.59 ± 2.66 ms | 37.82 ms | 1,598 MiB/s | 2.87× |
| `simdjson 5.6` DOM (parse + walk) | 55.93 ± 5.04 ms | 50.19 ms | 1,189 MiB/s | 2.13× |
| Rust `serde_json 1.0.157` (`&'a str`) | 119.21 ± 2.95 ms | 113.03 ms | 558 MiB/s | 1.00× |
| Go `1.27.5` `encoding/json/v2` | 436.66 ± 20.74 ms | 411.98 ms | 152 MiB/s | 0.27× |

*(On in-order API/struct payloads, `goosejson`'s speculative `const for` path matches `,"key":` in a single branchless check with zero tape construction, beating `simdjson` On Demand even while enforcing Go `json/v2` duplicate-key and required-field checks; `simdjson`'s Stage-1 tape remains faster on heavily out-of-order or sparse-projection workloads.)*

### Single-Threaded Marshal (`66.3–66.5 MiB/run`, `250,000` orders)

| Implementation | Mean ± σ | Min | Throughput | vs. Rust |
|---|---:|---:|---:|---:|
| **`goosejson::marshal_into` (reused `u8[>..]`)** | **24.15 ± 0.37 ms** | **23.51 ms** | **2,747 MiB/s** | **2.71×** |
| `simdjson 5.6` `string_builder` (handwritten `append_raw`) | 24.34 ± 1.12 ms | 23.11 ms | 2,731 MiB/s | 2.69× |
| **`goosejson::marshal` (`const for`)** | **24.93 ± 0.49 ms** | **24.25 ms** | **2,661 MiB/s** | **2.62×** |
| Rust `serde_json 1.0.157` (`to_vec`) | 65.37 ± 2.51 ms | 60.37 ms | 1,017 MiB/s | 1.00× |
| Go `1.27.5` `encoding/json/v2` | 246.38 ± 11.23 ms | 237.74 ms | 269 MiB/s | 0.27× |

### Multi-Core NDJSON (`par for` + `chunk_at` + `simd for`)

In-process timing (excludes startup and file I/O) on `66.5 MiB` NDJSON (`250,000` full `OrderO` inline structs with `f64` fields, identical checksum `499906369687000`, 10 runs):

| Operation | Mean | Min | Throughput (mean / peak) |
|---|---:|---:|---:|
| `split_ndjson_lines_par` (`par for` + `chunk_at` + `simd for`) | 4.14 ms | 2.95 ms | **16.1 / 22.5 GiB/s** |
| `unmarshal_lines` (single-threaded, cold 66.5 MiB stream) | 68.06 ms | 60.45 ms | 977 / 1,100 MiB/s |
| **`unmarshal_lines_par` (fresh `out`, incl. 68 MiB init)** | **19.92 ms** | **12.66 ms** | **3.34 / 5.25 GiB/s** |
| **`unmarshal_lines_par` (reused `out`)** | **18.25 ms** | **12.10 ms** | **3.64 / 5.49 GiB/s** |

*(Structs with integer/string/enum/bool fields run in `unmarshal_lines_par` on stock Goose `v2026.7`; structs with `f64`/`f32` fields additionally require `std::parse_flt` to be pure/stackless in Goose's stdlib.)*
