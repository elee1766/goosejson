// Syntactic JSON tokens, kinds, options, and syntax errors (modeled on Go's encoding/json/jsontext).
namespace jsontext;

import std;

enum Kind {
    Invalid,
    Null,
    False,
    True,
    String,
    Number,
    BeginObject,
    EndObject,
    BeginArray,
    EndArray,
}

enum Token {
    Null,
    Bool { v: bool },
    Int { v: i64 },
    Uint { v: u64 },
    Float { v: f64 },
    String { raw: const u8[:], escaped: bool = false },
    BeginObject,
    EndObject,
    BeginArray,
    EndArray,
}

fn token_kind(t: Token) -> Kind {
    match t {
        Null => Kind.Null,
        Bool b => if b.v { Kind.True } else { Kind.False },
        Int => Kind.Number,
        Uint => Kind.Number,
        Float => Kind.Number,
        String => Kind.String,
        BeginObject => Kind.BeginObject,
        EndObject => Kind.EndObject,
        BeginArray => Kind.BeginArray,
        EndArray => Kind.EndArray,
    }
}

struct Options {
    allow_duplicate_names: bool     = false,
    allow_invalid_utf8:    bool     = false,
    escape_for_html:       bool     = false,
    escape_for_js:         bool     = false,
    canonicalize_numbers:  bool     = false,
    multiline:             bool     = false,
    space_after_colon:     bool     = false,
    space_after_comma:     bool     = false,
    indent:                u8[..16] = "",
    indent_prefix:         u8[..16] = "",
    max_depth:             i32      = 1000,
}

struct SyntaxError {
    ok:          bool      = true,
    byte_offset: i64       = 0,
    msg:         u8[..96]  = "",
    pointer:     u8[..128] = "",
}

fn syntax_ok() -> SyntaxError {
    SyntaxError { .. }
}

fn format_syntax_error(err: SyntaxError&, out: u8[>..]&) {
    if err.ok { return; }
    out.append("jsontext: ");
    out.append(err.msg);
    if err.pointer.len > 0 {
        out.append(" at ");
        out.append(err.pointer);
    }
    format(out, " (byte ", err.byte_offset, ")");
}
