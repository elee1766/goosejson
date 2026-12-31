// Semantic JSON marshaling via Goose `const for` over `jsontext::Encoder`.
// Modeled on Go's encoding/json/v2: Marshal, MarshalInto, MarshalEncode, OmitZero,
// RawValue, Nullable<T>, enums, and zero-vtable UFCS custom hooks.
namespace jsonv2;

import std;
import jsontext.token;
import jsontext.state;
import jsontext.encode;
import .options;
import .error;
import .unmarshal;

// Zero-value predicate for Options.omit_zero_struct_fields.
inline fn is_zero_val(v: i64&) -> bool { v == 0 }
inline fn is_zero_val(v: i32&) -> bool { v == 0 }
inline fn is_zero_val(v: u64&) -> bool { v == 0 }
inline fn is_zero_val(v: u32&) -> bool { v == 0 }
inline fn is_zero_val(v: f64&) -> bool { v == 0.0 }
inline fn is_zero_val(v: f32&) -> bool { v == 0.0 }
inline fn is_zero_val(v: bool&) -> bool { !v }
inline fn is_zero_val(v: (const u8[:])&) -> bool { v.len == 0 }
inline fn is_zero_val(v: u8[>..]&) -> bool { v.len == 0 }
inline fn is_zero_val(v: const u8[varint]&) -> bool { v.len == 0 }
inline fn is_zero_val(v: const u8[]&) -> bool { v.len == 0 }
inline fn is_zero_val(v: RawValue&) -> bool { v.raw.len == 0 }
inline fn is_zero_val<T>(v: T&) -> bool {
    const for <C> in [8, 16, 24, 32, 48, 64, 128, 256] {
        const if same<T, u8[..C]> { return v.len == 0; }
    }
    false
}

// --- Primitive marshal_json_to overloads (bool fast path; writes `err` only on failure) ---

fn marshal_json_to(enc: jsontext::Encoder&, v: i64&, opts: Options&, err: Error&) -> bool {
    if opts.stringify_numbers {
        var tmp: u8[..24] = "";
        format(tmp, v);
        guard jsontext::write_string(enc, tmp) else { return set_syntax_err(err, "marshal", enc.err); }
        return true;
    }
    guard jsontext::write_int(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: i32&, opts: Options&, err: Error&) -> bool {
    var x: i64 = v;
    return marshal_json_to(enc, x, opts, err);
}

fn marshal_json_to(enc: jsontext::Encoder&, v: u64&, opts: Options&, err: Error&) -> bool {
    if opts.stringify_numbers {
        var tmp: u8[..24] = "";
        format(tmp, v);
        guard jsontext::write_string(enc, tmp) else { return set_syntax_err(err, "marshal", enc.err); }
        return true;
    }
    guard jsontext::write_uint(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: u32&, opts: Options&, err: Error&) -> bool {
    var x: u64 = v;
    return marshal_json_to(enc, x, opts, err);
}

fn marshal_json_to(enc: jsontext::Encoder&, v: f64&, opts: Options&, err: Error&) -> bool {
    if opts.stringify_numbers {
        var tmp: u8[>..] = [];
        jsontext::append_float(tmp, v);
        guard jsontext::write_string(enc, tmp) else { return set_syntax_err(err, "marshal", enc.err); }
        return true;
    }
    guard jsontext::write_float(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: f32&, opts: Options&, err: Error&) -> bool {
    var x: f64 = v;
    return marshal_json_to(enc, x, opts, err);
}

fn marshal_json_to(enc: jsontext::Encoder&, v: bool&, opts: Options&, err: Error&) -> bool {
    guard jsontext::write_bool(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: (const u8[:])&, opts: Options&, err: Error&) -> bool {
    guard jsontext::write_string(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: u8[>..]&, opts: Options&, err: Error&) -> bool {
    guard jsontext::write_string(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: const u8[varint]&, opts: Options&, err: Error&) -> bool {
    guard jsontext::write_string(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: const u8[]&, opts: Options&, err: Error&) -> bool {
    guard jsontext::write_string(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_json_to(enc: jsontext::Encoder&, v: RawValue&, opts: Options&, err: Error&) -> bool {
    let raw = if v.raw.len > 0 { v.raw } else { "null" };
    guard jsontext::write_value(enc, raw) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

// --- Array, Enum, and Nullable helpers --------------------------------------

fn marshal_nullable<T>(enc: jsontext::Encoder&, v: Nullable<T>&, opts: Options&, err: Error&) -> bool {
    if !v.has {
        guard jsontext::write_null(enc) else { return set_syntax_err(err, "marshal", enc.err); }
        return true;
    }
    return marshal_json_to(enc, v.val, opts, err);
}

inline fn marshal_enum<E>(enc: jsontext::Encoder&, v: E&, opts: Options&, err: Error&) -> bool {
    if enc.compact && enc.err.ok && enc.st.cur_state == jsontext::ST_TOP_BEFORE {
        let out .= enc.out;
        match v {
            const for <N, V> in variants<E> {
                V => {
                    out.push('"');
                    out.append(N);
                    out.push('"');
                    enc.st.cur_state = jsontext::ST_TOP_AFTER;
                    return true;
                },
            },
        }
    }
    match v {
        const for <N, V> in variants<E> {
            V => {
                guard jsontext::write_string(enc, N) else { return set_syntax_err(err, "marshal", enc.err); }
                return true;
            },
        },
    }
}

fn marshal_array_compact<T>(out: u8[>..]&, enc: jsontext::Encoder&, xs: T[>..]&, opts: Options&, err: Error&) -> bool {
    out.push('[');
    const if same<T, i64> || same<T, i32> {
        for x, idx in xs {
            if idx > 0 { out.push(','); }
            jsontext::append_i64_fast(out, x);
        }
    } else const if same<T, u64> || same<T, u32> {
        for x, idx in xs {
            if idx > 0 { out.push(','); }
            jsontext::append_u64_fast(out, x);
        }
    } else const if same<T, f64> || same<T, f32> {
        for x, idx in xs {
            if idx > 0 { out.push(','); }
            jsontext::append_float(out, x);
        }
    } else const if same<T, bool> {
        for x, idx in xs {
            if idx > 0 { out.push(','); }
            out.append(if x { "true" } else { "false" });
        }
    } else {
        let saved = enc.st.cur_state;
        for &x, idx in xs {
            if idx > 0 { out.push(','); }
            enc.st.cur_state = jsontext::ST_TOP_BEFORE;
            guard marshal_json_to(enc, x, opts, err) else { return false; }
        }
        enc.st.cur_state = saved;
    }
    out.push(']');
    return true;
}

fn marshal_array<T>(enc: jsontext::Encoder&, xs: T[>..]&, opts: Options&, err: Error&) -> bool {
    if xs.len == 0 && opts.format_nil_slice_as_null {
        guard jsontext::write_null(enc) else { return set_syntax_err(err, "marshal", enc.err); }
        return true;
    }
    if enc.compact && !opts.stringify_numbers {
        guard jsontext::enc_before_value(enc) else { return set_syntax_err(err, "marshal", enc.err); }
        guard marshal_array_compact(enc.out, enc, xs, opts, err) else { return false; }
        jsontext::enc_after_scalar(enc);
        return true;
    }
    guard jsontext::write_begin_array(enc) else { return set_syntax_err(err, "marshal", enc.err); }
    for &x in xs {
        guard marshal_json_to(enc, x, opts, err) else { return false; }
    }
    guard jsontext::write_end_array(enc) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

fn marshal_lim_array_compact<A>(out: u8[>..]&, enc: jsontext::Encoder&, xs: A&, opts: Options&, err: Error&) -> bool {
    out.push('[');
    const if same<A, i32[..8]> || same<A, i32[..16]> || same<A, i64[..8]> || same<A, i64[..16]> {
        for x, idx in xs {
            if idx > 0 { out.push(','); }
            jsontext::append_i64_fast(out, x);
        }
    } else {
        let saved = enc.st.cur_state;
        for &x, idx in xs {
            if idx > 0 { out.push(','); }
            enc.st.cur_state = jsontext::ST_TOP_BEFORE;
            guard marshal_json_to(enc, x, opts, err) else { return false; }
        }
        enc.st.cur_state = saved;
    }
    out.push(']');
    return true;
}

fn marshal_lim_array<A>(enc: jsontext::Encoder&, xs: A&, opts: Options&, err: Error&) -> bool {
    if xs.len == 0 && opts.format_nil_slice_as_null {
        guard jsontext::write_null(enc) else { return set_syntax_err(err, "marshal", enc.err); }
        return true;
    }
    if enc.compact && !opts.stringify_numbers {
        guard jsontext::enc_before_value(enc) else { return set_syntax_err(err, "marshal", enc.err); }
        guard marshal_lim_array_compact(enc.out, enc, xs, opts, err) else { return false; }
        jsontext::enc_after_scalar(enc);
        return true;
    }
    guard jsontext::write_begin_array(enc) else { return set_syntax_err(err, "marshal", enc.err); }
    for &x in xs {
        guard marshal_json_to(enc, x, opts, err) else { return false; }
    }
    guard jsontext::write_end_array(enc) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

// Built-in primitive array overloads
fn marshal_json_to(enc: jsontext::Encoder&, xs: i64[>..]&, opts: Options&, err: Error&) -> bool { marshal_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: i32[>..]&, opts: Options&, err: Error&) -> bool { marshal_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: u64[>..]&, opts: Options&, err: Error&) -> bool { marshal_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: u32[>..]&, opts: Options&, err: Error&) -> bool { marshal_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: f64[>..]&, opts: Options&, err: Error&) -> bool { marshal_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: f32[>..]&, opts: Options&, err: Error&) -> bool { marshal_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: bool[>..]&, opts: Options&, err: Error&) -> bool { marshal_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: const i64[varint]&, opts: Options&, err: Error&) -> bool { marshal_lim_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: const i32[varint]&, opts: Options&, err: Error&) -> bool { marshal_lim_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: const f64[varint]&, opts: Options&, err: Error&) -> bool { marshal_lim_array(enc, xs, opts, err) }
fn marshal_json_to(enc: jsontext::Encoder&, xs: const bool[varint]&, opts: Options&, err: Error&) -> bool { marshal_lim_array(enc, xs, opts, err) }

// --- Generic struct & inline-string marshaler via `const for` ---------------

// Cold path for pretty-printed, omit-zero, or stringified-number struct marshaling.
fn marshal_struct_general<T>(enc: jsontext::Encoder&, v: T&, opts: Options&, err: Error&) -> bool {
    guard jsontext::write_begin_object(enc) else { return set_syntax_err(err, "marshal", enc.err); }
    const for <N, A> in fields<T> {
        let fname = field_name(v, N);
        if fname.len > 0 {
            var skip = false;
            if opts.omit_zero_struct_fields {
                if is_zero_val(v.A) { skip = true; }
            }
            if !skip {
                guard jsontext::write_key_plain(enc, fname) else { return set_syntax_err(err, "marshal", enc.err); }
                guard marshal_json_to(enc, v.A, opts, err) else { return false; }
            }
        }
    }
    guard jsontext::write_end_object(enc) else { return set_syntax_err(err, "marshal", enc.err); }
    return true;
}

// Direct data-stack compact struct serializer (`out` as direct param lets Goose hoist `stk->top` / `hdr->len` into registers).
fn marshal_struct_compact<T>(out: u8[>..]&, enc: jsontext::Encoder&, v: T&, opts: Options&, err: Error&) -> bool {
    out.push('{');
    var first = true;
    const for <N, A, U> in fields<T> {
        let fname = field_name(v, N);
        if fname.len > 0 {
            out.append(if first { "\"" } else { ",\"" });
            first = false;
            out.append(fname);
            const if same<U, i64> || same<U, i32> {
                out.append("\":");
                jsontext::append_i64_fast(out, v.A);
            } else const if same<U, u64> || same<U, u32> {
                out.append("\":");
                jsontext::append_u64_fast(out, v.A);
            } else const if same<U, f64> || same<U, f32> {
                out.append("\":");
                jsontext::append_float(out, v.A);
            } else const if same<U, bool> {
                out.append(if v.A { "\":true" } else { "\":false" });
            } else const if same<U, const u8[:]> || same<U, u8[>..]>
                         || same<U, u8[..8]> || same<U, u8[..16]> || same<U, u8[..24]> || same<U, u8[..32]>
                         || same<U, u8[..48]> || same<U, u8[..64]> || same<U, u8[..128]> || same<U, u8[..256]> {
                guard jsontext::append_colon_string_direct(out, enc, v.A) else { return set_syntax_err(err, "marshal", enc.err); }
            } else {
                out.append("\":");
                enc.st.cur_state = jsontext::ST_TOP_BEFORE;
                guard marshal_json_to(enc, v.A, opts, err) else { return false; }
            }
        }
    }
    out.push('}');
    return true;
}

fn marshal_json_to<T>(enc: jsontext::Encoder&, v: T&, opts: Options&, err: Error&) -> bool {
    const for <C> in [8, 16, 24, 32, 48, 64, 128, 256] {
        const if same<T, u8[..C]> {
            guard jsontext::write_string(enc, v) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        }
    }
    guard enc.compact && !opts.omit_zero_struct_fields && !opts.stringify_numbers else {
        return marshal_struct_general(enc, v, opts, err);
    }

    guard jsontext::enc_before_value(enc) else { return set_syntax_err(err, "marshal", enc.err); }
    let saved = enc.st.cur_state;
    guard marshal_struct_compact(enc.out, enc, v, opts, err) else { return false; }
    if saved == jsontext::ST_TOP_BEFORE {
        enc.st.cur_state = jsontext::ST_TOP_AFTER;
    } else {
        enc.st.cur_state = saved;
        jsontext::enc_after_scalar(enc);
    }
    return true;
}

// --- Public top-level Marshal APIs ------------------------------------------

fn marshal_encode<T>(enc: jsontext::Encoder&, v: T&, opts: Options = Options { .. }) -> Error {
    var err = no_error();
    let _ = marshal_json_to(enc, v, opts, err);
    return err;
}

fn marshal_into<T>(out: u8[>..]&, v: T&, opts: Options = Options { .. }) -> Error {
    var enc = jsontext::Encoder {
        out:     out,
        opts:    opts.text,
        st:      jsontext::StateMachine { max_depth: opts.text.max_depth, .. },
        compact: jsontext::is_compact_opts(opts.text),
        ..
    };
    var err = no_error();
    let _ = marshal_json_to(enc, v, opts, err);
    return err;
}

fn marshal<T>(v: T&, opts: Options = Options { .. }) -> u8[>..], Error {
    var out: u8[>..] = [];
    let err = marshal_into(out, v, opts);
    return out, err;
}
