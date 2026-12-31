// Streaming syntactic JSON Decoder (modeled on Go's encoding/json/jsontext.Decoder).
// Validates RFC 8259 / 7493 grammar via StateMachine, exposes PeekKind/ReadToken/ReadValue/SkipValue,
// and provides inline typed readers for zero-overhead semantic unmarshaling.
namespace jsontext;

import std;
import .token;
import .state;
import .scan;
import .mask;

struct Decoder {
    src:        const u8[:],
    cls:        const u8[:],
    pos:        i64          = 0,
    st:         StateMachine = StateMachine { .. },
    opts:       Options      = Options { .. },
    err:        SyntaxError  = SyntaxError { .. },
    check_utf8: bool         = true,
    fast:       bool         = false,
    depth:      i32          = 0,
}

fn dec_fail(d: Decoder&, msg: const u8[:]) {
    if d.err.ok {
        d.err.ok = false;
        d.err.byte_offset = d.pos;
        d.err.msg.clear();
        let n = if msg.len > d.err.msg.cap { d.err.msg.cap } else { msg.len };
        d.err.msg.append(msg[..n]);
        format_pointer_at(d.src, d.pos, d.err.pointer);
    }
    d.pos = d.src.len;
}

inline fn input_offset(d: Decoder&) -> i64 { d.pos }
inline fn stack_depth(d: Decoder&) -> i64 { state_depth(d.st) }
fn stack_pointer(d: Decoder&, out: u8[>..]&) { format_pointer_at(d.src, d.pos, out); }

// Prepare for reading a value in the current state:
// consumes expected ',' (after previous array element when called from read_token).
inline fn prepare_value(d: Decoder&) -> bool {
    guard d.err.ok else { return false; }
    let st = state_cur(d.st);
    if st == ST_OBJ_VAL || st == ST_ARR_FIRST || st == ST_TOP_BEFORE {
        return true;
    }
    if st == ST_ARR_NEXT {
        d.pos = skip_ws(d.src, d.cls, d.pos);
        guard d.pos < d.src.len && d.src[d.pos] == ',' else {
            dec_fail(d, "expected ',' or ']' in array");
            return false;
        }
        d.pos += 1;
        return true;
    }
    if st == ST_TOP_AFTER {
        dec_fail(d, "unexpected extra top-level value");
        return false;
    }
    dec_fail(d, "expected object member name or '}'");
    return false;
}

inline fn finish_scalar(d: Decoder&) {
    let st = state_cur(d.st);
    if st == ST_TOP_BEFORE { state_set(d.st, ST_TOP_AFTER); }
    else if st == ST_OBJ_VAL { state_set(d.st, ST_OBJ_NEXT); }
    else if st == ST_ARR_FIRST { state_set(d.st, ST_ARR_NEXT); }
}

// Peek at the Kind of the next token without consuming it.
fn peek_kind(d: Decoder&) -> Kind {
    guard d.err.ok else { return Kind.Invalid; }
    var pos = skip_ws(d.src, d.cls, d.pos);
    guard pos < d.src.len else { return Kind.Invalid; }

    let st = state_cur(d.st);
    let c0 = d.src[pos];
    if st == ST_OBJ_FIRST {
        if c0 == '}' { return Kind.EndObject; }
        if c0 == '"' { return Kind.String; }
        return Kind.Invalid;
    }
    if st == ST_OBJ_NEXT {
        if c0 == '}' { return Kind.EndObject; }
        if c0 == ',' {
            pos = skip_ws(d.src, d.cls, pos + 1);
            if pos < d.src.len && d.src[pos] == '"' { return Kind.String; }
        }
        return Kind.Invalid;
    }
    if st == ST_OBJ_VAL {
        // ':' was already consumed by next_member; pos is directly before the member value
    } else if st == ST_ARR_FIRST {
        if c0 == ']' { return Kind.EndArray; }
    } else if st == ST_ARR_NEXT {
        if c0 == ']' { return Kind.EndArray; }
        guard c0 == ',' else { return Kind.Invalid; }
        pos = skip_ws(d.src, d.cls, pos + 1);
        guard pos < d.src.len else { return Kind.Invalid; }
    } else if st == ST_TOP_AFTER {
        return Kind.Invalid;
    }

    let c = d.src[pos];
    if c == '"' { return Kind.String; }
    if c == '{' { return Kind.BeginObject; }
    if c == '[' { return Kind.BeginArray; }
    if c == 't' { return Kind.True; }
    if c == 'f' { return Kind.False; }
    if c == 'n' { return Kind.Null; }
    if c == '-' || (c >= '0' && c <= '9') { return Kind.Number; }
    return Kind.Invalid;
}

// --- Fast inline typed readers (zero Token boxing) --------------------------

fn begin_object(d: Decoder&) -> bool {
    guard prepare_value(d) else { return false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos < d.src.len && d.src[d.pos] == '{' else {
        dec_fail(d, "expected '{'");
        return false;
    }
    d.pos += 1;
    guard state_push_obj(d.st) else {
        dec_fail(d, "exceeded max nesting depth");
        return false;
    }
    return true;
}

// Read the next object member name, or consume '}' and return has_more=false.
// Returns (key_start, key_len, escaped, has_more). On syntax error sets d.err and returns has_more=false.
fn next_member(d: Decoder&) -> i64, i64, bool, bool {
    guard d.err.ok else { return 0, 0, false, false; }
    let st = state_cur(d.st);
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos < d.src.len else {
        dec_fail(d, "unexpected EOF in object");
        return 0, 0, false, false;
    }
    let c = d.src[d.pos];
    if st == ST_OBJ_FIRST {
        if c == '}' {
            d.pos += 1;
            state_pop(d.st);
            return 0, 0, false, false;
        }
    } else if st == ST_OBJ_NEXT {
        if c == '}' {
            d.pos += 1;
            state_pop(d.st);
            return 0, 0, false, false;
        }
        guard c == ',' else {
            dec_fail(d, "expected ',' or '}' in object");
            return 0, 0, false, false;
        }
        d.pos = skip_ws(d.src, d.cls, d.pos + 1);
        guard d.pos < d.src.len else {
            dec_fail(d, "unexpected EOF after ','");
            return 0, 0, false, false;
        }
    } else {
        dec_fail(d, "next_member called outside object key position");
        return 0, 0, false, false;
    }

    guard d.src[d.pos] == '"' else {
        dec_fail(d, "expected object member name");
        return 0, 0, false, false;
    }
    let start = d.pos + 1;
    let end, escaped = scan_string_end(d.src, d.cls, start, d.check_utf8 && !d.opts.allow_invalid_utf8);
    guard end >= 0 else {
        dec_fail(d, "invalid string in object name");
        return 0, 0, false, false;
    }
    d.pos = skip_ws(d.src, d.cls, end + 1);
    guard d.pos < d.src.len && d.src[d.pos] == ':' else {
        dec_fail(d, "expected ':' after object name");
        return 0, 0, false, false;
    }
    d.pos += 1;
    let klen = end - start;
    state_set(d.st, ST_OBJ_VAL);
    return start, klen, escaped, true;
}

fn begin_array(d: Decoder&) -> bool {
    guard prepare_value(d) else { return false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos < d.src.len && d.src[d.pos] == '[' else {
        dec_fail(d, "expected '['");
        return false;
    }
    d.pos += 1;
    guard state_push_arr(d.st) else {
        dec_fail(d, "exceeded max nesting depth");
        return false;
    }
    return true;
}

// Check if another array element follows; consumes ']' (returning false) or ',' (returning true).
fn has_next_element(d: Decoder&) -> bool {
    guard d.err.ok else { return false; }
    let st = state_cur(d.st);
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos < d.src.len else {
        dec_fail(d, "unexpected EOF in array");
        return false;
    }
    let c = d.src[d.pos];
    if st == ST_ARR_FIRST {
        if c == ']' {
            d.pos += 1;
            state_pop(d.st);
            return false;
        }
        return true;
    }
    if st == ST_ARR_NEXT {
        if c == ']' {
            d.pos += 1;
            state_pop(d.st);
            return false;
        }
        guard c == ',' else {
            dec_fail(d, "expected ',' or ']' in array");
            return false;
        }
        d.pos += 1;
        state_set(d.st, ST_ARR_FIRST);
        return true;
    }
    dec_fail(d, "has_next_element called outside array");
    return false;
}

fn read_null(d: Decoder&) -> bool {
    guard prepare_value(d) else { return false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "null" else {
        dec_fail(d, "expected null");
        return false;
    }
    d.pos += 4;
    finish_scalar(d);
    return true;
}

fn read_bool(d: Decoder&) -> bool, bool {
    guard prepare_value(d) else { return false, false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    if d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "true" {
        d.pos += 4;
        finish_scalar(d);
        return true, true;
    }
    if d.pos + 5 <= d.src.len && d.src[d.pos..d.pos + 5] == "false" {
        d.pos += 5;
        finish_scalar(d);
        return false, true;
    }
    dec_fail(d, "expected boolean");
    return false, false;
}

// Fast integer scan for <= 18 digits; falls back to general scan_number on edge cases.
fn read_int(d: Decoder&) -> i64, bool {
    guard prepare_value(d) else { return 0, false; }
    var pos = skip_ws(d.src, d.cls, d.pos);
    let src = d.src;
    guard pos < src.len else { dec_fail(d, "expected integer"); return 0, false; }
    let start = pos;
    var neg = false;
    if src[pos] == '-' {
        neg = true;
        pos += 1;
        guard pos < src.len else { dec_fail(d, "expected integer"); return 0, false; }
    }
    let c0 = src[pos];
    if c0 >= '1' && c0 <= '9' {
        var mant: u64 = (c0 - '0');
        pos += 1;
        let dstart = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            mant = mant * 10 + (src[pos] - '0');
            pos += 1;
        }
        if pos - dstart < 18 && (pos >= src.len || (src[pos] != '.' && src[pos] != 'e' && src[pos] != 'E')) {
            d.pos = pos;
            finish_scalar(d);
            return if neg { -(mant as! i64) } else { mant as! i64 }, true;
        }
    } else if c0 == '0' && (pos + 1 >= src.len || (src[pos + 1] < '0' || src[pos + 1] > '9') && src[pos + 1] != '.' && src[pos + 1] != 'e' && src[pos + 1] != 'E') {
        d.pos = pos + 1;
        finish_scalar(d);
        return 0, true;
    }
    let end, iv, ok = scan_int_exact(src, start);
    guard ok else {
        dec_fail(d, "expected integer");
        return 0, false;
    }
    d.pos = end;
    finish_scalar(d);
    return iv, true;
}

fn read_uint(d: Decoder&) -> u64, bool {
    guard prepare_value(d) else { return 0, false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    let end, uv, ok = scan_uint_exact(d.src, d.pos);
    guard ok else {
        dec_fail(d, "expected unsigned integer");
        return 0, false;
    }
    d.pos = end;
    finish_scalar(d);
    return uv, true;
}

fn read_float(d: Decoder&) -> f64, bool {
    guard prepare_value(d) else { return 0.0, false; }
    var pos = skip_ws(d.src, d.cls, d.pos);
    let src = d.src;
    guard pos < src.len else { dec_fail(d, "expected number"); return 0.0, false; }
    let start = pos;
    var neg = false;
    if src[pos] == '-' {
        neg = true;
        pos += 1;
        guard pos < src.len else { dec_fail(d, "expected number"); return 0.0, false; }
    }
    var mant:   u64 = 0;
    var digits: i64 = 0;
    let c0 = src[pos];
    if c0 == '0' {
        pos += 1;
        digits = 1;
        if pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            dec_fail(d, "leading zero in number");
            return 0.0, false;
        }
    } else if c0 >= '1' && c0 <= '9' {
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            mant = mant * 10 + (src[pos] - '0');
            pos += 1;
            digits += 1;
        }
    } else {
        dec_fail(d, "expected number");
        return 0.0, false;
    }
    var frac: i64 = 0;
    if pos < src.len && src[pos] == '.' {
        pos += 1;
        let fstart = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            mant = mant * 10 + (src[pos] - '0');
            pos += 1;
        }
        frac = pos - fstart;
        guard frac > 0 else { dec_fail(d, "expected fraction digits"); return 0.0, false; }
    }
    if (pos >= src.len || (src[pos] != 'e' && src[pos] != 'E')) && digits + frac <= 15 && frac <= 22 {
        d.pos = pos;
        finish_scalar(d);
        let fv = if frac == 0 { mant as f64 } else { mant / POW10[frac] };
        return if neg { -fv } else { fv }, true;
    }
    let n = scan_number(src, start);
    guard n.end > start else {
        dec_fail(d, "expected number");
        return 0.0, false;
    }
    d.pos = n.end;
    finish_scalar(d);
    return n.fval, true;
}

// Read a JSON string, returning (start, len, escaped, ok) into d.src.
fn read_string_span(d: Decoder&) -> i64, i64, bool, bool {
    guard prepare_value(d) else { return 0, 0, false, false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos < d.src.len && d.src[d.pos] == '"' else {
        dec_fail(d, "expected string");
        return 0, 0, false, false;
    }
    let start = d.pos + 1;
    let end, escaped = scan_string_end(d.src, d.cls, start, d.check_utf8 && !d.opts.allow_invalid_utf8);
    guard end >= 0 else {
        dec_fail(d, "invalid string");
        return 0, 0, false, false;
    }
    d.pos = end + 1;
    finish_scalar(d);
    return start, end - start, escaped, true;
}

// --- Full Go jsontext Token / Value API -------------------------------------

// Read the next syntactic JSON Token (including BeginObject/EndObject/BeginArray/EndArray).
fn read_token(d: Decoder&) -> Token, bool {
    guard d.err.ok else { return Token.Null, false; }
    let st = state_cur(d.st);

    // Object key or '}'
    if st == ST_OBJ_FIRST || st == ST_OBJ_NEXT {
        let ks, kl, esc, more = next_member(d);
        if !d.err.ok { return Token.Null, false; }
        if !more { return Token.EndObject, true; }
        return Token.String { raw: d.src[ks..ks + kl], escaped: esc }, true;
    }

    // Array ']'
    if st == ST_ARR_FIRST || st == ST_ARR_NEXT {
        d.pos = skip_ws(d.src, d.cls, d.pos);
        if d.pos < d.src.len && d.src[d.pos] == ']' {
            d.pos += 1;
            state_pop(d.st);
            return Token.EndArray, true;
        }
    }

    guard prepare_value(d) else { return Token.Null, false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos < d.src.len else {
        dec_fail(d, "unexpected EOF");
        return Token.Null, false;
    }
    let c = d.src[d.pos];
    if c == '{' {
        d.pos += 1;
        guard state_push_obj(d.st) else { dec_fail(d, "exceeded max nesting depth"); return Token.Null, false; }
        return Token.BeginObject, true;
    }
    if c == '[' {
        d.pos += 1;
        guard state_push_arr(d.st) else { dec_fail(d, "exceeded max nesting depth"); return Token.Null, false; }
        return Token.BeginArray, true;
    }
    if c == '"' {
        let start = d.pos + 1;
        let end, escaped = scan_string_end(d.src, d.cls, start, d.check_utf8 && !d.opts.allow_invalid_utf8);
        guard end >= 0 else { dec_fail(d, "invalid string"); return Token.Null, false; }
        d.pos = end + 1;
        finish_scalar(d);
        return Token.String { raw: d.src[start..end], escaped: escaped }, true;
    }
    if c == 't' {
        guard d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "true" else { dec_fail(d, "invalid literal"); return Token.Null, false; }
        d.pos += 4;
        finish_scalar(d);
        return Token.Bool { v: true }, true;
    }
    if c == 'f' {
        guard d.pos + 5 <= d.src.len && d.src[d.pos..d.pos + 5] == "false" else { dec_fail(d, "invalid literal"); return Token.Null, false; }
        d.pos += 5;
        finish_scalar(d);
        return Token.Bool { v: false }, true;
    }
    if c == 'n' {
        guard d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "null" else { dec_fail(d, "invalid literal"); return Token.Null, false; }
        d.pos += 4;
        finish_scalar(d);
        return Token.Null, true;
    }
    if c == '-' || (c >= '0' && c <= '9') {
        let n = scan_number(d.src, d.pos);
        guard n.end > d.pos else { dec_fail(d, "invalid number"); return Token.Null, false; }
        d.pos = n.end;
        finish_scalar(d);
        if n.is_int { return Token.Int { v: n.ival }, true; }
        if n.is_uint { return Token.Uint { v: n.uval }, true; }
        return Token.Float { v: n.fval }, true;
    }
    dec_fail(d, "unexpected character");
    return Token.Null, false;
}

// Read a complete JSON value (scalar, object, or array), returning its raw (start, end) byte span in d.src.
// Validates full RFC 8259 syntax iteratively without recursion or heap allocation.
fn read_value_span(d: Decoder&) -> i64, i64, bool {
    let base_depth = state_depth(d.st);
    guard prepare_value(d) else { return 0, 0, false; }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    guard d.pos < d.src.len else {
        dec_fail(d, "unexpected EOF");
        return 0, 0, false;
    }
    let start = d.pos;
    let c0 = d.src[d.pos];
    if c0 != '{' && c0 != '[' {
        // Scalar value
        if c0 == '"' {
            let end, _ = scan_string_end(d.src, d.cls, d.pos + 1, d.check_utf8 && !d.opts.allow_invalid_utf8);
            guard end >= 0 else { dec_fail(d, "invalid string"); return 0, 0, false; }
            d.pos = end + 1;
        } else if c0 == 't' {
            guard d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "true" else { dec_fail(d, "invalid literal"); return 0, 0, false; }
            d.pos += 4;
        } else if c0 == 'f' {
            guard d.pos + 5 <= d.src.len && d.src[d.pos..d.pos + 5] == "false" else { dec_fail(d, "invalid literal"); return 0, 0, false; }
            d.pos += 5;
        } else if c0 == 'n' {
            guard d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "null" else { dec_fail(d, "invalid literal"); return 0, 0, false; }
            d.pos += 4;
        } else if c0 == '-' || (c0 >= '0' && c0 <= '9') {
            let nend = scan_number_end(d.src, d.pos);
            guard nend > d.pos else { dec_fail(d, "invalid number"); return 0, 0, false; }
            d.pos = nend;
        } else {
            dec_fail(d, "unexpected character");
            return 0, 0, false;
        }
        finish_scalar(d);
        return start, d.pos, true;
    }

    // Container value: try fast lazy 64-byte SIMD+SWAR bitmask scanner first;
    // on error, fall through to the StateMachine loop below for exact byte-offset & RFC 6901 pointer.
    let check_utf8 = d.check_utf8 && !d.opts.allow_invalid_utf8;
    let masked_end = skip_container_masked(d.src, start, d.st.max_depth, state_depth(d.st) as! i32, check_utf8);
    if masked_end >= 0 {
        d.pos = masked_end;
        finish_scalar(d);
        return start, masked_end, true;
    }

    // Error-diagnostic fallback: step iteratively with StateMachine to pinpoint exact error offset.
    d.pos += 1;
    let pushed = if c0 == '{' { state_push_obj(d.st) } else { state_push_arr(d.st) };
    guard pushed else { dec_fail(d, "exceeded max nesting depth"); return 0, 0, false; }

    while state_depth(d.st) > base_depth {
        let st = state_cur(d.st);
        if st == ST_OBJ_FIRST || st == ST_OBJ_NEXT {
            let _, _, _, more = next_member(d);
            guard d.err.ok else { return 0, 0, false; }
            let _ = more;
            continue;
        }
        if st == ST_ARR_FIRST || st == ST_ARR_NEXT {
            d.pos = skip_ws(d.src, d.cls, d.pos);
            if d.pos < d.src.len && d.src[d.pos] == ']' {
                d.pos += 1;
                state_pop(d.st);
                continue;
            }
        }
        guard prepare_value(d) else { return 0, 0, false; }
        d.pos = skip_ws(d.src, d.cls, d.pos);
        guard d.pos < d.src.len else { dec_fail(d, "unexpected EOF"); return 0, 0, false; }
        let c = d.src[d.pos];
        if c == '{' {
            d.pos += 1;
            guard state_push_obj(d.st) else { dec_fail(d, "exceeded max nesting depth"); return 0, 0, false; }
        } else if c == '[' {
            d.pos += 1;
            guard state_push_arr(d.st) else { dec_fail(d, "exceeded max nesting depth"); return 0, 0, false; }
        } else if c == '"' {
            let end, _ = scan_string_end(d.src, d.cls, d.pos + 1, check_utf8);
            guard end >= 0 else { dec_fail(d, "invalid string"); return 0, 0, false; }
            d.pos = end + 1;
            finish_scalar(d);
        } else if c == 't' {
            guard d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "true" else { dec_fail(d, "invalid literal"); return 0, 0, false; }
            d.pos += 4;
            finish_scalar(d);
        } else if c == 'f' {
            guard d.pos + 5 <= d.src.len && d.src[d.pos..d.pos + 5] == "false" else { dec_fail(d, "invalid literal"); return 0, 0, false; }
            d.pos += 5;
            finish_scalar(d);
        } else if c == 'n' {
            guard d.pos + 4 <= d.src.len && d.src[d.pos..d.pos + 4] == "null" else { dec_fail(d, "invalid literal"); return 0, 0, false; }
            d.pos += 4;
            finish_scalar(d);
        } else if c == '-' || (c >= '0' && c <= '9') {
            let nend = scan_number_end(d.src, d.pos);
            guard nend > d.pos else { dec_fail(d, "invalid number"); return 0, 0, false; }
            d.pos = nend;
            finish_scalar(d);
        } else {
            dec_fail(d, "unexpected character");
            return 0, 0, false;
        }
    }
    return start, d.pos, true;
}

fn read_value(d: Decoder&) -> const u8[:], bool {
    let s, e, ok = read_value_span(d);
    guard ok else { return "", false; }
    return d.src[s..e], true;
}

fn skip_value(d: Decoder&) -> bool {
    let _, _, ok = read_value_span(d);
    return ok;
}

// Verify top-level value completed and no trailing non-whitespace bytes remain.
fn finish(d: Decoder&) -> bool {
    guard d.err.ok else { return false; }
    if state_depth(d.st) != 0 || d.st.cur_state != ST_TOP_AFTER {
        dec_fail(d, "incomplete JSON document");
        return false;
    }
    d.pos = skip_ws(d.src, d.cls, d.pos);
    if d.pos < d.src.len {
        dec_fail(d, "unexpected trailing data");
        return false;
    }
    return true;
}
