// Semantic JSON options and helper wrapper types (modeled on Go's encoding/json/v2).
namespace jsonv2;

import std;
import jsontext.token;

struct Options {
    text:                         jsontext::Options = jsontext::Options { .. },
    reject_unknown_members:       bool              = false,
    match_case_insensitive_names: bool              = false,
    require_non_default_fields:   bool              = true,
    omit_zero_struct_fields:      bool              = false,
    format_nil_slice_as_null:     bool              = false,
    stringify_numbers:            bool              = false,
}

// Zero-copy raw JSON value field (equivalent to `jsontext.Value` inside a Go struct).
struct RawValue {
    raw: const u8[:] = "null",
}

// Explicit nullable field distinguishing JSON `null` from a present value.
struct Nullable<T> {
    has: bool = false,
    val: T,
}
