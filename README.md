# goosejson

An idiomatic [Goose](https://aardappel.github.io/goose/) JSON library modeled on Go's two-layer **`encoding/json/jsontext`** + **`encoding/json/v2`** architecture.

## Architecture

- **`jsontext` (syntax layer)** — RFC 8259 / 7493 / 8785 syntactic JSON processing with zero knowledge of Goose structs:
  - `Kind` and value-typed `Token` enums (zero heap allocation, zero-copy `const u8[:]` string slices).
  - Zero-copy streaming `Decoder` (`peek_kind`, `read_token`, `read_value`, `skip_value`, plus direct register-cursor readers) and `Encoder` (`write_token`, `write_value`, pretty/compact formatting, HTML/JS escaping, exact shortest round-trip IEEE-754 floats with integer + 1–4 decimal fast paths and 8/4/2/1-digit Ryu fallback, `itoa`-style 2-digit integers, branchless `OUT_CLASS` string checking).
  - Implicit `:` and `,` enforced by a compact container state machine (`cur_state` + `frames: u8[..128]`) with on-demand RFC 6901 JSON Pointer reconstruction on error (zero happy-path pointer overhead).
  - Hybrid in-place 8-byte SWAR + stack-chunked `simd for` (AVX2/AVX-512 auto-dispatched, zero heap temporaries) for long strings, long whitespace runs, output string validation, and NDJSON newline splitting — plus `scan_build` for full-document `jsontext` scans.
  - Raw value operations: `is_valid`, `compact`, `indent`, and RFC 8785 `canonicalize` (JCS).
- **`jsonv2` (semantic layer)** — macro-free typed `marshal` / `unmarshal` over `jsontext` using Goose `const for` + `const if !has_default<A>`:
  - Plain structs unmarshal by value (`let u, err = jsonv2::unmarshal<User>(src);`), in-place (`jsonv2::unmarshal(src, ord)` for `root struct` and loop reuse), or in NDJSON batches (`jsonv2::unmarshal_lines`).
  - Speculative in-order `const for` struct unmarshaling directly on a register cursor (`pos`), with seamless handoff to a register-cursor unordered loop on reordered, missing, extra, escaped, or duplicate keys — zero per-field `StateMachine` traffic.
  - Zero-copy compact marshaling directly onto Goose's bump-pointer data stack (`u8[>..]`) with register-bound `let out .= enc.out` and out-of-line cold paths (`marshal_struct_general`).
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

## Testing

Requires Goose `v2026.7+`.

```sh
./test.sh
```

## Benchmarks

`100 × 722.6 KiB` (68.9 MiB input / 70.4 MiB output) of nested `Order` / `User` / `Fill` / `Side` JSON (`125,000` orders, identical checksum `65762638600`), measured with `hyperfine --warmup 3 --runs 10` (wall time includes startup + file read; Goose `v2026.7` `clang -O2`, Rust `serde_json 1.0.157` `--release`, Go `1.27.5` `GOEXPERIMENT=jsonv2`):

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
