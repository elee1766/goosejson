// Linkless single-array JSON tree DOM powered by Goose's "trees in one array" (spec §3.4 / §7.8):
// - `Value..` + `Member`: entire arbitrarily-nested JSON tree packed in one contiguous byte buffer
// - Zero heap pointers and zero 4-byte `next`/`first` links (saves 8 B/node over `PackedNode`,
//   plus drops empty keys on array elements)
// - Built in place in a single recursive pass (`recursive fn` + long-distance `return ... from`)
// - O(1) subtree skipping during sequential `for` traversal, built-in `copy(subtree)` / `==` / `print`,
//   and direct `to_bytes` / verified `from_bytes` binary snapshots with zero links to validate
// - Embeddable directly as a dynamic/untyped field (`extra: json::Value..`) inside packed structs
namespace json;

import std;
import jsontext.token;
import jsontext.state;
import jsontext.scan;
import jsontext.decode;
import jsontext.encode;
import .options;
import .error;
import .packed;

struct Member {
    key: u8[varint],
    val: Value..,
}

enum Value {
    Null,
    Bool { v: bool },
    Int { v: i64 },
    Num { v: f64 },
    Str { s: u8[varint] },
    Arr { elems: Value..[] },
    Obj { members: Member[] },
}

struct TreeCtx {
    src:        const u8[:],
    pos:        i64   = 0,
    check_utf8: bool  = true,
    max_depth:  i32   = 128,
    err:        Error = Error { .. },
}

fn tree_fail(pos: i64, msg: const u8[:]) -> Error {
    var e = Error { kind: ErrorKind.Syntax, byte_offset: pos, .. };
    e.action.append("parse_tree");
    let n = if msg.len > e.msg.cap { e.msg.cap } else { msg.len };
    e.msg.append(msg[..n]);
    return e;
}

// Slow string scanner for `Value..` (long >23B or escaped strings; reuses caller's `scratch`).
fn tree_scan_str_slow(
    ctx:     TreeCtx&,
    scratch: u8[>..]&,
    ok:      bool&,
) -> const u8[:] {
    let src = ctx.src;
    var p = ctx.pos;
    if p >= 0 && p < src.len && src[p] != '"' { p = jsontext::skip_ws_src(src, p); }
    guard p >= 0 && p < src.len && src[p] == '"' else { ctx.pos = p; ok = false; return ""; }
    let start = p + 1;
    let end, escaped = jsontext::scan_string_end_src_slow(src, start, ctx.check_utf8);
    guard end >= 0 else { ctx.pos = p; ok = false; return ""; }
    ctx.pos = end + 1;
    ok = true;
    if !escaped { return src[start..end]; }
    scratch.clear();
    guard jsontext::unescape_into(src[start..end], scratch, true) else { ctx.pos = p; ok = false; return ""; }
    return scratch[..];
}

// Inline fast-path string scanner for `Value..` (SWAR <=23B unescaped ASCII zero-copy).
inline fn tree_scan_str(
    ctx:     TreeCtx&,
    scratch: u8[>..]&,
    ok:      bool&,
) -> const u8[:] {
    let src = ctx.src;
    let p = ctx.pos;
    if p >= 0 && p + 25 <= src.len && src[p] == '"' {
        let start = p + 1;
        let slen = jsontext::scan_string_len_fast(src, start, ctx.check_utf8);
        if slen >= 0 && slen <= 23 {
            ctx.pos = start + slen + 1;
            ok = true;
            return src[start..start + slen];
        }
    }
    return tree_scan_str_slow(ctx, scratch, ok);
}

// Skip whitespace if the current byte is <= ' '.
inline fn tree_skip_ws(ctx: TreeCtx&) {
    if ctx.pos < ctx.src.len && ctx.src[ctx.pos] <= ' ' {
        ctx.pos = jsontext::skip_ws_src(ctx.src, ctx.pos);
    }
}

recursive fn parse_tree_elements(
    ctx:     TreeCtx&,
    scratch: u8[>..]&,
    depth:   i32,
) -> Value..[>..] {
    var out: Value..[>..] = [];
    let src = ctx.src;
    let n = src.len;
    tree_skip_ws(ctx);
    if ctx.pos >= n {
        ctx.err = tree_fail(ctx.pos, "unexpected EOF in array");
        return Value.Null from parse_tree_root;
    }
    if src[ctx.pos] == ']' {
        ctx.pos += 1;
        return out;
    }
    loop {
        out.push(parse_tree_val(ctx, scratch, depth));
        tree_skip_ws(ctx);
        if ctx.pos >= n {
            ctx.err = tree_fail(ctx.pos, "unexpected EOF in array");
            return Value.Null from parse_tree_root;
        }
        let ch = src[ctx.pos];
        if ch == ',' {
            ctx.pos += 1;
            tree_skip_ws(ctx);
            continue;
        }
        if ch == ']' {
            ctx.pos += 1;
            return out;
        }
        ctx.err = tree_fail(ctx.pos, "expected ',' or ']'");
        return Value.Null from parse_tree_root;
    }
}

recursive fn parse_tree_members(
    ctx:     TreeCtx&,
    scratch: u8[>..]&,
    depth:   i32,
) -> Member[>..] {
    var out: Member[>..] = [];
    let src = ctx.src;
    let n = src.len;
    tree_skip_ws(ctx);
    if ctx.pos >= n {
        ctx.err = tree_fail(ctx.pos, "unexpected EOF in object");
        return Value.Null from parse_tree_root;
    }
    if src[ctx.pos] == '}' {
        ctx.pos += 1;
        return out;
    }
    loop {
        var kok = false;
        let k = tree_scan_str(ctx, scratch, kok);
        if !kok {
            ctx.err = tree_fail(ctx.pos, "expected object member name");
            return Value.Null from parse_tree_root;
        }
        if ctx.pos < n && src[ctx.pos] != ':' { ctx.pos = jsontext::skip_ws_src(src, ctx.pos); }
        if ctx.pos >= n || src[ctx.pos] != ':' {
            ctx.err = tree_fail(ctx.pos, "expected ':'");
            return Value.Null from parse_tree_root;
        }
        ctx.pos += 1;
        tree_skip_ws(ctx);
        // `key` is serialized into `out` before `parse_tree_val` executes, so `scratch` is safe to reuse.
        out.push(Member {
            key: k,
            val: parse_tree_val(ctx, scratch, depth),
        });
        tree_skip_ws(ctx);
        if ctx.pos >= n {
            ctx.err = tree_fail(ctx.pos, "unexpected EOF in object");
            return Value.Null from parse_tree_root;
        }
        let ch = src[ctx.pos];
        if ch == ',' {
            ctx.pos += 1;
            tree_skip_ws(ctx);
            continue;
        }
        if ch == '}' {
            ctx.pos += 1;
            return out;
        }
        ctx.err = tree_fail(ctx.pos, "expected ',' or '}'");
        return Value.Null from parse_tree_root;
    }
}

recursive fn parse_tree_val(
    ctx:     TreeCtx&,
    scratch: u8[>..]&,
    depth:   i32,
) -> Value.. {
    let src = ctx.src;
    if ctx.pos >= src.len {
        ctx.err = tree_fail(ctx.pos, "unexpected EOF");
        return Value.Null from parse_tree_root;
    }
    let c = src[ctx.pos];
    if c == '"' {
        var sok = false;
        let s = tree_scan_str(ctx, scratch, sok);
        if !sok {
            ctx.err = tree_fail(ctx.pos, "invalid string");
            return Value.Null from parse_tree_root;
        }
        return Value.Str { s: s };
    }
    if c == '{' {
        if depth >= ctx.max_depth {
            ctx.err = tree_fail(ctx.pos, "exceeded max nesting depth");
            return Value.Null from parse_tree_root;
        }
        ctx.pos += 1;
        return Value.Obj {
            members: parse_tree_members(ctx, scratch, depth + 1),
        };
    }
    if c == '[' {
        if depth >= ctx.max_depth {
            ctx.err = tree_fail(ctx.pos, "exceeded max nesting depth");
            return Value.Null from parse_tree_root;
        }
        ctx.pos += 1;
        return Value.Arr {
            elems: parse_tree_elements(ctx, scratch, depth + 1),
        };
    }
    if c == '-' || (c >= '0' && c <= '9') {
        var iv: i64 = 0;
        let ip = jsontext::scan_int_into(src, ctx.pos, iv);
        if ip >= 0 {
            ctx.pos = ip;
            return Value.Int { v: iv };
        }
        var fv: f64 = 0.0;
        let fp = jsontext::scan_float_into(src, ctx.pos, fv);
        if fp >= 0 {
            ctx.pos = fp;
            return Value.Num { v: fv };
        }
        ctx.err = tree_fail(ctx.pos, "invalid number");
        return Value.Null from parse_tree_root;
    }
    if c == 't' || c == 'f' {
        var bv = false;
        let np = jsontext::scan_bool_into(src, ctx.pos, bv);
        if np < 0 {
            ctx.err = tree_fail(ctx.pos, "invalid bool");
            return Value.Null from parse_tree_root;
        }
        ctx.pos = np;
        return Value.Bool { v: bv };
    }
    if c == 'n' {
        if !jsontext::scan_null_src(src, ctx.pos) {
            ctx.err = tree_fail(ctx.pos, "invalid null");
            return Value.Null from parse_tree_root;
        }
        return Value.Null;
    }
    ctx.err = tree_fail(ctx.pos, "unexpected character");
    return Value.Null from parse_tree_root;
}

// Single-value recursive entry target for long-distance error returns (`return ... from parse_tree_root`).
fn parse_tree_root(ctx: TreeCtx&, scratch: u8[>..]&) -> Value.. {
    return parse_tree_val(ctx, scratch, 0);
}

// Parse a JSON document directly into a single linkless `Value..` tree.
fn parse_value(src: const u8[:], opts: jsontext::Options = jsontext::Options { .. }) -> Value.., Error {
    let max_depth = if opts.max_depth < 128 { opts.max_depth } else { 128 };
    var ctx = TreeCtx {
        src:        src,
        pos:        jsontext::skip_ws_src(src, 0),
        check_utf8: !opts.allow_invalid_utf8,
        max_depth:  max_depth,
        err:        no_error(),
    };
    var scratch: u8[>..] = [];
    let v = parse_tree_root(ctx, scratch);
    if !is_ok(ctx.err) { return Value.Null, ctx.err; }
    ctx.pos = jsontext::skip_ws_src(src, ctx.pos);
    if ctx.pos != src.len {
        return Value.Null, tree_fail(ctx.pos, "unexpected trailing tokens");
    }
    return v, no_error();
}

// Parse a JSON document into a `Value..[>..]` container (reusable across parses; directly serializable with `to_bytes`).
fn parse_tree(
    src:  const u8[:],
    out:  Value..[>..]&,
    opts: jsontext::Options = jsontext::Options { .. },
) -> Error {
    out.clear();
    let max_depth = if opts.max_depth < 128 { opts.max_depth } else { 128 };
    var ctx = TreeCtx {
        src:        src,
        pos:        jsontext::skip_ws_src(src, 0),
        check_utf8: !opts.allow_invalid_utf8,
        max_depth:  max_depth,
        err:        no_error(),
    };
    var scratch: u8[>..] = [];
    out.push(parse_tree_root(ctx, scratch));
    if !is_ok(ctx.err) {
        out.clear();
        return ctx.err;
    }
    ctx.pos = jsontext::skip_ws_src(src, ctx.pos);
    if ctx.pos != src.len {
        out.clear();
        return tree_fail(ctx.pos, "unexpected trailing tokens");
    }
    return no_error();
}

// ============================================================================
// Query helpers on `Value..` (O(1) subtree skip, sequential memory traversal)
// ============================================================================

inline fn tree_root(docs: const Value..[>..]&) -> const Value..&? {
    for v in docs { return v; }
    return null;
}

inline fn val_get(v: const Value..&, key: const u8[:]) -> const Value..&? {
    match v {
        Obj &o => {
            for m in o.members {
                if m.key == key { return m.val; }
            }
        },
        _ => {},
    }
    return null;
}

inline fn val_at(v: const Value..&, idx: i64) -> const Value..&? {
    match v {
        Arr &a => {
            var i: i64 = 0;
            for el in a.elems {
                if i == idx { return el; }
                i += 1;
            }
        },
        _ => {},
    }
    return null;
}

inline fn val_len(v: const Value..&) -> i64 {
    match v {
        Arr &a => a.elems.len,
        Obj &o => o.members.len,
        Str &s => s.s.len,
        _ => 0,
    }
}

inline fn val_str(v: const Value..&) -> const u8[:] {
    match v { Str &s => s.s, _ => "" }
}

inline fn val_i64(v: const Value..&) -> i64 {
    match v { Int x => x.v, Num x => x.v as! i64, _ => 0 }
}

inline fn val_f64(v: const Value..&) -> f64 {
    match v { Num x => x.v, Int x => x.v, _ => 0.0 }
}

inline fn val_bool(v: const Value..&) -> bool {
    match v { Bool b => b.v, _ => false }
}

// ============================================================================
// Marshaling `Value..` back to JSON (fast compact path + full Encoder path)
// ============================================================================

recursive fn marshal_value_compact(out: u8[>..]&, v: const Value..&) {
    match v {
        Null => { out.append("null"); },
        Bool b => { out.append(if b.v { "true" } else { "false" }); },
        Int x => { jsontext::append_i64_fast(out, x.v); },
        Num x => { jsontext::append_float(out, x.v); },
        Str &s => { jsontext::append_quoted(out, s.s, false, false); },
        Arr &a => {
            out.push('[');
            var first = true;
            for el in a.elems {
                if !first { out.push(','); }
                first = false;
                marshal_value_compact(out, el);
            }
            out.push(']');
        },
        Obj &o => {
            out.push('{');
            var first = true;
            for m in o.members {
                if !first { out.push(','); }
                first = false;
                jsontext::append_quoted(out, m.key, false, false);
                out.push(':');
                marshal_value_compact(out, m.val);
            }
            out.push('}');
        },
    }
}

recursive fn marshal_value_enc(enc: jsontext::Encoder&, v: const Value..&, err: Error&) -> bool {
    match v {
        Null => {
            guard jsontext::write_null(enc) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        },
        Bool b => {
            guard jsontext::write_bool(enc, b.v) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        },
        Int x => {
            guard jsontext::write_int(enc, x.v) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        },
        Num x => {
            guard jsontext::write_float(enc, x.v) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        },
        Str &s => {
            guard jsontext::write_string(enc, s.s) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        },
        Arr &a => {
            guard jsontext::write_begin_array(enc) else { return set_syntax_err(err, "marshal", enc.err); }
            for el in a.elems {
                guard marshal_value_enc(enc, el, err) else { return false; }
            }
            guard jsontext::write_end_array(enc) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        },
        Obj &o => {
            guard jsontext::write_begin_object(enc) else { return set_syntax_err(err, "marshal", enc.err); }
            for m in o.members {
                guard jsontext::write_string(enc, m.key) else { return set_syntax_err(err, "marshal", enc.err); }
                guard marshal_value_enc(enc, m.val, err) else { return false; }
            }
            guard jsontext::write_end_object(enc) else { return set_syntax_err(err, "marshal", enc.err); }
            return true;
        },
    }
}

fn marshal_json_to(enc: jsontext::Encoder&, v: const Value..&, opts: Options&, err: Error&) -> bool {
    if enc.compact && !opts.stringify_numbers {
        guard jsontext::enc_before_value(enc) else { return set_syntax_err(err, "marshal", enc.err); }
        marshal_value_compact(enc.out, v);
        jsontext::enc_after_scalar(enc);
        return true;
    }
    return marshal_value_enc(enc, v, err);
}

fn marshal_value(v: const Value..&, out: u8[>..]&, opts: Options = Options { .. }) -> Error {
    out.clear();
    if !opts.text.multiline && !opts.text.escape_for_html && !opts.text.escape_for_js
        && !opts.text.space_after_colon && !opts.text.space_after_comma && !opts.stringify_numbers
    {
        marshal_value_compact(out, v);
        return no_error();
    }
    var enc = jsontext::Encoder {
        out:     out,
        opts:    opts.text,
        st:      jsontext::StateMachine { max_depth: opts.text.max_depth, .. },
        compact: jsontext::is_compact_opts(opts.text),
        ..
    };
    var err = no_error();
    guard marshal_value_enc(enc, v, err) else { return err; }
    return no_error();
}

// ============================================================================
// Packed-struct integration: embed `extra: json::Value..` inside typed structs!
// ============================================================================

fn empty_packed_field(_: TypeTag<Value..>) -> Value.. { Value.Null }

fn unmarshal_packed_field(
    src:  const u8[:],
    dec:  jsontext::Decoder&,
    opts: Options&,
    err:  Error&,
    ok:   bool&,
    _:    TypeTag<Value..>,
) -> Value.. {
    if !ok { return Value.Null; }
    let max_depth = if dec.st.max_depth < 128 { dec.st.max_depth } else { 128 };
    var ctx = TreeCtx {
        src:        src,
        pos:        jsontext::skip_ws_src(src, dec.pos),
        check_utf8: dec.check_utf8 && !opts.text.allow_invalid_utf8,
        max_depth:  max_depth,
        err:        no_error(),
    };
    var scratch: u8[>..] = [];
    let v = parse_tree_root(ctx, scratch);
    if !is_ok(ctx.err) {
        dec.pos = ctx.pos;
        err = ctx.err;
        ok = false;
        return Value.Null;
    }
    dec.pos = ctx.pos;
    return v;
}
