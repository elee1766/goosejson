// Compact position-independent JSON DOMs powered by Goose's memory model:
// 1. `jsonv2::Dom` (`root struct`): zero-copy borrowed DOM with 4-byte self-relative `DomNode&<u32>?`
//    links, zero per-node malloc/free, O(1) bulk drop, and iterative SWAR parsing.
// 2. `jsonv2::PackedNode` (`parse_packed_dom`): 100% self-contained position-independent binary DOM
//    combining variable-mode enums (`PackedVal..`), `u8[varint]` inline strings/keys, and 4-byte
//    self-relative links (`PackedNode&<u32>?`) — directly serializable with `to_bytes` / `from_bytes`.
namespace jsonv2;

import std;
import jsontext.token;
import jsontext.state;
import jsontext.scan;
import jsontext.decode;
import jsontext.encode;
import .options;
import .error;

// ============================================================================
// Part 1: Fast Zero-Copy Borrowed DOM (`DomNode` + `root struct Dom`)
// ============================================================================

enum DomVal {
    Null,
    Bool { v: bool },
    Int { v: i64 },
    Num { v: f64 },
    Str { s: const u8[:] },
    Arr { count: i32 },
    Obj { count: i32 },
}

struct DomNode {
    next:  DomNode&<u32>? = null,
    first: DomNode&<u32>? = null,
    key:   const u8[:]    = "",
    val:   DomVal         = DomVal.Null,
}

// `arena` is declared before `nodes` so unescaped slices into `arena` outlive `nodes`.
root struct Dom {
    arena: u8[>..]      = [],
    nodes: DomNode[>..] = [],
}

// Slow string fallback for `Dom` (long >23B or escaped strings).
fn dom_scan_string_slow(
    src:        const u8[:],
    pos_in:     i64,
    arena:      u8[>..]&,
    check_utf8: bool,
    out_pos:    i64&,
    ok:         bool&,
) -> i64, i64, bool {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] != '"' { p = jsontext::skip_ws_src(src, p); }
    guard p >= 0 && p < src.len && src[p] == '"' else { out_pos = p; ok = false; return 0, 0, false; }
    let start = p + 1;
    let end, escaped = jsontext::scan_string_end_src_slow(src, start, check_utf8);
    guard end >= 0 else { out_pos = p; ok = false; return 0, 0, false; }
    out_pos = end + 1;
    ok = true;
    if !escaped { return start, end, false; }
    var tmp: u8[>..] = [];
    guard jsontext::unescape_into(src[start..end], tmp, true) else { out_pos = p; ok = false; return 0, 0, false; }
    let a0 = arena.len;
    arena.append(tmp);
    return a0, arena.len, true;
}

// Inline fast-path string scanner for `Dom` (SWAR <=23B ASCII zero-copy).
inline fn dom_scan_string_span(
    src:        const u8[:],
    pos_in:     i64,
    arena:      u8[>..]&,
    check_utf8: bool,
    out_pos:    i64&,
    ok:         bool&,
) -> i64, i64, bool {
    if pos_in >= 0 && pos_in + 25 <= src.len && src[pos_in] == '"' {
        let start = pos_in + 1;
        let slen = jsontext::scan_string_len_fast(src, start, check_utf8);
        if slen >= 0 && slen <= 23 {
            out_pos = start + slen + 1;
            ok = true;
            return start, start + slen, false;
        }
    }
    return dom_scan_string_slow(src, pos_in, arena, check_utf8, out_pos, ok);
}

// Scan a JSON number into `DomVal.Int` (if exact i64 without '.'/'e') or `DomVal.Num` (f64).
inline fn dom_scan_number(src: const u8[:], pos_in: i64, out_pos: i64&, ok: bool&) -> DomVal {
    var iv: i64 = 0;
    let ip = jsontext::scan_int_into(src, pos_in, iv);
    if ip >= 0 {
        out_pos = ip;
        ok = true;
        return DomVal.Int { v: iv };
    }
    var fv: f64 = 0.0;
    let fp = jsontext::scan_float_into(src, pos_in, fv);
    if fp >= 0 {
        out_pos = fp;
        ok = true;
        return DomVal.Num { v: fv };
    }
    out_pos = pos_in;
    ok = false;
    return DomVal.Null;
}

fn dom_fail(pos: i64, msg: const u8[:]) -> Error {
    var e = Error { kind: ErrorKind.Syntax, byte_offset: pos, .. };
    e.action.append("dom_parse");
    let n = if msg.len > e.msg.cap { e.msg.cap } else { msg.len };
    e.msg.append(msg[..n]);
    return e;
}

// Parse JSON bytes into a fresh `dom` (`DomNode[>..]` with 4-byte self-relative links, iterative, zero malloc).
fn dom_parse(src: const u8[:], dom: Dom&, opts: jsontext::Options = jsontext::Options { .. }) -> Error {
    let check_utf8 = !opts.allow_invalid_utf8;
    let max_depth = if opts.max_depth < 128 { opts.max_depth } else { 128 };
    let n = src.len;

    // Container stack: `parents[d]` = container node index, `tails[d]` = last child index (-1 = none).
    var parents: i64[128]  = [-1; 128];
    var tails:   i64[128]  = [-1; 128];
    var is_obj:  bool[128] = [false; 128];
    var counts:  i32[128]  = [0; 128];
    var depth:   i32       = 0;

    var pos = jsontext::skip_ws_src(src, 0);
    guard pos < n else { return dom_fail(pos, "unexpected EOF"); }

    var need_comma = false;
    loop {
        var key_s: i64 = 0;
        var key_e: i64 = 0;
        var key_in_arena = false;
        if depth > 0 {
            let d = depth - 1;
            if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
            guard pos < n else { return dom_fail(pos, "unexpected EOF in container"); }
            let ch = src[pos];
            if is_obj[d] {
                if ch == '}' {
                    pos += 1;
                    dom.nodes[parents[d]].val = DomVal.Obj { count: counts[d] };
                    depth -= 1;
                    if depth == 0 { break; }
                    need_comma = true;
                    continue;
                }
                if need_comma {
                    guard ch == ',' else { return dom_fail(pos, "expected ',' or '}'"); }
                    pos += 1;
                    if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
                    guard pos < n else { return dom_fail(pos, "unexpected EOF after ','"); }
                }
                var kok = false;
                key_s, key_e, key_in_arena = dom_scan_string_span(src, pos, dom.arena, check_utf8, pos, kok);
                guard kok else { return dom_fail(pos, "expected object member name"); }
                if pos < n && src[pos] != ':' { pos = jsontext::skip_ws_src(src, pos); }
                guard pos < n && src[pos] == ':' else { return dom_fail(pos, "expected ':'"); }
                pos += 1;
                if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
            } else {
                if ch == ']' {
                    pos += 1;
                    dom.nodes[parents[d]].val = DomVal.Arr { count: counts[d] };
                    depth -= 1;
                    if depth == 0 { break; }
                    need_comma = true;
                    continue;
                }
                if need_comma {
                    guard ch == ',' else { return dom_fail(pos, "expected ',' or ']'"); }
                    pos += 1;
                    if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
                }
            }
        }

        guard pos < n else { return dom_fail(pos, "unexpected EOF"); }
        let c = src[pos];
        var val = DomVal.Null;
        var open_obj = false;
        var open_arr = false;
        var vs: i64 = 0;
        var ve: i64 = 0;
        var v_in_arena = false;
        var is_str = false;

        if c == '"' {
            var sok = false;
            vs, ve, v_in_arena = dom_scan_string_span(src, pos, dom.arena, check_utf8, pos, sok);
            guard sok else { return dom_fail(pos, "invalid string"); }
            is_str = true;
        } else if c == '{' {
            guard depth < max_depth else { return dom_fail(pos, "exceeded max nesting depth"); }
            pos += 1;
            val = DomVal.Obj { count: 0 };
            open_obj = true;
        } else if c == '[' {
            guard depth < max_depth else { return dom_fail(pos, "exceeded max nesting depth"); }
            pos += 1;
            val = DomVal.Arr { count: 0 };
            open_arr = true;
        } else if c == '-' || (c >= '0' && c <= '9') {
            var nok = false;
            val = dom_scan_number(src, pos, pos, nok);
            guard nok else { return dom_fail(pos, "invalid number"); }
        } else if c == 't' || c == 'f' {
            var bv = false;
            let np = jsontext::scan_bool_into(src, pos, bv);
            guard np >= 0 else { return dom_fail(pos, "invalid bool"); }
            pos = np;
            val = DomVal.Bool { v: bv };
        } else if c == 'n' {
            guard jsontext::scan_null_src(src, pos) else { return dom_fail(pos, "invalid null"); }
            val = DomVal.Null;
        } else {
            return dom_fail(pos, "unexpected character");
        }

        let key: const u8[:] = if key_in_arena { dom.arena[key_s..key_e] } else { src[key_s..key_e] };
        let final_val: DomVal = if is_str {
            DomVal.Str { s: if v_in_arena { dom.arena[vs..ve] } else { src[vs..ve] } }
        } else {
            val
        };
        let idx = dom.nodes.len;
        let node: DomNode& = dom.nodes.push(DomNode { key: key, val: final_val, .. });
        if depth > 0 {
            let d = depth - 1;
            if tails[d] >= 0 {
                dom.nodes[tails[d]].next .= node;
            } else {
                dom.nodes[parents[d]].first .= node;
            }
            tails[d] = idx;
            counts[d] += 1;
        }

        if open_obj || open_arr {
            parents[depth] = idx;
            tails[depth] = -1;
            is_obj[depth] = open_obj;
            counts[depth] = 0;
            depth += 1;
            need_comma = false;
        } else {
            if depth == 0 { break; }
            need_comma = true;
        }
    }

    pos = jsontext::skip_ws_src(src, pos);
    guard pos == n else { return dom_fail(pos, "unexpected trailing tokens"); }
    return no_error();
}

// Query helpers on `DomNode` (O(1) self-relative link traversal).
inline fn dom_root(dom: const Dom&) -> const DomNode&? {
    if dom.nodes.len == 0 { return null; }
    return dom.nodes[0];
}

inline fn dom_get(obj: const DomNode&, key: const u8[:]) -> const DomNode&? {
    var cur: const DomNode&? = obj.first;
    while cur {
        if cur.key == key { return cur; }
        cur .= cur.next;
    }
    return null;
}

inline fn dom_at(arr: const DomNode&, idx: i64) -> const DomNode&? {
    var cur: const DomNode&? = arr.first;
    var i:   i64             = 0;
    while cur {
        if i == idx { return cur; }
        cur .= cur.next;
        i += 1;
    }
    return null;
}

inline fn dom_str(n: const DomNode&) -> const u8[:] {
    match n.val { Str s => s.s, _ => "" }
}

inline fn dom_i64(n: const DomNode&) -> i64 {
    match n.val { Int x => x.v, Num x => x.v as! i64, _ => 0 }
}

inline fn dom_f64(n: const DomNode&) -> f64 {
    match n.val { Num x => x.v, Int x => x.v, _ => 0.0 }
}

inline fn dom_bool(n: const DomNode&) -> bool {
    match n.val { Bool b => b.v, _ => false }
}

// ============================================================================
// Part 2: Position-Independent Packed DOM (`PackedNode` with `PackedVal..` + `u8[varint]`)
// ============================================================================

enum PackedVal {
    Null,
    Bool { v: bool },
    Int { v: i64 },
    Num { v: f64 },
    Str { s: u8[varint] },
    Arr { count: i32 },
    Obj { count: i32 },
}

// Every node stores only its actual variant bytes (variable-mode `PackedVal..`),
// inline `u8[varint]` key, and 4-byte self-relative links — 100% self-contained
// flat bytes directly serializable with `to_bytes(nodes)` / `from_bytes<PackedNode[>..]>()`.
struct PackedNode {
    next:  PackedNode&<u32>? = null,
    first: PackedNode&<u32>? = null,
    key:   u8[varint]        = "",
    val:   PackedVal..       = PackedVal.Null,
}

fn scan_packed_dom_str_slice(
    src:        const u8[:],
    pos_in:     i64,
    scratch:    u8[>..]&,
    check_utf8: bool,
    out_pos:    i64&,
    ok:         bool&,
) -> const u8[:] {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] != '"' { p = jsontext::skip_ws_src(src, p); }
    if p >= 0 && p + 25 <= src.len && src[p] == '"' {
        let start = p + 1;
        let slen = jsontext::scan_string_len_fast(src, start, check_utf8);
        if slen >= 0 && slen <= 23 {
            out_pos = start + slen + 1;
            ok = true;
            return src[start..start + slen];
        }
    }
    guard p >= 0 && p < src.len && src[p] == '"' else { out_pos = p; ok = false; return ""; }
    let start = p + 1;
    let end, escaped = jsontext::scan_string_end_src_slow(src, start, check_utf8);
    guard end >= 0 else { out_pos = p; ok = false; return ""; }
    out_pos = end + 1;
    ok = true;
    if !escaped { return src[start..end]; }
    scratch.clear();
    guard jsontext::unescape_into(src[start..end], scratch, true) else { out_pos = p; ok = false; return ""; }
    return scratch[..];
}

// Parse JSON bytes into a flat, position-independent `PackedNode[>..]` array.
// Resulting `nodes` has zero external pointers and supports direct `to_bytes` / `from_bytes`.
fn parse_packed_dom(
    src:   const u8[:],
    nodes: PackedNode[>..]&,
    opts:  jsontext::Options = jsontext::Options { .. },
) -> Error {
    nodes.clear();
    let check_utf8 = !opts.allow_invalid_utf8;
    let max_depth = if opts.max_depth < 128 { opts.max_depth } else { 128 };
    let n = src.len;

    var parents: (PackedNode&?)[128] = [null; 128];
    var tails:   (PackedNode&?)[128] = [null; 128];
    var is_obj:  bool[128]           = [false; 128];
    var depth:   i32                 = 0;

    var key_scratch: u8[>..] = [];
    var val_scratch: u8[>..] = [];

    var pos = jsontext::skip_ws_src(src, 0);
    guard pos < n else { return dom_fail(pos, "unexpected EOF"); }
    var need_comma = false;

    loop {
        var key_s: i64 = 0;
        var key_e: i64 = 0;
        var key_esc = false;
        if depth > 0 {
            let d = depth - 1;
            if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
            guard pos < n else { return dom_fail(pos, "unexpected EOF in container"); }
            let ch = src[pos];
            if is_obj[d] {
                if ch == '}' {
                    pos += 1;
                    depth -= 1;
                    if depth == 0 { break; }
                    need_comma = true;
                    continue;
                }
                if need_comma {
                    guard ch == ',' else { return dom_fail(pos, "expected ',' or '}'"); }
                    pos += 1;
                    if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
                    guard pos < n else { return dom_fail(pos, "unexpected EOF after ','"); }
                }
                if pos + 25 <= n && src[pos] == '"' {
                    let ks = pos + 1;
                    let klen = jsontext::scan_string_len_fast(src, ks, check_utf8);
                    if klen >= 0 && klen <= 23 {
                        key_s = ks;
                        key_e = ks + klen;
                        pos = ks + klen + 1;
                    } else {
                        guard pos < n && src[pos] == '"' else { return dom_fail(pos, "expected object member name"); }
                        let kend, kesc = jsontext::scan_string_end_src_slow(src, ks, check_utf8);
                        guard kend >= 0 else { return dom_fail(pos, "expected object member name"); }
                        pos = kend + 1;
                        if kesc {
                            key_scratch.clear();
                            guard jsontext::unescape_into(src[ks..kend], key_scratch, true) else {
                                return dom_fail(pos, "invalid object member name");
                            }
                            key_esc = true;
                        } else {
                            key_s = ks;
                            key_e = kend;
                        }
                    }
                } else {
                    guard pos < n && src[pos] == '"' else { return dom_fail(pos, "expected object member name"); }
                    let ks = pos + 1;
                    let kend, kesc = jsontext::scan_string_end_src_slow(src, ks, check_utf8);
                    guard kend >= 0 else { return dom_fail(pos, "expected object member name"); }
                    pos = kend + 1;
                    if kesc {
                        key_scratch.clear();
                        guard jsontext::unescape_into(src[ks..kend], key_scratch, true) else {
                            return dom_fail(pos, "invalid object member name");
                        }
                        key_esc = true;
                    } else {
                        key_s = ks;
                        key_e = kend;
                    }
                }
                if pos < n && src[pos] != ':' { pos = jsontext::skip_ws_src(src, pos); }
                guard pos < n && src[pos] == ':' else { return dom_fail(pos, "expected ':'"); }
                pos += 1;
                if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
            } else {
                if ch == ']' {
                    pos += 1;
                    depth -= 1;
                    if depth == 0 { break; }
                    need_comma = true;
                    continue;
                }
                if need_comma {
                    guard ch == ',' else { return dom_fail(pos, "expected ',' or ']'"); }
                    pos += 1;
                    if pos < n && src[pos] <= ' ' { pos = jsontext::skip_ws_src(src, pos); }
                }
            }
        }
        let key: const u8[:] = if key_esc { key_scratch[..] } else { src[key_s..key_e] };

        guard pos < n else { return dom_fail(pos, "unexpected EOF"); }
        let c = src[pos];
        var open_obj = false;
        var open_arr = false;
        var cur: PackedNode&? = null;

        if c == '"' {
            var sok = false;
            let sv = scan_packed_dom_str_slice(src, pos, val_scratch, check_utf8, pos, sok);
            guard sok else { nodes.clear(); return dom_fail(pos, "invalid string"); }
            let node: PackedNode& = nodes.push(PackedNode {
                key: key,
                val: PackedVal.Str { s: sv },
                ..
            });
            cur .= node;
        } else if c == '{' {
            guard depth < max_depth else { nodes.clear(); return dom_fail(pos, "exceeded max nesting depth"); }
            pos += 1;
            let node: PackedNode& = nodes.push(PackedNode { key: key, val: PackedVal.Obj { count: 0 }, .. });
            cur .= node;
            open_obj = true;
        } else if c == '[' {
            guard depth < max_depth else { nodes.clear(); return dom_fail(pos, "exceeded max nesting depth"); }
            pos += 1;
            let node: PackedNode& = nodes.push(PackedNode { key: key, val: PackedVal.Arr { count: 0 }, .. });
            cur .= node;
            open_arr = true;
        } else if c == '-' || (c >= '0' && c <= '9') {
            var iv: i64 = 0;
            let ip = jsontext::scan_int_into(src, pos, iv);
            if ip >= 0 {
                pos = ip;
                let node: PackedNode& = nodes.push(PackedNode { key: key, val: PackedVal.Int { v: iv }, .. });
                cur .= node;
            } else {
                var fv: f64 = 0.0;
                let fp = jsontext::scan_float_into(src, pos, fv);
                guard fp >= 0 else { nodes.clear(); return dom_fail(pos, "invalid number"); }
                pos = fp;
                let node: PackedNode& = nodes.push(PackedNode { key: key, val: PackedVal.Num { v: fv }, .. });
                cur .= node;
            }
        } else if c == 't' || c == 'f' {
            var bv = false;
            let np = jsontext::scan_bool_into(src, pos, bv);
            guard np >= 0 else { nodes.clear(); return dom_fail(pos, "invalid bool"); }
            pos = np;
            let node: PackedNode& = nodes.push(PackedNode { key: key, val: PackedVal.Bool { v: bv }, .. });
            cur .= node;
        } else if c == 'n' {
            guard jsontext::scan_null_src(src, pos) else { nodes.clear(); return dom_fail(pos, "invalid null"); }
            let node: PackedNode& = nodes.push(PackedNode { key: key, val: PackedVal.Null, .. });
            cur .= node;
        } else {
            nodes.clear();
            return dom_fail(pos, "unexpected character");
        }

        if cur {
            if depth > 0 {
                let d = depth - 1;
                let t = tails[d];
                if t {
                    t.next .= cur;
                } else {
                    let p = parents[d];
                    if p { p.first .= cur; }
                }
                tails[d] .= cur;
            }
            if open_obj || open_arr {
                parents[depth] .= cur;
                tails[depth] .= null;
                is_obj[depth] = open_obj;
                depth += 1;
                need_comma = false;
            } else {
                if depth == 0 { break; }
                need_comma = true;
            }
        }
    }

    pos = jsontext::skip_ws_src(src, pos);
    guard pos == n else { nodes.clear(); return dom_fail(pos, "unexpected trailing tokens"); }
    return no_error();
}

inline fn packed_dom_root(nodes: const PackedNode[>..]&) -> const PackedNode&? {
    for n in nodes { return n; }
    return null;
}

inline fn packed_dom_get(obj: const PackedNode&, key: const u8[:]) -> const PackedNode&? {
    var cur: const PackedNode&? = obj.first;
    while cur {
        if cur.key == key { return cur; }
        cur .= cur.next;
    }
    return null;
}

inline fn packed_dom_at(arr: const PackedNode&, idx: i64) -> const PackedNode&? {
    var cur: const PackedNode&? = arr.first;
    var i:   i64                = 0;
    while cur {
        if i == idx { return cur; }
        cur .= cur.next;
        i += 1;
    }
    return null;
}

inline fn packed_dom_str(n: const PackedNode&) -> const u8[:] {
    match n.val { Str &s => s.s, _ => "" }
}

inline fn packed_dom_i64(n: const PackedNode&) -> i64 {
    match n.val { Int x => x.v, Num x => x.v as! i64, _ => 0 }
}

inline fn packed_dom_f64(n: const PackedNode&) -> f64 {
    match n.val { Num x => x.v, Int x => x.v, _ => 0.0 }
}

inline fn packed_dom_bool(n: const PackedNode&) -> bool {
    match n.val { Bool b => b.v, _ => false }
}
