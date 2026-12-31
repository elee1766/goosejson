// Variable-size packed struct unmarshaling (`u8[varint]`, `u8[]`, `T[varint]`, `T[]`)
// using Goose's in-place value construction and sequential grow-only arrays (`T[>..]`).
//
// Packed structs store strings and nested arrays inline at their exact byte length with
// zero heap pointers, zero fixed-capacity truncation, ~2.3x smaller memory footprint than
// fixed-capacity `[..C]` structs, and direct `to_bytes` / `from_bytes` binary serialization.
namespace jsonv2;

import std;
import jsontext.token;
import jsontext.state;
import jsontext.scan;
import jsontext.mask;
import jsontext.decode;
import .options;
import .error;
import .unmarshal;

struct TypeTag<T> {}

// --- Primitive packed value builders (construct & return value directly) ----

fn unmarshal_packed_i64(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&) -> i64 {
    if !ok { return 0; }
    if !opts.stringify_numbers {
        var v: i64 = 0;
        let vp = jsontext::scan_int_into(src, dec.pos, v);
        if vp >= 0 { dec.pos = vp; return v; }
        ok = false;
        let _ = set_semantic_dec(err, dec, "expected i64");
        return 0;
    }
    var v: i64 = 0;
    dec.st.cur_state = jsontext::ST_TOP_BEFORE;
    if !unmarshal_json_from(src, dec, v, opts, err) { ok = false; return 0; }
    return v;
}

fn unmarshal_packed_i32(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&) -> i32 {
    let v = unmarshal_packed_i64(src, dec, opts, err, ok);
    if !ok { return 0; }
    if v < -2147483648 || v > 2147483647 {
        ok = false;
        let _ = set_semantic_dec(err, dec, "i32 overflow");
        return 0;
    }
    return v as! i32;
}

fn unmarshal_packed_f64(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&) -> f64 {
    if !ok { return 0.0; }
    if !opts.stringify_numbers {
        var v: f64 = 0.0;
        let vp = jsontext::scan_float_into(src, dec.pos, v);
        if vp >= 0 { dec.pos = vp; return v; }
        ok = false;
        let _ = set_semantic_dec(err, dec, "expected f64");
        return 0.0;
    }
    var v: f64 = 0.0;
    dec.st.cur_state = jsontext::ST_TOP_BEFORE;
    if !unmarshal_json_from(src, dec, v, opts, err) { ok = false; return 0.0; }
    return v;
}

fn unmarshal_packed_bool(src: const u8[:], dec: jsontext::Decoder&, err: Error&, ok: bool&) -> bool {
    if !ok { return false; }
    var v = false;
    let vp = jsontext::scan_bool_into(src, dec.pos, v);
    if vp >= 0 { dec.pos = vp; return v; }
    ok = false;
    let _ = set_semantic_dec(err, dec, "expected bool");
    return false;
}

// Construct a packed `u8[varint]` string directly from JSON at `dec.pos` (zero-copy fast path for ASCII).
fn unmarshal_packed_str(src: const u8[:], dec: jsontext::Decoder&, err: Error&, ok: bool&) -> u8[varint] {
    if !ok { return ""; }
    let check_utf8 = dec.check_utf8 && !dec.opts.allow_invalid_utf8;
    var p = dec.pos;
    if p >= 0 && p < src.len && src[p] != '"' { p = jsontext::skip_ws_src(src, p); }
    if p >= 0 && p + 25 <= src.len && src[p] == '"' {
        let start = p + 1;
        let slen = jsontext::scan_string_len_fast(src, start, check_utf8);
        if slen >= 0 && slen <= 23 {
            dec.pos = start + slen + 1;
            return src[start..start + slen];
        }
    }
    var tmp: u8[>..] = [];
    let vp = jsontext::scan_string_into(src, p, tmp, check_utf8);
    if vp < 0 {
        dec.pos = p;
        ok = false;
        let _ = set_semantic_dec(err, dec, "expected string");
        return "";
    }
    dec.pos = vp;
    return tmp;
}

// Construct a packed `E[varint]` array directly from JSON at `dec.pos` (unbounded length, zero heap pointers).
fn unmarshal_packed_vec<E>(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&) -> E[varint] {
    var out: E[>..] = [];
    if !ok { return out; }
    if !unmarshal_array<E>(src, dec, out, opts, err) {
        ok = false;
    }
    return out;
}

// UFCS-extensible empty/default value builder for packed types (override with `TypeTag<MyType>` for custom enums/arrays).
fn empty_packed_field(_: TypeTag<i64>) -> i64 { 0 }
fn empty_packed_field(_: TypeTag<i32>) -> i32 { 0 }
fn empty_packed_field(_: TypeTag<u64>) -> u64 { 0 }
fn empty_packed_field(_: TypeTag<u32>) -> u32 { 0 }
fn empty_packed_field(_: TypeTag<f64>) -> f64 { 0.0 }
fn empty_packed_field(_: TypeTag<f32>) -> f32 { 0.0 }
fn empty_packed_field(_: TypeTag<bool>) -> bool { false }
fn empty_packed_field(_: TypeTag<const u8[:]>) -> const u8[:] { "" }
fn empty_packed_field(_: TypeTag<u8[varint]>) -> u8[varint] { "" }
fn empty_packed_field(_: TypeTag<u8[]>) -> u8[] { "" }
fn empty_packed_field(_: TypeTag<i32[varint]>) -> i32[varint] { [] }
fn empty_packed_field(_: TypeTag<i64[varint]>) -> i64[varint] { [] }
fn empty_packed_field(_: TypeTag<f64[varint]>) -> f64[varint] { [] }

fn empty_packed_field<T>(_: TypeTag<T>) -> T {
    return T {
        const for <N, A, U> in fields<T> {
            const if !has_default<A> {
                A: empty_packed_field(TypeTag<U> {}),
            },
        },
        ..
    };
}

// UFCS-extensible packed field unmarshalers (override with `TypeTag<MyType>` for custom enums or packed arrays).
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<i64>) -> i64 {
    unmarshal_packed_i64(src, dec, opts, err, ok)
}
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<i32>) -> i32 {
    unmarshal_packed_i32(src, dec, opts, err, ok)
}
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<f64>) -> f64 {
    unmarshal_packed_f64(src, dec, opts, err, ok)
}
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<bool>) -> bool {
    unmarshal_packed_bool(src, dec, err, ok)
}
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<u8[varint]>) -> u8[varint] {
    unmarshal_packed_str(src, dec, err, ok)
}
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<i32[varint]>) -> i32[varint] {
    unmarshal_packed_vec<i32>(src, dec, opts, err, ok)
}
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<i64[varint]>) -> i64[varint] {
    unmarshal_packed_vec<i64>(src, dec, opts, err, ok)
}
fn unmarshal_packed_field(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<f64[varint]>) -> f64[varint] {
    unmarshal_packed_vec<f64>(src, dec, opts, err, ok)
}
fn unmarshal_packed_field<T>(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, _: TypeTag<T>) -> T {
    unmarshal_packed_struct<T>(src, dec, opts, err, ok)
}

fn unmarshal_packed_enum<E>(src: const u8[:], dec: jsontext::Decoder&, opts: Options&, err: Error&, ok: bool&, def: E) -> E {
    if !ok { return def; }
    var v = def;
    if !unmarshal_enum(src, dec, v, opts, err) {
        ok = false;
        return def;
    }
    return v;
}

// Helper to consume an in-order field key during packed struct construction; sets `order_miss = true`
// (leaving `ok = true`) if keys are out-of-order/omitted so caller can fall back to unordered scan.
inline fn packed_expect_key(
    src:        const u8[:],
    dec:        jsontext::Decoder&,
    fname:      const u8[:],
    first:      bool&,
    ok:         bool&,
    order_miss: bool&,
) -> bool {
    if !ok || order_miss { return false; }
    var pos = dec.pos;
    var np = jsontext::consume_key_fast(src, pos, fname, first);
    if np < 0 {
        let maybe_ws = pos < src.len && (src[pos] <= ' '
            || (first && src[pos] == '"' && pos + 1 < src.len && src[pos + 1] == fname[0])
            || (!first && src[pos] == ',' && pos + 1 < src.len && (src[pos + 1] <= ' '
                || (src[pos + 1] == '"' && pos + 2 < src.len && src[pos + 2] == fname[0]))));
        if maybe_ws { np = jsontext::match_key_ws(src, pos, fname, first); }
    }
    if np < 0 {
        order_miss = true;
        return false;
    }
    dec.pos = np;
    first = false;
    return true;
}

// Unordered object scanner for packed structs: records each field's value byte offset in `fpos[0..64]`,
// validates duplicate keys / unknown members / required fields, and advances `end_pos` past '}'.
fn scan_packed_object_offsets<T>(
    src:     const u8[:],
    dec:     jsontext::Decoder&,
    opts:    Options&,
    err:     Error&,
    fpos:    i64[64]&,
    end_pos: i64&,
) -> bool {
    let check_utf8 = dec.check_utf8 && !dec.opts.allow_invalid_utf8;
    let ci = opts.match_case_insensitive_names;
    let reject_dup = !opts.text.allow_duplicate_names;
    var pos = dec.pos;
    if pos >= 0 && pos < src.len && src[pos] != '{' { pos = jsontext::skip_ws_src(src, pos); }
    guard pos >= 0 && pos < src.len && src[pos] == '{' else {
        dec.pos = pos;
        return set_semantic_dec(err, dec, "expected object");
    }
    guard dec.depth < dec.st.max_depth else {
        dec.pos = pos;
        jsontext::dec_fail(dec, "exceeded max nesting depth");
        return set_syntax_err(err, "unmarshal", dec.err);
    }
    pos += 1;
    var first = true;
    var seen_mask: u64 = 0;

    loop {
        if pos >= 0 && pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
        guard pos >= 0 && pos < src.len else {
            dec.pos = pos;
            jsontext::dec_fail(dec, "unexpected EOF in object");
            return set_syntax_err(err, "unmarshal", dec.err);
        }
        let c = src[pos];
        if c == '}' {
            end_pos = pos + 1;
            if opts.require_non_default_fields {
                var fi: u64 = 0;
                const for <N, A> in fields<T> {
                    const if !has_default<A> {
                        if (seen_mask & ((1 as u64) << fi)) == 0 {
                            dec.pos = pos;
                            return set_semantic_dec(err, dec, "missing required field");
                        }
                    }
                    fi += 1;
                }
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
        if pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
        let val_pos = pos;

        var key_buf: u8[..256] = "";
        let key: const u8[:] = if !kesc {
            src[ks..kend]
        } else {
            guard jsontext::unescape_into(src[ks..kend], key_buf, true) else {
                dec.pos = pos;
                return set_semantic_dec(err, dec, "invalid key escape");
            }
            key_buf
        };
        let klen = key.len;
        let ktag: i64 = if klen > 0 { (klen << 8) | (key[0] as i64) } else { 0 };
        var fi: u64 = 0;
        var matched = false;
        const for <N, A> in fields<T> {
            if !matched {
                let hit = if !ci {
                    ktag == ((N.len << 8) | (N[0] as i64)) && key == N
                } else {
                    eq_fold_ascii(key, N)
                };
                if hit {
                    let bit = (1 as u64) << fi;
                    if reject_dup && (seen_mask & bit) != 0 {
                        dec.pos = pos;
                        return set_semantic_dec(err, dec, "duplicate object member name");
                    }
                    fpos[fi] = val_pos;
                    seen_mask |= bit;
                    matched = true;
                }
            }
            fi += 1;
        }
        if !matched && opts.reject_unknown_members {
            dec.pos = pos;
            return set_semantic_dec(err, dec, "unknown object member name");
        }
        let next_pos = jsontext::skip_value_src(src, val_pos, dec.st.max_depth, dec.depth + 1, check_utf8);
        guard next_pos >= 0 else {
            dec.pos = val_pos;
            jsontext::dec_fail(dec, "invalid JSON value");
            return set_syntax_err(err, "unmarshal", dec.err);
        }
        pos = next_pos;
    }
}

// Construct a packed variable-size struct `T` directly from pre-indexed value offsets `fpos`.
fn build_packed_from_offsets<T>(
    src:  const u8[:],
    dec:  jsontext::Decoder&,
    opts: Options&,
    err:  Error&,
    fpos: i64[64]&,
    ok:   bool&,
) -> T {
    var fi: i64 = 0;
    return T {
        const for <N, A, U> in fields<T> {
            A: {
                let vp = fpos[fi];
                fi += 1;
                if vp >= 0 {
                    dec.pos = vp;
                    unmarshal_packed_field(src, dec, opts, err, ok, TypeTag<U> {})
                } else {
                    empty_packed_field(TypeTag<U> {})
                }
            },
        },
        ..
    };
}

// Speculative single-pass in-order constructor for a packed variable-size struct `T`.
// Streams fields in declaration order directly into the returned `T` (built in place at `out.push(...)`).
// If any key arrives out of order, sets `order_miss = true` so caller falls back to `scan_packed_object_offsets`.
fn try_packed_in_order<T>(
    src:        const u8[:],
    dec:        jsontext::Decoder&,
    opts:       Options&,
    err:        Error&,
    ok:         bool&,
    order_miss: bool&,
) -> T {
    var first = true;
    return T {
        const for <N, A, U> in fields<T> {
            A: {
                if packed_expect_key(src, dec, N, first, ok, order_miss) {
                    unmarshal_packed_field(src, dec, opts, err, ok, TypeTag<U> {})
                } else {
                    empty_packed_field(TypeTag<U> {})
                }
            },
        },
        ..
    };
}

// Generic packed struct unmarshaler (supports UFCS overrides via `TypeTag<U>` for custom enums/arrays).
// Fast path: 1-pass speculative in-order streaming; fallback: stack offset map + in-place construction.
fn unmarshal_packed_struct<T>(
    src:  const u8[:],
    dec:  jsontext::Decoder&,
    opts: Options&,
    err:  Error&,
    ok:   bool&,
) -> T {
    if !ok { return empty_packed_field(TypeTag<T> {}); }
    let obj_start = dec.pos;
    var pos = obj_start;
    if pos >= 0 && pos < src.len && src[pos] != '{' { pos = jsontext::skip_ws_src(src, pos); }
    guard pos >= 0 && pos < src.len && src[pos] == '{' else {
        dec.pos = pos;
        ok = false;
        let _ = set_semantic_dec(err, dec, "expected object");
        return empty_packed_field(TypeTag<T> {});
    }
    guard dec.depth < dec.st.max_depth else {
        dec.pos = pos;
        ok = false;
        jsontext::dec_fail(dec, "exceeded max nesting depth");
        let _ = set_syntax_err(err, "unmarshal", dec.err);
        return empty_packed_field(TypeTag<T> {});
    }

    // Quick peek: if first key matches fields<T>[0], stream single-pass in-order
    var try_in_order = false;
    var p1 = pos + 1;
    if p1 < src.len && src[p1] <= ' ' { p1 = jsontext::skip_ws_src(src, p1); }
    var checked_first = false;
    const for <N, A> in fields<T> {
        if !checked_first {
            checked_first = true;
            if p1 + N.len + 3 <= src.len && src[p1] == '"' && src[p1 + 1] == N[0] {
                try_in_order = true;
            }
        }
    }

    if try_in_order {
        dec.pos = pos + 1;
        dec.depth += 1;
        var order_miss = false;
        var cand = try_packed_in_order<T>(src, dec, opts, err, ok, order_miss);
        dec.depth -= 1;
        if !ok { return cand; }
        if !order_miss {
            var ep = dec.pos;
            if ep < src.len && src[ep] != '}' { ep = jsontext::skip_ws_src(src, ep); }
            if ep < src.len && src[ep] == '}' {
                dec.pos = ep + 1;
                return cand;
            }
        }
        // Key order diverged mid-object: rewind and construct cleanly from scanned offsets
        dec.pos = obj_start;
    }

    var fpos:    i64[64] = [-1; 64];
    var end_pos: i64     = 0;
    if !scan_packed_object_offsets<T>(src, dec, opts, err, fpos, end_pos) {
        ok = false;
        return empty_packed_field(TypeTag<T> {});
    }
    dec.depth += 1;
    let res = build_packed_from_offsets<T>(src, dec, opts, err, fpos, ok);
    dec.depth -= 1;
    dec.pos = end_pos;
    return res;
}

// Unmarshal a JSON array `[elem0, elem1, ...]` directly into a packed sequential array `T[>..]`.
fn unmarshal_packed_array<T>(
    src:  const u8[:],
    out:  T[>..]&,
    opts: Options = Options { .. },
) -> Error {
    out.clear();
    var opts_mut = opts;
    var dec = jsontext::Decoder {
        src:  src,
        cls:  "",
        opts: opts.text,
        st:   jsontext::StateMachine { max_depth: opts.text.max_depth, .. },
        fast: true,
        ..
    };
    var err = no_error();
    var pos = jsontext::skip_ws_src(src, 0);
    guard pos < src.len && src[pos] == '[' else {
        dec.pos = pos;
        let _ = set_semantic_dec(err, dec, "expected array");
        return err;
    }
    pos += 1;
    if pos < src.len && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
    if pos < src.len && src[pos] == ']' {
        dec.pos = pos + 1;
        dec.st.cur_state = jsontext::ST_TOP_AFTER;
        guard jsontext::finish(dec) else { return from_syntax("unmarshal", dec.err); }
        return no_error();
    }
    dec.depth = 1;
    loop {
        dec.pos = pos;
        var ok = true;
        out.push(unmarshal_packed_struct<T>(src, dec, opts_mut, err, ok));
        guard ok else { out.clear(); return err; }
        pos = dec.pos;
        if pos < src.len && src[pos] == ',' { pos += 1; continue; }
        if pos < src.len && src[pos] == ']' {
            dec.pos = pos + 1;
            dec.depth = 0;
            dec.st.cur_state = jsontext::ST_TOP_AFTER;
            guard jsontext::finish(dec) else { out.clear(); return from_syntax("unmarshal", dec.err); }
            return no_error();
        }
        pos = jsontext::skip_ws_src(src, pos);
        guard pos < src.len else {
            dec.pos = pos;
            out.clear();
            jsontext::dec_fail(dec, "unexpected EOF in array");
            return from_syntax("unmarshal", dec.err);
        }
        if src[pos] == ',' { pos += 1; continue; }
        if src[pos] == ']' {
            dec.pos = pos + 1;
            dec.depth = 0;
            dec.st.cur_state = jsontext::ST_TOP_AFTER;
            guard jsontext::finish(dec) else { out.clear(); return from_syntax("unmarshal", dec.err); }
            return no_error();
        }
        dec.pos = pos;
        out.clear();
        jsontext::dec_fail(dec, "expected ',' or ']' in array");
        return from_syntax("unmarshal", dec.err);
    }
}

// Unmarshal a wrapper object `{"<field>":[...]}` directly into a packed sequential array `T[>..]`.
fn unmarshal_packed_field_array<T>(
    src:   const u8[:],
    field: const u8[:],
    out:   T[>..]&,
    opts:  Options = Options { .. },
) -> Error {
    var pos = jsontext::skip_ws_src(src, 0);
    guard pos < src.len && src[pos] == '{' else {
        var e = Error { kind: ErrorKind.Semantic, .. };
        e.action.append("unmarshal");
        e.msg.append("expected object");
        return e;
    }
    pos = jsontext::skip_ws_src(src, pos + 1);
    var np = jsontext::consume_key_fast(src, pos, field, true);
    if np < 0 { np = jsontext::match_key_ws(src, pos, field, true); }
    guard np >= 0 else {
        var e = Error { kind: ErrorKind.Semantic, .. };
        e.action.append("unmarshal");
        e.msg.append("expected wrapper array field");
        return e;
    }
    var end = src.len;
    while end > np && jsontext::is_ws(src[end - 1]) { end -= 1; }
    guard end > np && src[end - 1] == '}' else {
        var e = Error { kind: ErrorKind.Syntax, .. };
        e.action.append("unmarshal");
        e.msg.append("expected closing '}'");
        return e;
    }
    return unmarshal_packed_array<T>(src[np..end - 1], out, opts);
}
