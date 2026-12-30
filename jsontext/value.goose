// Raw JSON value operations: is_valid, compact, indent, and RFC 8785 canonicalize.
namespace jsontext;

import std;
import .token;
import .state;
import .scan;
import .decode;
import .encode;

fn is_valid(v: const u8[:], opts: Options = Options { .. }) -> bool {
    var cls: u8[>..] = [];
    if v.len >= 128 {
        cls.resize(v.len, 0);
        scan_build(v, cls);
    }
    var dec = Decoder { src: v, cls: cls, opts: opts, st: StateMachine { max_depth: opts.max_depth, .. }, .. };
    if !skip_value(dec) { return false; }
    return finish(dec);
}

fn compact(v: const u8[:], out: u8[>..]&, opts: Options = Options { .. }) -> SyntaxError {
    var copts = opts;
    copts.multiline = false;
    copts.indent.clear();
    copts.indent_prefix.clear();
    copts.space_after_colon = false;
    copts.space_after_comma = false;
    var enc = Encoder { out: out, opts: copts, st: StateMachine { max_depth: copts.max_depth, .. }, .. };
    let _ = write_value(enc, v);
    return enc.err;
}

fn indent(v: const u8[:], out: u8[>..]&, prefix: const u8[:] = "", indent_str: const u8[:] = "  ") -> SyntaxError {
    var opts = Options { multiline: true, .. };
    let pn = if prefix.len > opts.indent_prefix.cap { opts.indent_prefix.cap } else { prefix.len };
    opts.indent_prefix.append(prefix[..pn]);
    let in_len = if indent_str.len > opts.indent.cap { opts.indent.cap } else { indent_str.len };
    opts.indent.append(indent_str[..in_len]);
    var enc = Encoder { out: out, opts: opts, st: StateMachine { max_depth: opts.max_depth, .. }, .. };
    let _ = write_value(enc, v);
    return enc.err;
}

// Compare two UTF-8 strings by RFC 8785 (UTF-16 code unit) order.
fn cmp_utf16(a: const u8[:], b: const u8[:]) -> i32 {
    var ia: i64 = 0;
    var ib: i64 = 0;
    while ia < a.len && ib < b.len {
        let ca = a[ia];
        let cb = b[ib];
        if ca < 0x80 && cb < 0x80 {
            if ca != cb { return if ca < cb { -1 } else { 1 }; }
            ia += 1;
            ib += 1;
            continue;
        }
        // Decode full UTF-8 code points and compare UTF-16 code unit ordering
        // (BMP code points U+0000..U+D7FF < supplementary U+10000..U+10FFFF < U+E000..U+FFFF)
        let cpa, na = decode_utf8_cp(a, ia);
        let cpb, nb = decode_utf8_cp(b, ib);
        if cpa != cpb {
            let ka = utf16_sort_key(cpa);
            let kb = utf16_sort_key(cpb);
            return if ka < kb { -1 } else { 1 };
        }
        ia += na;
        ib += nb;
    }
    if ia < a.len { return 1; }
    if ib < b.len { return -1; }
    return 0;
}

fn decode_utf8_cp(s: const u8[:], i: i64) -> i64, i64 {
    let b0 = s[i] as i64;
    if b0 < 0x80 { return b0, 1; }
    if b0 < 0xE0 && i + 1 < s.len {
        return ((b0 & 0x1F) << 6) | ((s[i + 1] as i64) & 0x3F), 2;
    }
    if b0 < 0xF0 && i + 2 < s.len {
        return ((b0 & 0x0F) << 12) | (((s[i + 1] as i64) & 0x3F) << 6) | ((s[i + 2] as i64) & 0x3F), 3;
    }
    if i + 3 < s.len {
        return ((b0 & 0x07) << 18) | (((s[i + 1] as i64) & 0x3F) << 12) | (((s[i + 2] as i64) & 0x3F) << 6) | ((s[i + 3] as i64) & 0x3F), 4;
    }
    return b0, 1;
}

fn utf16_sort_key(cp: i64) -> i64 {
    // High surrogate range is 0xD800..0xDBFF, which sorts BEFORE 0xE000..0xFFFF in UTF-16!
    if cp >= 0x10000 { return 0xD8000000 + (cp - 0x10000); }
    return cp << 16;
}

struct CanonEntry {
    koff: i32,
    klen: i32,
    voff: i32,
    vlen: i32,
}

recursive fn canon_value(
    dec:     Decoder&,
    val_buf: u8[>..]&,
    key_buf: u8[>..]&,
    entries: CanonEntry[>..]&,
    tmp:     u8[>..]&,
) -> bool {
    let k = peek_kind(dec);
    if k == Kind.BeginObject {
        guard begin_object(dec) else { return false; }
        let kbase = key_buf.len;
        let vbase = val_buf.len;
        let ebase = entries.len;
        loop {
            let ks, kl, kesc, more = next_member(dec);
            guard dec.err.ok else { return false; }
            if !more { break; }
            let koff = key_buf.len as! i32;
            if !kesc {
                key_buf.append(dec.src[ks..ks + kl]);
            } else {
                guard unescape_into(dec.src[ks..ks + kl], tmp, true) else { dec_fail(dec, "invalid escape"); return false; }
                key_buf.append(tmp);
            }
            let klen = (key_buf.len as! i32) - koff;
            let voff = val_buf.len as! i32;
            guard canon_value(dec, val_buf, key_buf, entries, tmp) else { return false; }
            let vlen = (val_buf.len as! i32) - voff;
            entries.push(CanonEntry { koff: koff, klen: klen, voff: voff, vlen: vlen });
        }
        // Insertion sort entries[ebase..] by RFC 8785 UTF-16 key order
        for i in ebase + 1..entries.len {
            let cur = entries[i];
            var j = i - 1;
            while j >= ebase {
                let ea = entries[j];
                let c = cmp_utf16(key_buf[ea.koff..ea.koff + ea.klen], key_buf[cur.koff..cur.koff + cur.klen]);
                if c <= 0 { break; }
                entries[j + 1] = ea;
                j -= 1;
            }
            entries[j + 1] = cur;
        }
        // Reject duplicate keys after unescaping (RFC 7493 / 8785)
        for i in ebase + 1..entries.len {
            let a = entries[i - 1];
            let b = entries[i];
            if key_buf[a.koff..a.koff + a.klen] == key_buf[b.koff..b.koff + b.klen] {
                dec_fail(dec, "duplicate object member name");
                return false;
            }
        }
        tmp.clear();
        tmp.push('{');
        for i in ebase..entries.len {
            let e = entries[i];
            if i > ebase { tmp.push(','); }
            append_quoted(tmp, key_buf[e.koff..e.koff + e.klen], false, false);
            tmp.push(':');
            tmp.append(val_buf[e.voff..e.voff + e.vlen]);
        }
        tmp.push('}');
        val_buf.resize(vbase);
        val_buf.append(tmp);
        key_buf.resize(kbase);
        entries.resize(ebase);
        return true;
    }
    if k == Kind.BeginArray {
        guard begin_array(dec) else { return false; }
        val_buf.push('[');
        var idx: i64 = 0;
        while has_next_element(dec) {
            if idx > 0 { val_buf.push(','); }
            guard canon_value(dec, val_buf, key_buf, entries, tmp) else { return false; }
            idx += 1;
        }
        guard dec.err.ok else { return false; }
        val_buf.push(']');
        return true;
    }
    let tok, ok = read_token(dec);
    guard ok else { return false; }
    match tok {
        Null => val_buf.append("null"),
        Bool b => val_buf.append(if b.v { "true" } else { "false" }),
        Int i => format(val_buf, i.v),
        Uint u => format(val_buf, u.v),
        Float f => append_float(val_buf, f.v),
        String s => {
            if !s.escaped {
                append_quoted(val_buf, s.raw, false, false);
            } else {
                guard unescape_into(s.raw, tmp, true) else { dec_fail(dec, "invalid escape"); return false; }
                append_quoted(val_buf, tmp, false, false);
            }
        },
        _ => { dec_fail(dec, "unexpected token"); return false; },
    }
    return true;
}

// RFC 8785 JSON Canonicalization Scheme (JCS): deterministic key ordering, compact whitespace, canonical numbers.
fn canonicalize(v: const u8[:], out: u8[>..]&) -> SyntaxError {
    var cls: u8[>..] = [];
    if v.len >= 128 {
        cls.resize(v.len, 0);
        scan_build(v, cls);
    }
    var dec = Decoder { src: v, cls: cls, .. };
    var key_buf: u8[>..]         = [];
    var entries: CanonEntry[>..] = [];
    var tmp:     u8[>..]         = [];
    guard canon_value(dec, out, key_buf, entries, tmp) else { return dec.err; }
    let _ = finish(dec);
    return dec.err;
}
