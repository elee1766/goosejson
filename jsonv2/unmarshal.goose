// Semantic JSON unmarshaling via Goose `const for` + `const if !has_default<A>` over `jsontext::Decoder`.
// Modeled on Go's encoding/json/v2: exact key matching by default, duplicate-key rejection (RFC 7493),
// optional unknown-member rejection, RawValue, Nullable<T>, enums, and zero-vtable UFCS custom hooks.
namespace jsonv2;

import std;
import jsontext.token;
import jsontext.state;
import jsontext.scan;
import jsontext.mask;
import jsontext.decode;
import .options;
import .error;

// Construct a default/zero instance of T (respecting struct `= ...` defaults via trailing `..`).
fn default_value<T>() -> T {
    const if same<T, i64> || same<T, i32> || same<T, i16> || same<T, i8>
          || same<T, u64> || same<T, u32> || same<T, u16> || same<T, u8> {
        return 0;
    } else const if same<T, f64> || same<T, f32> {
        return 0.0;
    } else const if same<T, bool> {
        return false;
    } else const if same<T, const u8[:]> {
        return "";
    } else const if same<T, u8[>..]> {
        var s: u8[>..] = [];
        return s;
    } else {
        const for <C> in [8, 16, 24, 32, 48, 64, 128, 256] {
            const if same<T, u8[..C]> {
                var s: u8[..C] = "";
                return s;
            }
        }
        return T {
            const for <N, A, U> in fields<T> {
                const if !has_default<A> {
                    A: default_value<U>(),
                },
            },
            ..
        };
    }
}

// ASCII case-insensitive equality for Options.match_case_insensitive_names.
fn eq_fold_ascii(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for i in a.len {
        var ca = a[i];
        var cb = b[i];
        if ca >= 'A' && ca <= 'Z' { ca += 32; }
        if cb >= 'A' && cb <= 'Z' { cb += 32; }
        if ca != cb { return false; }
    }
    return true;
}

inline fn key_matches(key: const u8[:], field_name: const u8[:], ci: bool) -> bool {
    if !ci { return key == field_name; }
    return eq_fold_ascii(key, field_name);
}

// Optional field-name mapping hook (override `fn jsonv2::field_name(v: MyType&, name: const u8[:]) -> const u8[:]`
// to rename a field or return "" to ignore it, equivalent to Go's `json:"alias"` / `json:"-"`).
inline fn field_name<T>(v: T&, name: const u8[:]) -> const u8[:] {
    name
}

// --- Primitive unmarshal_json_from overloads (bool fast path; writes `err` only on failure) ---

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: i64&, opts: Options&, err: Error&) -> bool {
    if opts.stringify_numbers && jsontext::peek_kind(dec) == jsontext::Kind.String {
        let s, l, esc, ok = jsontext::read_string_span(dec);
        guard ok && !esc else { return set_semantic_dec(err, dec, "expected stringified integer"); }
        let end, iv, iok = jsontext::scan_int_exact(src[s..s + l], 0);
        guard iok && end == l else { return set_semantic_dec(err, dec, "invalid stringified integer"); }
        out = iv;
        return true;
    }
    let v, ok = jsontext::read_int(dec);
    guard ok else { return set_semantic_dec(err, dec, "expected i64"); }
    out = v;
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: i32&, opts: Options&, err: Error&) -> bool {
    var v: i64 = 0;
    guard unmarshal_json_from(src, dec, v, opts, err) else { return false; }
    guard v >= -2147483648 && v <= 2147483647 else { return set_semantic_dec(err, dec, "i32 overflow"); }
    out = v as! i32;
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: u64&, opts: Options&, err: Error&) -> bool {
    if opts.stringify_numbers && jsontext::peek_kind(dec) == jsontext::Kind.String {
        let s, l, esc, ok = jsontext::read_string_span(dec);
        guard ok && !esc else { return set_semantic_dec(err, dec, "expected stringified uint"); }
        let end, uv, uok = jsontext::scan_uint_exact(src[s..s + l], 0);
        guard uok && end == l else { return set_semantic_dec(err, dec, "invalid stringified uint"); }
        out = uv;
        return true;
    }
    let v, ok = jsontext::read_uint(dec);
    guard ok else { return set_semantic_dec(err, dec, "expected u64"); }
    out = v;
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: u32&, opts: Options&, err: Error&) -> bool {
    var v: u64 = 0;
    guard unmarshal_json_from(src, dec, v, opts, err) else { return false; }
    guard v <= 4294967295 else { return set_semantic_dec(err, dec, "u32 overflow"); }
    out = v as! u32;
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: f64&, opts: Options&, err: Error&) -> bool {
    if opts.stringify_numbers && jsontext::peek_kind(dec) == jsontext::Kind.String {
        let s, l, esc, ok = jsontext::read_string_span(dec);
        guard ok && !esc else { return set_semantic_dec(err, dec, "expected stringified number"); }
        let n = jsontext::scan_number(src[s..s + l], 0);
        guard n.end == l else { return set_semantic_dec(err, dec, "invalid stringified number"); }
        out = n.fval;
        return true;
    }
    let v, ok = jsontext::read_float(dec);
    guard ok else { return set_semantic_dec(err, dec, "expected f64"); }
    out = v;
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: f32&, opts: Options&, err: Error&) -> bool {
    var v: f64 = 0.0;
    guard unmarshal_json_from(src, dec, v, opts, err) else { return false; }
    out = v as! f32;
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: bool&, opts: Options&, err: Error&) -> bool {
    let v, ok = jsontext::read_bool(dec);
    guard ok else { return set_semantic_dec(err, dec, "expected bool"); }
    out = v;
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: u8[>..]&, opts: Options&, err: Error&) -> bool {
    let s, l, esc, ok = jsontext::read_string_span(dec);
    guard ok else { return set_semantic_dec(err, dec, "expected string"); }
    guard jsontext::unescape_into(src[s..s + l], out, esc) else {
        return set_semantic_dec(err, dec, "invalid string escape");
    }
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: (const u8[:])&, opts: Options&, err: Error&) -> bool {
    let s, l, esc, ok = jsontext::read_string_span(dec);
    guard ok else { return set_semantic_dec(err, dec, "expected string"); }
    guard !esc else { return set_semantic_dec(err, dec, "escaped string cannot borrow as const u8[:]"); }
    out = src[s..s + l];
    return true;
}

fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: RawValue&, opts: Options&, err: Error&) -> bool {
    let s, e, ok = jsontext::read_value_span(dec);
    guard ok else { return set_semantic_dec(err, dec, "invalid raw JSON value"); }
    out.raw = src[s..e];
    return true;
}

// --- Array, Enum, and Nullable helpers --------------------------------------

fn unmarshal_nullable<T>(src: const u8[:], dec: jsontext::Decoder&, out: Nullable<T>&, opts: Options&, err: Error&) -> bool {
    if jsontext::peek_kind(dec) == jsontext::Kind.Null {
        guard jsontext::read_null(dec) else { return set_semantic_dec(err, dec, "expected null"); }
        out.has = false;
        return true;
    }
    guard unmarshal_json_from(src, dec, out.val, opts, err) else { return false; }
    out.has = true;
    return true;
}

fn unmarshal_enum_slow<E>(src: const u8[:], dec: jsontext::Decoder&, out: E&, err: Error&) -> bool {
    var s: i64 = 0;
    var l: i64 = 0;
    var esc = false;
    var ok = false;
    if dec.fast {
        var pos = dec.pos;
        s, l, esc, ok = jsontext::scan_string_src(src, pos, dec.check_utf8 && !dec.opts.allow_invalid_utf8);
        dec.pos = pos;
    } else {
        s, l, esc, ok = jsontext::read_string_span(dec);
    }
    guard ok else { return set_semantic_dec(err, dec, "expected enum string"); }
    let raw = src[s..s + l];
    if !esc {
        const for <N, V> in variants<E> {
            if raw == N { out = V; return true; }
        }
    } else {
        var tmp: u8[..64] = "";
        guard jsontext::unescape_into(raw, tmp, true) else { return set_semantic_dec(err, dec, "invalid escape"); }
        const for <N, V> in variants<E> {
            if tmp == N { out = V; return true; }
        }
    }
    return set_semantic_dec(err, dec, "unknown enum variant");
}

inline fn unmarshal_enum<E>(src: const u8[:], dec: jsontext::Decoder&, out: E&, opts: Options&, err: Error&) -> bool {
    var p = dec.pos;
    var slen: i64 = -1;
    if dec.fast && p >= 0 && p < src.len {
        if src[p] != '"' { p = jsontext::skip_ws_src(src, p); }
        if p >= 0 && p + 25 <= src.len && src[p] == '"' {
            slen = jsontext::scan_string_len_fast(src, p + 1, dec.check_utf8 && !dec.opts.allow_invalid_utf8);
        }
    }
    guard slen >= 0 && slen <= 23 else {
        return unmarshal_enum_slow(src, dec, out, err);
    }
    let start = p + 1;
    let w = src[start..start + 24];
    let raw = w[..slen];
    const for <N, V> in variants<E> {
        if raw == N { out = V; dec.pos = start + slen + 1; return true; }
    }
    dec.pos = p;
    return set_semantic_dec(err, dec, "unknown enum variant");
}

fn unmarshal_array_stream<T>(src: const u8[:], dec: jsontext::Decoder&, out: T[>..]&, opts: Options&, err: Error&) -> bool {
    let p0 = jsontext::skip_ws(dec.src, dec.cls, dec.pos);
    if p0 < dec.src.len && dec.src[p0] == 'n' {
        guard jsontext::read_null(dec) else { return set_semantic_dec(err, dec, "expected null"); }
        return true;
    }
    guard jsontext::begin_array(dec) else { return set_semantic_dec(err, dec, "expected array"); }
    while jsontext::has_next_element(dec) {
        out.push(default_value<T>());
        guard unmarshal_json_from(src, dec, out[out.len - 1], opts, err) else { return false; }
    }
    guard dec.err.ok else { return set_syntax_err(err, "unmarshal", dec.err); }
    return true;
}

fn unmarshal_array<T>(src: const u8[:], dec: jsontext::Decoder&, out: T[>..]&, opts: Options&, err: Error&) -> bool {
    out.clear();
    if !dec.fast {
        return unmarshal_array_stream(src, dec, out, opts, err);
    }
    var pos = dec.pos;
    guard pos >= 0 else { return set_semantic_dec(err, dec, "expected array"); }
    if pos < src.len && src[pos] != '[' { pos = jsontext::skip_ws_src(src, pos); }
    if pos < src.len && src[pos] == 'n' {
        guard jsontext::scan_null_src(src, pos) else { dec.pos = pos; return set_semantic_dec(err, dec, "expected null"); }
        dec.pos = pos;
        return true;
    }
    guard pos < src.len && src[pos] == '[' else { dec.pos = pos; return set_semantic_dec(err, dec, "expected array"); }
    guard dec.depth < dec.st.max_depth else { dec.pos = pos; jsontext::dec_fail(dec, "exceeded max nesting depth"); return set_syntax_err(err, "unmarshal", dec.err); }
    dec.depth += 1;
    pos += 1;
    if pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
    if pos < src.len && src[pos] == ']' {
        dec.pos = pos + 1;
        dec.depth -= 1;
        return true;
    }
    let init_elem = default_value<T>();
    loop {
        const if same<T, i64> {
            if !opts.stringify_numbers {
                var v: i64 = 0;
                let np = jsontext::scan_int_into(src, pos, v);
                guard np >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected i64"); }
                pos = np;
                out.push(v);
            } else {
                let elem .= out.push(0);
                dec.pos = pos;
                dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
                pos = dec.pos;
            }
        } else const if same<T, i32> {
            if !opts.stringify_numbers {
                var v: i64 = 0;
                let np = jsontext::scan_int_into(src, pos, v);
                guard np >= 0 && v >= -2147483648 && v <= 2147483647 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected i32"); }
                pos = np;
                out.push(v as! i32);
            } else {
                let elem .= out.push(0);
                dec.pos = pos;
                dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
                pos = dec.pos;
            }
        } else const if same<T, f64> {
            if !opts.stringify_numbers {
                var v: f64 = 0.0;
                let np = jsontext::scan_float_into(src, pos, v);
                guard np >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected f64"); }
                pos = np;
                out.push(v);
            } else {
                let elem .= out.push(0.0);
                dec.pos = pos;
                dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
                pos = dec.pos;
            }
        } else const if same<T, bool> {
            var v = false;
            let np = jsontext::scan_bool_into(src, pos, v);
            guard np >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected bool"); }
            pos = np;
            out.push(v);
        } else {
            let elem .= out.push(init_elem);
            dec.pos = pos;
            dec.st.cur_state = jsontext::ST_TOP_BEFORE;
            guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
            pos = dec.pos;
        }
        if pos < src.len && src[pos] == ',' {
            pos += 1;
            continue;
        }
        if pos < src.len && src[pos] == ']' {
            dec.pos = pos + 1;
            dec.depth -= 1;
            return true;
        }
        pos = jsontext::skip_ws_src(src, pos);
        guard pos < src.len else { dec.pos = pos; jsontext::dec_fail(dec, "unexpected EOF in array"); return set_syntax_err(err, "unmarshal", dec.err); }
        let c = src[pos];
        if c == ',' {
            pos += 1;
            continue;
        }
        if c == ']' {
            dec.pos = pos + 1;
            dec.depth -= 1;
            return true;
        }
        dec.pos = pos;
        jsontext::dec_fail(dec, "expected ',' or ']' in array");
        return set_syntax_err(err, "unmarshal", dec.err);
    }
}

fn unmarshal_lim_array_stream<E, A>(src: const u8[:], dec: jsontext::Decoder&, out: A&, opts: Options&, err: Error&) -> bool {
    let p0 = jsontext::skip_ws(dec.src, dec.cls, dec.pos);
    if p0 < dec.src.len && dec.src[p0] == 'n' {
        guard jsontext::read_null(dec) else { return set_semantic_dec(err, dec, "expected null"); }
        return true;
    }
    guard jsontext::begin_array(dec) else { return set_semantic_dec(err, dec, "expected array"); }
    while jsontext::has_next_element(dec) {
        guard out.len < out.cap else { return set_semantic_dec(err, dec, "array exceeds fixed capacity"); }
        out.push(default_value<E>());
        guard unmarshal_json_from(src, dec, out[out.len - 1], opts, err) else { return false; }
    }
    guard dec.err.ok else { return set_syntax_err(err, "unmarshal", dec.err); }
    return true;
}

fn unmarshal_lim_array<E, A>(src: const u8[:], dec: jsontext::Decoder&, out: A&, opts: Options&, err: Error&) -> bool {
    out.clear();
    if !dec.fast {
        return unmarshal_lim_array_stream<E>(src, dec, out, opts, err);
    }
    var pos = dec.pos;
    guard pos >= 0 else { return set_semantic_dec(err, dec, "expected array"); }
    if pos < src.len && src[pos] != '[' { pos = jsontext::skip_ws_src(src, pos); }
    if pos < src.len && src[pos] == 'n' {
        guard jsontext::scan_null_src(src, pos) else { dec.pos = pos; return set_semantic_dec(err, dec, "expected null"); }
        dec.pos = pos;
        return true;
    }
    guard pos < src.len && src[pos] == '[' else { dec.pos = pos; return set_semantic_dec(err, dec, "expected array"); }
    guard dec.depth < dec.st.max_depth else { dec.pos = pos; jsontext::dec_fail(dec, "exceeded max nesting depth"); return set_syntax_err(err, "unmarshal", dec.err); }
    dec.depth += 1;
    pos += 1;
    if pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
    if pos < src.len && src[pos] == ']' {
        dec.pos = pos + 1;
        dec.depth -= 1;
        return true;
    }
    let init_elem = default_value<E>();
    let zero: u8 = '0';
    loop {
        guard out.len < out.cap else { dec.pos = pos; return set_semantic_dec(err, dec, "array exceeds fixed capacity"); }
        const if same<E, i32> {
            if !opts.stringify_numbers {
                // BCE-free 16-byte window fast path for compact i32 arrays (e.g. [1,-1,3,42])
                if pos >= 0 && pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
                var fast_ok = false;
                if pos >= 0 && pos + 13 <= src.len {
                    var q = pos;
                    var neg = false;
                    if src[q] == '-' { neg = true; q += 1; }
                    let win = src[q..q + 12];
                    let d0 = win[0] - zero;
                    if d0 == 0 && (win[1] - zero) > 9 && win[1] != '.' && win[1] != 'e' && win[1] != 'E' {
                        out.push(0);
                        pos = q + 1;
                        fast_ok = true;
                    } else if d0 >= 1 && d0 <= 9 {
                        var v: i64 = d0;
                        var i: i64 = 1;
                        while i < 10 {
                            let d = win[i] - zero;
                            if d > 9 { break; }
                            v = v * 10 + d;
                            i += 1;
                        }
                        if i < 10 && win[i] != '.' && win[i] != 'e' && win[i] != 'E' {
                            out.push((if neg { -v } else { v }) as! i32);
                            pos = q + i;
                            fast_ok = true;
                        }
                    }
                }
                if !fast_ok {
                    var v: i64 = 0;
                    let np = jsontext::scan_int_into(src, pos, v);
                    guard np >= 0 && v >= -2147483648 && v <= 2147483647 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected i32"); }
                    pos = np;
                    out.push(v as! i32);
                }
            } else {
                let elem .= out.push(0);
                dec.pos = pos;
                dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
                pos = dec.pos;
            }
        } else const if same<E, i64> {
            if !opts.stringify_numbers {
                var v: i64 = 0;
                let np = jsontext::scan_int_into(src, pos, v);
                guard np >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected i64"); }
                pos = np;
                out.push(v);
            } else {
                let elem .= out.push(0);
                dec.pos = pos;
                dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
                pos = dec.pos;
            }
        } else const if same<E, f64> {
            if !opts.stringify_numbers {
                var v: f64 = 0.0;
                let np = jsontext::scan_float_into(src, pos, v);
                guard np >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected f64"); }
                pos = np;
                out.push(v);
            } else {
                let elem .= out.push(0.0);
                dec.pos = pos;
                dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
                pos = dec.pos;
            }
        } else {
            let elem .= out.push(init_elem);
            dec.pos = pos;
            dec.st.cur_state = jsontext::ST_TOP_BEFORE;
            guard unmarshal_json_from(src, dec, elem, opts, err) else { return false; }
            pos = dec.pos;
        }
        if pos < src.len && src[pos] == ',' {
            pos += 1;
            continue;
        }
        if pos < src.len && src[pos] == ']' {
            dec.pos = pos + 1;
            dec.depth -= 1;
            return true;
        }
        pos = jsontext::skip_ws_src(src, pos);
        guard pos < src.len else { dec.pos = pos; jsontext::dec_fail(dec, "unexpected EOF in array"); return set_syntax_err(err, "unmarshal", dec.err); }
        let c = src[pos];
        if c == ',' {
            pos += 1;
            continue;
        }
        if c == ']' {
            dec.pos = pos + 1;
            dec.depth -= 1;
            return true;
        }
        dec.pos = pos;
        jsontext::dec_fail(dec, "expected ',' or ']' in array");
        return set_syntax_err(err, "unmarshal", dec.err);
    }
}

// Built-in primitive array overloads
fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: i64[>..]&, opts: Options&, err: Error&) -> bool { unmarshal_array(src, dec, out, opts, err) }
fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: i32[>..]&, opts: Options&, err: Error&) -> bool { unmarshal_array(src, dec, out, opts, err) }
fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: u64[>..]&, opts: Options&, err: Error&) -> bool { unmarshal_array(src, dec, out, opts, err) }
fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: u32[>..]&, opts: Options&, err: Error&) -> bool { unmarshal_array(src, dec, out, opts, err) }
fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: f64[>..]&, opts: Options&, err: Error&) -> bool { unmarshal_array(src, dec, out, opts, err) }
fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: f32[>..]&, opts: Options&, err: Error&) -> bool { unmarshal_array(src, dec, out, opts, err) }
fn unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: bool[>..]&, opts: Options&, err: Error&) -> bool { unmarshal_array(src, dec, out, opts, err) }

// --- Generic struct & inline-string unmarshaler via `const for` -------------

fn unmarshal_escaped_member<T>(
    src:       const u8[:],
    dec:       jsontext::Decoder&,
    out:       T&,
    opts:      Options&,
    err:       Error&,
    raw_key:   const u8[:],
    seen_mask: u64&,
) -> bool {
    var ktmp: u8[..256] = "";
    let ci = opts.match_case_insensitive_names;
    let reject_dup = !opts.text.allow_duplicate_names;
    var matched = false;
    if jsontext::unescape_into(raw_key, ktmp, true) {
        var fi: u64 = 0;
        const for <N, A> in fields<T> {
            if !matched {
                let fname = field_name(out, N);
                if fname.len > 0 && key_matches(ktmp, fname, ci) {
                    let bit = (1 as u64) << fi;
                    if reject_dup && (seen_mask & bit) != 0 {
                        return set_semantic_dec(err, dec, "duplicate object member name");
                    }
                    dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                    guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                    seen_mask |= bit;
                    matched = true;
                }
            }
            fi += 1;
        }
    }
    if !matched {
        if opts.reject_unknown_members {
            return set_semantic_dec(err, dec, "unknown object member name");
        }
        dec.st.cur_state = jsontext::ST_TOP_BEFORE;
        guard jsontext::skip_value(dec) else { return set_syntax_err(err, "unmarshal", dec.err); }
    }
    return true;
}

fn check_required_fields<T>(dec: jsontext::Decoder&, out: T&, seen_mask: u64, err: Error&) -> bool {
    var fi: u64 = 0;
    const for <N, A> in fields<T> {
        const if !has_default<A> {
            let fname = field_name(out, N);
            if fname.len > 0 && (seen_mask & ((1 as u64) << fi)) == 0 {
                var msg: u8[..128] = "";
                msg.append("missing required field '");
                let avail = msg.cap - msg.len - 1;
                let n = if fname.len > avail { avail } else { fname.len };
                msg.append(fname[..n]);
                msg.push('\'');
                return set_semantic_dec(err, dec, msg);
            }
        }
        fi += 1;
    }
    return true;
}

// Fast register-cursor unordered object loop (handles out-of-order, missing, extra, escaped, and duplicate keys).
fn unmarshal_struct_unordered_fast<T>(
    src:       const u8[:],
    dec:       jsontext::Decoder&,
    out:       T&,
    opts:      Options&,
    err:       Error&,
    start_pos: i64,
    start_fst: bool,
    seen_in:   u64,
) -> bool {
    let check_utf8 = dec.check_utf8 && !dec.opts.allow_invalid_utf8;
    let ci = opts.match_case_insensitive_names;
    let reject_dup = !opts.text.allow_duplicate_names;
    var pos = start_pos;
    var first = start_fst;
    var seen_mask = seen_in;

    loop {
        if pos >= 0 && pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
        guard pos >= 0 && pos < src.len else {
            dec.pos = pos;
            jsontext::dec_fail(dec, "unexpected EOF in object");
            return set_syntax_err(err, "unmarshal", dec.err);
        }
        let c = src[pos];
        if c == '}' {
            dec.pos = pos + 1;
            dec.depth -= 1;
            if opts.require_non_default_fields {
                guard check_required_fields(dec, out, seen_mask, err) else { return false; }
            }
            return true;
        }
        if !first {
            guard c == ',' else {
                dec.pos = pos;
                jsontext::dec_fail(dec, "expected ',' or '}' in object");
                return set_syntax_err(err, "unmarshal", dec.err);
            }
            pos += 1;
            if pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
            guard pos < src.len else {
                dec.pos = pos;
                jsontext::dec_fail(dec, "unexpected EOF after ','");
                return set_syntax_err(err, "unmarshal", dec.err);
            }
        }
        first = false;
        guard src[pos] == '"' else {
            dec.pos = pos;
            jsontext::dec_fail(dec, "expected object member name");
            return set_syntax_err(err, "unmarshal", dec.err);
        }
        let ks = pos + 1;
        var kend: i64 = -1;
        var kesc = false;
        let kslen = jsontext::scan_string_len_fast(src, ks, check_utf8);
        if kslen >= 0 {
            kend = ks + kslen;
        } else {
            kend, kesc = jsontext::scan_string_end_src_slow(src, ks, check_utf8);
            guard kend >= 0 else {
                dec.pos = pos;
                jsontext::dec_fail(dec, "invalid string in object name");
                return set_syntax_err(err, "unmarshal", dec.err);
            }
        }
        pos = kend + 1;
        if pos < src.len && src[pos] != ':' { pos = jsontext::skip_ws_src(src, pos); }
        guard pos < src.len && src[pos] == ':' else {
            dec.pos = pos;
            jsontext::dec_fail(dec, "expected ':' after object name");
            return set_syntax_err(err, "unmarshal", dec.err);
        }
        pos += 1;

        let key = src[ks..kend];
        if kesc {
            dec.pos = pos;
            guard unmarshal_escaped_member(src, dec, out, opts, err, key, seen_mask) else { return false; }
            pos = dec.pos;
            continue;
        }

        let klen = key.len;
        let ktag: i64 = if klen > 0 { (klen << 8) | (key[0] as i64) } else { 0 };
        var fi: u64 = 0;
        var matched = false;
        const for <N, A, U> in fields<T> {
            if !matched {
                let fname = field_name(out, N);
                let hit = if !ci {
                    fname.len > 0 && ktag == ((fname.len << 8) | (fname[0] as i64)) && key == fname
                } else {
                    fname.len > 0 && eq_fold_ascii(key, fname)
                };
                if hit {
                    let bit = (1 as u64) << fi;
                    if reject_dup && (seen_mask & bit) != 0 {
                        dec.pos = pos;
                        return set_semantic_dec(err, dec, "duplicate object member name");
                    }
                    const if same<U, i64> {
                        if !opts.stringify_numbers {
                            let vp = jsontext::scan_int_into(src, pos, out.A);
                            guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected i64"); }
                            pos = vp;
                        } else {
                            dec.pos = pos;
                            dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                            guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                            pos = dec.pos;
                        }
                    } else const if same<U, f64> {
                        if !opts.stringify_numbers {
                            let vp = jsontext::scan_float_into(src, pos, out.A);
                            guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected f64"); }
                            pos = vp;
                        } else {
                            dec.pos = pos;
                            dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                            guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                            pos = dec.pos;
                        }
                    } else const if same<U, bool> {
                        let vp = jsontext::scan_bool_into(src, pos, out.A);
                        guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected bool"); }
                        pos = vp;
                    } else const if same<U, const u8[:]> {
                        let vp = jsontext::scan_string_borrowed(src, pos, out.A, check_utf8);
                        guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected unescaped string"); }
                        pos = vp;
                    } else const if same<U, u8[..8]> || same<U, u8[..16]> || same<U, u8[..24]> || same<U, u8[..32]>
                                 || same<U, u8[..48]> || same<U, u8[..64]> || same<U, u8[..128]> || same<U, u8[..256]> {
                        let vp = jsontext::scan_string_into(src, pos, out.A, check_utf8);
                        guard vp >= 0 else {
                            dec.pos = pos;
                            return set_semantic_dec(err, dec, "string exceeds capacity or invalid escape");
                        }
                        pos = vp;
                    } else {
                        dec.pos = pos;
                        dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                        guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                        pos = dec.pos;
                    }
                    seen_mask |= bit;
                    matched = true;
                }
            }
            fi += 1;
        }
        if matched { continue; }

        if opts.reject_unknown_members {
            dec.pos = pos;
            return set_semantic_dec(err, dec, "unknown object member name");
        }
        let next_pos = jsontext::skip_value_src(src, pos, dec.st.max_depth, dec.depth, check_utf8);
        if next_pos >= 0 {
            pos = next_pos;
            continue;
        }
        // Slow diagnostic fallback on malformed skipped value
        dec.pos = pos;
        dec.st.cur_state = jsontext::ST_TOP_BEFORE;
        guard jsontext::skip_value(dec) else { return set_syntax_err(err, "unmarshal", dec.err); }
        pos = dec.pos;
    }
}

// Streaming StateMachine struct unmarshaler (used by unmarshal_decode on an existing jsontext::Decoder).
fn unmarshal_struct_stream<T>(src: const u8[:], dec: jsontext::Decoder&, out: T&, opts: Options&, err: Error&) -> bool {
    guard jsontext::begin_object(dec) else { return set_semantic_dec(err, dec, "expected object"); }

    var seen_mask: u64 = 0;
    let ci = opts.match_case_insensitive_names;
    let reject_dup = !opts.text.allow_duplicate_names;

    loop {
        let ks, kl, kesc, more = jsontext::next_member(dec);
        guard dec.err.ok else { return set_syntax_err(err, "unmarshal", dec.err); }
        if !more { break; }

        let key = src[ks..ks + kl];
        if kesc {
            guard unmarshal_escaped_member(src, dec, out, opts, err, key, seen_mask) else { return false; }
            continue;
        }

        var matched = false;
        var fi: u64 = 0;
        const for <N, A> in fields<T> {
            if !matched {
                let fname = field_name(out, N);
                if fname.len > 0 && (if !ci { key == fname } else { eq_fold_ascii(key, fname) }) {
                    let bit = (1 as u64) << fi;
                    if reject_dup && (seen_mask & bit) != 0 {
                        return set_semantic_dec(err, dec, "duplicate object member name");
                    }
                    guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                    seen_mask |= bit;
                    matched = true;
                }
            }
            fi += 1;
        }

        if !matched {
            if opts.reject_unknown_members {
                return set_semantic_dec(err, dec, "unknown object member name");
            }
            guard jsontext::skip_value(dec) else { return set_syntax_err(err, "unmarshal", dec.err); }
        }
    }

    if opts.require_non_default_fields {
        guard check_required_fields(dec, out, seen_mask, err) else { return false; }
    }
    return true;
}

fn unmarshal_json_from<T>(src: const u8[:], dec: jsontext::Decoder&, out: T&, opts: Options&, err: Error&) -> bool {
    const for <C> in [8, 16, 24, 32, 48, 64, 128, 256] {
        const if same<T, u8[..C]> {
            var s: i64 = 0;
            var l: i64 = 0;
            var esc = false;
            var ok = false;
            if dec.fast {
                var pos = dec.pos;
                s, l, esc, ok = jsontext::scan_string_src(src, pos, dec.check_utf8 && !dec.opts.allow_invalid_utf8);
                dec.pos = pos;
            } else {
                s, l, esc, ok = jsontext::read_string_span(dec);
            }
            guard ok else { return set_semantic_dec(err, dec, "expected string"); }
            guard jsontext::unescape_into(src[s..s + l], out, esc) else {
                return set_semantic_dec(err, dec, "string exceeds capacity or invalid escape");
            }
            return true;
        }
    }

    if !dec.fast {
        return unmarshal_struct_stream(src, dec, out, opts, err);
    }

    let check_utf8 = dec.check_utf8 && !dec.opts.allow_invalid_utf8;
    var pos = dec.pos;
    guard pos >= 0 else { return set_semantic_dec(err, dec, "expected object"); }
    if pos < src.len && src[pos] != '{' { pos = jsontext::skip_ws_src(src, pos); }
    guard pos < src.len && src[pos] == '{' else { dec.pos = pos; return set_semantic_dec(err, dec, "expected object"); }
    guard dec.depth < dec.st.max_depth else { dec.pos = pos; jsontext::dec_fail(dec, "exceeded max nesting depth"); return set_syntax_err(err, "unmarshal", dec.err); }
    dec.depth += 1;
    pos += 1;

    // Speculative in-order field matching (zero key-scan, zero cls, zero StateMachine traffic);
    // single handoff at the bottom to `unmarshal_struct_unordered_fast` (GS_NOINLINE) keeps registers clean.
    var seen_mask: u64 = 0;
    var first = true;
    var in_order = true;
    var fi: u64 = 0;
    const for <N, A, U> in fields<T> {
        if in_order {
            let fname = field_name(out, N);
            if fname.len > 0 {
                var np = jsontext::consume_key_fast(src, pos, fname, first);
                if np < 0 {
                    // Only call out-of-line whitespace-tolerant matcher if whitespace or a matching first char could be present.
                    let maybe_ws = pos < src.len && (src[pos] <= ' '
                        || (first && src[pos] == '"' && pos + 1 < src.len && src[pos + 1] == fname[0])
                        || (!first && src[pos] == ',' && pos + 1 < src.len && (src[pos + 1] <= ' '
                            || (src[pos + 1] == '"' && pos + 2 < src.len && src[pos + 2] == fname[0]))));
                    if maybe_ws {
                        np = jsontext::match_key_ws(src, pos, fname, first);
                    }
                }
                if np >= 0 {
                    pos = np;
                    const if same<U, i64> {
                        if !opts.stringify_numbers {
                            let vp = jsontext::scan_int_into(src, pos, out.A);
                            guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected i64"); }
                            pos = vp;
                        } else {
                            dec.pos = pos;
                            dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                            guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                            pos = dec.pos;
                        }
                    } else const if same<U, f64> {
                        if !opts.stringify_numbers {
                            let vp = jsontext::scan_float_into(src, pos, out.A);
                            guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected f64"); }
                            pos = vp;
                        } else {
                            dec.pos = pos;
                            dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                            guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                            pos = dec.pos;
                        }
                    } else const if same<U, bool> {
                        let vp = jsontext::scan_bool_into(src, pos, out.A);
                        guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected bool"); }
                        pos = vp;
                    } else const if same<U, const u8[:]> {
                        let vp = jsontext::scan_string_borrowed(src, pos, out.A, check_utf8);
                        guard vp >= 0 else { dec.pos = pos; return set_semantic_dec(err, dec, "expected unescaped string"); }
                        pos = vp;
                    } else const if same<U, u8[..8]> || same<U, u8[..16]> || same<U, u8[..24]> || same<U, u8[..32]>
                                 || same<U, u8[..48]> || same<U, u8[..64]> || same<U, u8[..128]> || same<U, u8[..256]> {
                        let vp = jsontext::scan_string_into(src, pos, out.A, check_utf8);
                        guard vp >= 0 else {
                            dec.pos = pos;
                            return set_semantic_dec(err, dec, "string exceeds capacity or invalid escape");
                        }
                        pos = vp;
                    } else {
                        dec.pos = pos;
                        dec.st.cur_state = jsontext::ST_TOP_BEFORE;
                        guard unmarshal_json_from(src, dec, out.A, opts, err) else { return false; }
                        pos = dec.pos;
                    }
                    seen_mask |= (1 as u64) << fi;
                    first = false;
                } else {
                    in_order = false;
                }
            }
        }
        fi += 1;
    }

    if in_order && pos < src.len && src[pos] != '}' {
        pos = jsontext::skip_ws_src(src, pos);
    }
    guard in_order && pos < src.len && src[pos] == '}' else {
        return unmarshal_struct_unordered_fast(src, dec, out, opts, err, pos, first, seen_mask);
    }
    // Every non-ignored field of T was matched in-order above, so all required fields are present.
    dec.pos = pos + 1;
    dec.depth -= 1;
    return true;
}

// --- Public top-level Unmarshal APIs ----------------------------------------

fn unmarshal_decode<T>(src: const u8[:], dec: jsontext::Decoder&, out: T&, opts: Options = Options { .. }) -> Error {
    var err = no_error();
    let _ = unmarshal_json_from(src, dec, out, opts, err);
    return err;
}

// Unmarshal JSON bytes in-place into `out` (supports `root struct` and buffer reuse).
fn unmarshal<T>(src: const u8[:], out: T&, opts: Options = Options { .. }) -> Error {
    var dec = jsontext::Decoder {
        src:  src,
        cls:  "",
        opts: opts.text,
        st:   jsontext::StateMachine { max_depth: opts.text.max_depth, .. },
        fast: true,
        ..
    };
    var err = no_error();
    guard unmarshal_json_from(src, dec, out, opts, err) else { return err; }
    dec.st.cur_state = jsontext::ST_TOP_AFTER;
    guard jsontext::finish(dec) else { return from_syntax("unmarshal", dec.err); }
    return err;
}

// Unmarshal JSON bytes into a freshly constructed plain struct `T`.
fn unmarshal<T>(src: const u8[:], opts: Options = Options { .. }) -> T, Error {
    var out = default_value<T>();
    var dec = jsontext::Decoder {
        src:  src,
        cls:  "",
        opts: opts.text,
        st:   jsontext::StateMachine { max_depth: opts.text.max_depth, .. },
        fast: true,
        ..
    };
    var err = no_error();
    guard unmarshal_json_from(src, dec, out, opts, err) else { return out, err; }
    dec.st.cur_state = jsontext::ST_TOP_AFTER;
    guard jsontext::finish(dec) else { return out, from_syntax("unmarshal", dec.err); }
    return out, err;
}
