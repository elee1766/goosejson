// Parallel multi-core JSON array & NDJSON marshaling and unmarshaling via `par for` + `chunk_at`.
// - `marshal_array_par` / `marshal_lines_par`: 2-pass stackless parallel marshal (Pass 1 measures
//   exact byte lengths per chunk; Pass 2 writes directly into `out.chunk_at(offsets, c)`).
// - `unmarshal_array_par` / `unmarshal_field_array_par`: 2-state speculative 64-byte SIMD prefix-scan
//   to locate exact depth-0 element boundaries in arbitrary JSON arrays, then parallel decode directly
//   into `out.chunk_at(offsets, c)` with one reused `Decoder` per chunk.
namespace jsonv2;

import std;
import jsontext.token;
import jsontext.state;
import jsontext.scan;
import jsontext.mask;
import jsontext.encode;
import jsontext.decode;
import .options;
import .error;
import .unmarshal;
import .marshal;

// ============================================================================
// Part 1: Stackless SliceWriter & 2-Pass Parallel Marshal
// ============================================================================

struct SliceWriter {
    dst: u8[:],
    pos: i64 = 0,
}

inline fn sw_byte(w: SliceWriter&, b: u8) {
    w.dst[w.pos] = b;
    w.pos += 1;
}

inline fn sw_bytes(w: SliceWriter&, s: const u8[:]) {
    let n = s.len;
    let d = w.dst[w.pos..w.pos + n];
    for i in n { d[i] = s[i]; }
    w.pos += n;
}

fn measure_i64(v: i64) -> i64 {
    if v >= 0 && v < 100 { return if v < 10 { 1 } else { 2 }; }
    var u: u64 = if v < 0 { 0 - (v as! u64) } else { v as! u64 };
    var n: i64 = if v < 0 { 1 } else { 0 };
    while u >= 10000 { u /= 10000; n += 4; }
    if u >= 100 { u /= 100; n += 2; }
    return n + (if u >= 10 { 2 } else { 1 });
}

fn measure_u64(v: u64) -> i64 {
    if v < 100 { return if v < 10 { 1 } else { 2 }; }
    var u = v;
    var n: i64 = 0;
    while u >= 10000 { u /= 10000; n += 4; }
    if u >= 100 { u /= 100; n += 2; }
    return n + (if u >= 10 { 2 } else { 1 });
}

inline fn sw_i64(w: SliceWriter&, v: i64) {
    if v >= 0 && v < 100 {
        if v < 10 {
            sw_byte(w, ('0' + v) as! u8);
        } else {
            let p = v * 2;
            sw_byte(w, jsontext::DIGIT_PAIRS[p]);
            sw_byte(w, jsontext::DIGIT_PAIRS[p + 1]);
        }
        return;
    }
    var buf: u8[24] = [0; 24];
    var u:   u64    = if v < 0 { 0 - (v as! u64) } else { v as! u64 };
    var i:   i64    = 24;
    while u >= 100 {
        let r = (u % 100) * 2;
        u /= 100;
        i -= 2;
        buf[i] = jsontext::DIGIT_PAIRS[r];
        buf[i + 1] = jsontext::DIGIT_PAIRS[r + 1];
    }
    if u >= 10 {
        let r = u * 2;
        i -= 2;
        buf[i] = jsontext::DIGIT_PAIRS[r];
        buf[i + 1] = jsontext::DIGIT_PAIRS[r + 1];
    } else {
        i -= 1;
        buf[i] = ('0' + u) as! u8;
    }
    if v < 0 { i -= 1; buf[i] = '-'; }
    sw_bytes(w, buf[i..24]);
}

inline fn sw_u64(w: SliceWriter&, v: u64) {
    if v < 100 {
        if v < 10 {
            sw_byte(w, ('0' + v) as! u8);
        } else {
            let p = v * 2;
            sw_byte(w, jsontext::DIGIT_PAIRS[p]);
            sw_byte(w, jsontext::DIGIT_PAIRS[p + 1]);
        }
        return;
    }
    var buf: u8[24] = [0; 24];
    var u = v;
    var i: i64 = 24;
    while u >= 100 {
        let r = (u % 100) * 2;
        u /= 100;
        i -= 2;
        buf[i] = jsontext::DIGIT_PAIRS[r];
        buf[i + 1] = jsontext::DIGIT_PAIRS[r + 1];
    }
    if u >= 10 {
        let r = u * 2;
        i -= 2;
        buf[i] = jsontext::DIGIT_PAIRS[r];
        buf[i + 1] = jsontext::DIGIT_PAIRS[r + 1];
    } else {
        i -= 1;
        buf[i] = ('0' + u) as! u8;
    }
    sw_bytes(w, buf[i..24]);
}

// Direct stackless f64 byte-length estimator (zero buffer allocation on integer & 1-4 decimal fast paths).
inline fn measure_f64(v: f64) -> i64 {
    if v != v || v - v != 0.0 { return 4; }
    if v >= -1000000000.0 && v <= 1000000000.0 {
        let iv = v as! i64;
        if iv == v {
            if iv == 0 {
                return if (float_text::bits_of(v) >> 63) != 0 { 2 } else { 1 };
            }
            return measure_i64(iv);
        }
        let av = if v < 0.0 { -v } else { v };
        let s4 = (av * 10000.0 + 0.5) as! u64;
        if s4 / 10000.0 == av {
            var n: i64 = (if v < 0.0 { 1 } else { 0 }) + measure_u64(s4 / 10000) + 1;
            var frac = s4 % 10000;
            var nd: i64 = 4;
            while nd > 1 && frac % 10 == 0 { frac /= 10; nd -= 1; }
            return n + nd;
        }
    }
    var buf: u8[32] = [0; 32];
    return format_float_stack(v, buf);
}

// Direct stackless f64 writer into `SliceWriter` (zero temp buffer on integer & 1-4 decimal fast paths).
inline fn sw_f64(w: SliceWriter&, v: f64) {
    if v != v || v - v != 0.0 {
        sw_bytes(w, "null");
        return;
    }
    if v >= -1000000000.0 && v <= 1000000000.0 {
        let iv = v as! i64;
        if iv == v {
            if iv == 0 {
                if (float_text::bits_of(v) >> 63) != 0 { sw_bytes(w, "-0"); } else { sw_byte(w, '0'); }
                return;
            }
            sw_i64(w, iv);
            return;
        }
        let av = if v < 0.0 { -v } else { v };
        let s4 = (av * 10000.0 + 0.5) as! u64;
        if s4 / 10000.0 == av {
            if v < 0.0 { sw_byte(w, '-'); }
            sw_u64(w, s4 / 10000);
            sw_byte(w, '.');
            var frac = s4 % 10000;
            var nd: i64 = 4;
            while nd > 1 && frac % 10 == 0 { frac /= 10; nd -= 1; }
            var fbuf: u8[4] = ['0', '0', '0', '0'];
            var fi = nd;
            while fi > 0 {
                fi -= 1;
                fbuf[fi] = ('0' + (frac % 10)) as! u8;
                frac /= 10;
            }
            sw_bytes(w, fbuf[..nd]);
            return;
        }
    }
    var buf: u8[32] = [0; 32];
    let n = format_float_stack(v, buf);
    sw_bytes(w, buf[..n]);
}

// Stackless float formatter into fixed stack `buf: u8[32]&`, returning formatted length.
fn format_float_stack(v: f64, buf: u8[32]&) -> i64 {
    if v != v || v - v != 0.0 {
        buf[0] = 'n'; buf[1] = 'u'; buf[2] = 'l'; buf[3] = 'l';
        return 4;
    }
    if v >= -1000000000.0 && v <= 1000000000.0 {
        let iv = v as! i64;
        if iv == v {
            if iv == 0 {
                if (float_text::bits_of(v) >> 63) != 0 {
                    buf[0] = '-'; buf[1] = '0'; return 2;
                }
                buf[0] = '0'; return 1;
            }
            var w = SliceWriter { dst: buf[..32], pos: 0 };
            sw_i64(w, iv);
            return w.pos;
        }
        let av = if v < 0.0 { -v } else { v };
        let s4 = (av * 10000.0 + 0.5) as! u64;
        if s4 / 10000.0 == av {
            var w = SliceWriter { dst: buf[..32], pos: 0 };
            if v < 0.0 { sw_byte(w, '-'); }
            sw_u64(w, s4 / 10000);
            sw_byte(w, '.');
            var frac = s4 % 10000;
            var nd: i64 = 4;
            while nd > 1 && frac % 10 == 0 { frac /= 10; nd -= 1; }
            var fbuf: u8[4] = ['0', '0', '0', '0'];
            var fi = nd;
            while fi > 0 {
                fi -= 1;
                fbuf[fi] = ('0' + (frac % 10)) as! u8;
                frac /= 10;
            }
            sw_bytes(w, fbuf[..nd]);
            return w.pos;
        }
    }
    if v == 0.0 {
        if 1.0 / v < 0.0 { buf[0] = '-'; buf[1] = '0'; return 2; }
        buf[0] = '0'; return 1;
    }
    var w = SliceWriter { dst: buf[..32], pos: 0 };
    if v < 0.0 { sw_byte(w, '-'); }
    let av = if v < 0.0 { -v } else { v };
    var dbuf: u8[24] = [0; 24];
    var digits, point = jsontext::ryu_digits(av, dbuf[1..20]);
    if digits == 0 {
        digits = float_text::shortest_digits(av, dbuf[1..18], point);
    }
    var len = digits;
    while len > 1 && dbuf[len] == '0' { len -= 1; }
    if point > 0 && point < len {
        for i in point { dbuf[i] = dbuf[i + 1]; }
        dbuf[point] = '.';
        sw_bytes(w, dbuf[..len + 1]);
    } else if point >= len && point <= 16 {
        sw_bytes(w, dbuf[1..len + 1]);
        for _ in point - len { sw_byte(w, '0'); }
    } else if point > -5 && point <= 0 {
        sw_bytes(w, "0.");
        for _ in -point { sw_byte(w, '0'); }
        sw_bytes(w, dbuf[1..len + 1]);
    } else {
        sw_byte(w, dbuf[1]);
        if len > 1 {
            sw_byte(w, '.');
            sw_bytes(w, dbuf[2..len + 1]);
        }
        sw_byte(w, 'e');
        sw_i64(w, point - 1);
    }
    return w.pos;
}

fn measure_quoted_string(s: const u8[:]) -> i64 {
    if jsontext::classify_out_string(s, false, false, false) == 0 {
        return s.len + 2;
    }
    var n: i64 = 2;
    for c in s {
        if c == '"' || c == '\\' || c == '\n' || c == '\r' || c == '\t' || c == 8 || c == 12 {
            n += 2;
        } else if c < 0x20 {
            n += 6;
        } else {
            n += 1;
        }
    }
    return n;
}

fn sw_quoted_string(w: SliceWriter&, s: const u8[:]) {
    if jsontext::classify_out_string(s, false, false, false) == 0 {
        sw_byte(w, '"');
        sw_bytes(w, s);
        sw_byte(w, '"');
        return;
    }
    let hex = "0123456789abcdef";
    sw_byte(w, '"');
    var i:     i64 = 0;
    var start: i64 = 0;
    let n = s.len;
    while i < n {
        let c = s[i];
        if c >= 0x20 && c != '"' && c != '\\' { i += 1; continue; }
        if i > start { sw_bytes(w, s[start..i]); }
        i += 1;
        start = i;
        if c == '"' || c == '\\' { sw_byte(w, '\\'); sw_byte(w, c); }
        else if c == '\n' { sw_bytes(w, "\\n"); }
        else if c == '\r' { sw_bytes(w, "\\r"); }
        else if c == '\t' { sw_bytes(w, "\\t"); }
        else if c == 8 { sw_bytes(w, "\\b"); }
        else if c == 12 { sw_bytes(w, "\\f"); }
        else {
            sw_bytes(w, "\\u00");
            sw_byte(w, hex[(c >> 4) & 15]);
            sw_byte(w, hex[c & 15]);
        }
    }
    if start < n { sw_bytes(w, s[start..]); }
    sw_byte(w, '"');
}

// --- UFCS-extensible compact measure_json / write_json overloads ------------

inline fn measure_json(v: const i64&) -> i64 { measure_i64(v) }
inline fn measure_json(v: const i32&) -> i64 { measure_i64(v) }
inline fn measure_json(v: const u64&) -> i64 { measure_u64(v) }
inline fn measure_json(v: const u32&) -> i64 { measure_u64(v) }
inline fn measure_json(v: const bool&) -> i64 { if v { 4 } else { 5 } }
inline fn measure_json(v: const (const u8[:])&) -> i64 { measure_quoted_string(v) }
inline fn measure_json(v: const u8[>..]&) -> i64 { measure_quoted_string(v) }
inline fn measure_json(v: const f64&) -> i64 { measure_f64(v) }
inline fn measure_json(v: const f32&) -> i64 { measure_f64(v) }

inline fn write_json(w: SliceWriter&, v: const i64&) { sw_i64(w, v); }
inline fn write_json(w: SliceWriter&, v: const i32&) { sw_i64(w, v); }
inline fn write_json(w: SliceWriter&, v: const u64&) { sw_u64(w, v); }
inline fn write_json(w: SliceWriter&, v: const u32&) { sw_u64(w, v); }
inline fn write_json(w: SliceWriter&, v: const bool&) { sw_bytes(w, if v { "true" } else { "false" }); }
inline fn write_json(w: SliceWriter&, v: const (const u8[:])&) { sw_quoted_string(w, v); }
inline fn write_json(w: SliceWriter&, v: const u8[>..]&) { sw_quoted_string(w, v); }
inline fn write_json(w: SliceWriter&, v: const f64&) { sw_f64(w, v); }
inline fn write_json(w: SliceWriter&, v: const f32&) { sw_f64(w, v); }

inline fn measure_enum_par<E>(v: const E&) -> i64 {
    match v {
        const for <N, V> in variants<E> {
            V => { return N.len + 2; },
        },
    }
}

inline fn write_enum_par<E>(w: SliceWriter&, v: const E&) {
    match v {
        const for <N, V> in variants<E> {
            V => {
                sw_byte(w, '"');
                sw_bytes(w, N);
                sw_byte(w, '"');
                return;
            },
        },
    }
}

inline fn measure_seq_par<A>(xs: const A&) -> i64 {
    var n: i64 = 2; // '[' ']'
    var first = true;
    for &x in xs {
        if !first { n += 1; }
        first = false;
        n += measure_json(x);
    }
    return n;
}

inline fn write_seq_par<A>(w: SliceWriter&, xs: const A&) {
    sw_byte(w, '[');
    var first = true;
    for &x in xs {
        if !first { sw_byte(w, ','); }
        first = false;
        write_json(w, x);
    }
    sw_byte(w, ']');
}

// Built-in fixed-capacity primitive array overloads for parallel marshal
inline fn measure_json(xs: const i32[..8]&) -> i64 { measure_seq_par(xs) }
inline fn write_json(w: SliceWriter&, xs: const i32[..8]&) { write_seq_par(w, xs); }
inline fn measure_json(xs: const i32[..16]&) -> i64 { measure_seq_par(xs) }
inline fn write_json(w: SliceWriter&, xs: const i32[..16]&) { write_seq_par(w, xs); }
inline fn measure_json(xs: const i64[..8]&) -> i64 { measure_seq_par(xs) }
inline fn write_json(w: SliceWriter&, xs: const i64[..8]&) { write_seq_par(w, xs); }
inline fn measure_json(xs: const i64[..16]&) -> i64 { measure_seq_par(xs) }
inline fn write_json(w: SliceWriter&, xs: const i64[..16]&) { write_seq_par(w, xs); }
inline fn measure_json(xs: const i32[varint]&) -> i64 { measure_seq_par(xs) }
inline fn write_json(w: SliceWriter&, xs: const i32[varint]&) { write_seq_par(w, xs); }
inline fn measure_json(xs: const i64[varint]&) -> i64 { measure_seq_par(xs) }
inline fn write_json(w: SliceWriter&, xs: const i64[varint]&) { write_seq_par(w, xs); }
inline fn measure_json(xs: const f64[varint]&) -> i64 { measure_seq_par(xs) }
inline fn write_json(w: SliceWriter&, xs: const f64[varint]&) { write_seq_par(w, xs); }
inline fn measure_json(xs: const u8[varint]&) -> i64 { measure_quoted_string(xs) }
inline fn write_json(w: SliceWriter&, xs: const u8[varint]&) { sw_quoted_string(w, xs); }
inline fn measure_json(xs: const u8[]&) -> i64 { measure_quoted_string(xs) }
inline fn write_json(w: SliceWriter&, xs: const u8[]&) { sw_quoted_string(w, xs); }

// Generic struct & inline-string measure_json / write_json via `const for`
fn measure_json<T>(v: const T&) -> i64 {
    const if same<T, u8[..8]> || same<T, u8[..16]> || same<T, u8[..24]> || same<T, u8[..32]>
          || same<T, u8[..48]> || same<T, u8[..64]> || same<T, u8[..128]> || same<T, u8[..256]> {
        return measure_quoted_string(v);
    } else {
        var total: i64 = 2; // '{' '}'
        var first = true;
        const for <N, A, U> in fields<T> {
            if !first { total += 1; }
            first = false;
            total += N.len + 3; // `"N":`
            const if same<U, i64> || same<U, i32> {
                total += measure_i64(v.A);
            } else const if same<U, u64> || same<U, u32> {
                total += measure_u64(v.A);
            } else const if same<U, bool> {
                total += if v.A { 4 } else { 5 };
            } else const if same<U, const u8[:]> || same<U, u8[>..]> || same<U, u8[varint]> || same<U, u8[]>
                         || same<U, u8[..8]> || same<U, u8[..16]> || same<U, u8[..24]> || same<U, u8[..32]>
                         || same<U, u8[..48]> || same<U, u8[..64]> || same<U, u8[..128]> || same<U, u8[..256]> {
                total += measure_quoted_string(v.A);
            } else {
                total += measure_json(v.A);
            }
        }
        return total;
    }
}

fn write_json<T>(w: SliceWriter&, v: const T&) {
    const if same<T, u8[..8]> || same<T, u8[..16]> || same<T, u8[..24]> || same<T, u8[..32]>
          || same<T, u8[..48]> || same<T, u8[..64]> || same<T, u8[..128]> || same<T, u8[..256]> {
        sw_quoted_string(w, v);
    } else {
        sw_byte(w, '{');
        var first = true;
        const for <N, A, U> in fields<T> {
            if !first { sw_byte(w, ','); }
            first = false;
            sw_byte(w, '"');
            sw_bytes(w, N);
            sw_bytes(w, "\":");
            const if same<U, i64> || same<U, i32> {
                sw_i64(w, v.A);
            } else const if same<U, u64> || same<U, u32> {
                sw_u64(w, v.A);
            } else const if same<U, bool> {
                sw_bytes(w, if v.A { "true" } else { "false" });
            } else const if same<U, const u8[:]> || same<U, u8[>..]> || same<U, u8[varint]> || same<U, u8[]>
                         || same<U, u8[..8]> || same<U, u8[..16]> || same<U, u8[..24]> || same<U, u8[..32]>
                         || same<U, u8[..48]> || same<U, u8[..64]> || same<U, u8[..128]> || same<U, u8[..256]> {
                sw_quoted_string(w, v.A);
            } else {
                write_json(w, v.A);
            }
        }
        sw_byte(w, '}');
    }
}

fn measure_chunk_par<T>(xs: const T[:], is_ndjson: bool, is_first_chunk: bool) -> i64 {
    var total: i64 = if !is_ndjson && is_first_chunk { 1 } else { 0 }; // leading '['
    var first = is_first_chunk;
    for &x in xs {
        if !is_ndjson && !first { total += 1; } // ','
        first = false;
        total += measure_json(x);
        if is_ndjson { total += 1; } // '\n'
    }
    return total;
}

fn write_chunk_par<T>(xs: const T[:], dst: distinct u8[:], is_ndjson: bool, is_first_chunk: bool, is_last_chunk: bool) {
    var w = SliceWriter { dst: dst, pos: 0 };
    if !is_ndjson && is_first_chunk { sw_byte(w, '['); }
    var first = is_first_chunk;
    for &x in xs {
        if !is_ndjson && !first { sw_byte(w, ','); }
        first = false;
        write_json(w, x);
        if is_ndjson { sw_byte(w, '\n'); }
    }
    if !is_ndjson && is_last_chunk { sw_byte(w, ']'); }
}

// Parallel multi-core compact JSON array marshaler (`par for` + `chunk_at`).
// Writes `[elem0,elem1,...]` directly into `out` across all cores.
fn marshal_array_par<T>(xs: const T[:], out: distinct u8[>..]&) {
    let n = xs.len;
    if n == 0 {
        out.clear();
        out.append("[]");
        return;
    }
    const NCHUNKS: i64 = 64;
    let chunks = if n < NCHUNKS { n } else { NCHUNKS };
    var sizes: i64[64] = [0; 64];
    par for c in chunks {
        let sub = xs.chunk(c, chunks);
        var sz = measure_chunk_par(sub, false, c == 0);
        if c == chunks - 1 { sz += 1; } // trailing ']'
        sizes[c] = sz;
    }
    var offsets: i64[65] = [0; 65];
    for c in chunks { offsets[c + 1] = offsets[c] + sizes[c]; }
    let total = offsets[chunks];
    out.resize(total, 0);
    par for c in chunks {
        let sub = xs.chunk(c, chunks);
        let dst = out.chunk_at(offsets[..chunks + 1], c);
        write_chunk_par(sub, dst, false, c == 0, c == chunks - 1);
    }
}

// Parallel multi-core NDJSON marshaler (`par for` + `chunk_at`).
// Writes one compact JSON record per line (`elem0\nelem1\n...`) directly into `out` across all cores.
fn marshal_lines_par<T>(xs: const T[:], out: distinct u8[>..]&) {
    let n = xs.len;
    if n == 0 {
        out.clear();
        return;
    }
    const NCHUNKS: i64 = 64;
    let chunks = if n < NCHUNKS { n } else { NCHUNKS };
    var sizes: i64[64] = [0; 64];
    par for c in chunks {
        let sub = xs.chunk(c, chunks);
        sizes[c] = measure_chunk_par(sub, true, c == 0);
    }
    var offsets: i64[65] = [0; 65];
    for c in chunks { offsets[c + 1] = offsets[c] + sizes[c]; }
    let total = offsets[chunks];
    out.resize(total, 0);
    par for c in chunks {
        let sub = xs.chunk(c, chunks);
        let dst = out.chunk_at(offsets[..chunks + 1], c);
        write_chunk_par(sub, dst, true, c == 0, c == chunks - 1);
    }
}

// ============================================================================
// Part 2: 2-State Speculative Parallel JSON Array Unmarshaler (`par for`)
// ============================================================================

struct BracketMasks {
    quote:     u64 = 0, // '"'
    backslash: u64 = 0, // '\'
    open_br:   u64 = 0, // '{' '['
    close_br:  u64 = 0, // '}' ']'
    comma:     u64 = 0, // ','
}

inline fn classify_bracket_block64(chunk: const u8[:]) -> BracketMasks {
    var flags: u8[64] = [0; 64];
    simd for i in 64 {
        let c = chunk[i];
        var m: u8 = 0;
        if c == '"' { m |= 1; }
        if c == '\\' { m |= 2; }
        if c == '{' || c == '[' { m |= 4; }
        if c == '}' || c == ']' { m |= 8; }
        if c == ',' { m |= 16; }
        flags[i] = m;
    }
    let w0 = jsontext::flags64_u64le(flags, 0);
    let w1 = jsontext::flags64_u64le(flags, 8);
    let w2 = jsontext::flags64_u64le(flags, 16);
    let w3 = jsontext::flags64_u64le(flags, 24);
    let w4 = jsontext::flags64_u64le(flags, 32);
    let w5 = jsontext::flags64_u64le(flags, 40);
    let w6 = jsontext::flags64_u64le(flags, 48);
    let w7 = jsontext::flags64_u64le(flags, 56);
    let any = w0 | w1 | w2 | w3 | w4 | w5 | w6 | w7;
    var out = BracketMasks { .. };
    if (any & jsontext::LO_BIT0) != 0 { out.quote = jsontext::pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 0); }
    if (any & jsontext::LO_BIT1) != 0 { out.backslash = jsontext::pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 1); }
    if (any & jsontext::LO_BIT2) != 0 { out.open_br = jsontext::pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 2); }
    if (any & jsontext::LO_BIT3) != 0 { out.close_br = jsontext::pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 3); }
    if (any & jsontext::LO_BIT4) != 0 { out.comma = jsontext::pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 4); }
    return out;
}

fn fill_and_classify_bracket_tail64(src: const u8[:], blk: i64, rem: i64, tail: u8[64]&) -> BracketMasks {
    for i in rem { tail[i] = src[blk + i]; }
    for i in rem..64 { tail[i] = ' '; }
    return classify_bracket_block64(tail);
}

// Compute exact `prev_escaped` (0 or 1) entering offset `at` by counting trailing backslashes before `at`.
inline fn prev_escaped_at(src: const u8[:], at: i64) -> u64 {
    var p = at - 1;
    var bs: i64 = 0;
    while p >= 0 && src[p] == '\\' { bs += 1; p -= 1; }
    return (bs & 1) as! u64;
}

// Pass 1: compute quote parity and net bracket deltas for BOTH starting-outside (delta0) and
// starting-inside-string (delta1) states across `src[lo..hi]` in a single 64-byte SIMD pass.
fn scan_array_chunk_summary(
    src:    const u8[:],
    lo:     i64,
    hi:     i64,
    delta0: i64&,
    delta1: i64&,
    parity: bool&,
) {
    var prev_esc = prev_escaped_at(src, lo);
    var cur_in0: u64    = 0;
    var d0:      i64    = 0;
    var d1:      i64    = 0;
    var tail:    u8[64] = [0; 64];
    var blk = lo;
    while blk < hi {
        let rem = hi - blk;
        var bm = BracketMasks { .. };
        var valid: u64 = ~0;
        var step:  i64 = 64;
        if rem >= 64 {
            bm = classify_bracket_block64(src[blk..blk + 64]);
        } else {
            bm = fill_and_classify_bracket_tail64(src, blk, rem, tail);
            valid = ((1 as u64) << rem) - 1;
            step = rem;
        }
        let escaped = jsontext::find_escaped(bm.backslash, prev_esc);
        let quotes = bm.quote & ~escaped & valid;
        let str0 = jsontext::prefix_xor(quotes) ^ cur_in0;
        cur_in0 = ((str0 as! i64) >> 63) as! u64;
        let op = bm.open_br & valid;
        let cl = bm.close_br & valid;
        let out0 = ~str0;
        d0 += popcount(op & out0) - popcount(cl & out0);
        d1 += popcount(op & str0) - popcount(cl & str0);
        blk += step;
    }
    delta0 = d0;
    delta1 = d1;
    parity = cur_in0 != 0;
}

// Pass 2: with exact `(start_in_str, start_depth)`, locate the first depth-0 ',' and count all
// depth-0 commas in `src[lo..hi]`. Returns `(first_comma_offset_or_neg1, comma_count)`.
fn scan_array_chunk_commas(
    src:          const u8[:],
    lo:           i64,
    hi:           i64,
    start_in_str: bool,
    start_depth:  i64,
) -> i64, i64 {
    var prev_esc = prev_escaped_at(src, lo);
    var cur_in:  u64    = if start_in_str { ~0 } else { 0 };
    var depth:   i64    = start_depth;
    var first_c: i64    = -1;
    var count:   i64    = 0;
    var tail:    u8[64] = [0; 64];
    var blk = lo;
    while blk < hi {
        let rem = hi - blk;
        var bm = BracketMasks { .. };
        var valid: u64 = ~0;
        var step:  i64 = 64;
        if rem >= 64 {
            bm = classify_bracket_block64(src[blk..blk + 64]);
        } else {
            bm = fill_and_classify_bracket_tail64(src, blk, rem, tail);
            valid = ((1 as u64) << rem) - 1;
            step = rem;
        }
        let escaped = jsontext::find_escaped(bm.backslash, prev_esc);
        let quotes = bm.quote & ~escaped & valid;
        let str_m = jsontext::prefix_xor(quotes) ^ cur_in;
        cur_in = ((str_m as! i64) >> 63) as! u64;
        let outside = ~str_m & valid;
        let op = bm.open_br & outside;
        let cl = bm.close_br & outside;
        let cm = bm.comma & outside;
        // Fast paths: skip the per-bit loop whenever depth cannot reach 0 inside this 64B block
        if cm == 0 {
            depth += popcount(op) - popcount(cl);
            blk += step;
            continue;
        }
        let n_cl = popcount(cl);
        if depth > n_cl {
            depth += popcount(op) - n_cl;
            blk += step;
            continue;
        }
        if op == 0 && cl == 0 {
            if depth == 0 {
                if first_c < 0 { first_c = blk + (ctz(cm) & 63); }
                count += popcount(cm);
            }
            blk += step;
            continue;
        }
        var ev = op | cl | cm;
        while ev != 0 {
            let bit = ctz(ev) & 63;
            let bm_bit = (1 as u64) << bit;
            ev &= ev - 1;
            if (op & bm_bit) != 0 {
                depth += 1;
            } else if (cl & bm_bit) != 0 {
                depth -= 1;
            } else if depth == 0 {
                if first_c < 0 { first_c = blk + bit; }
                count += 1;
            }
        }
        blk += step;
    }
    return first_c, count;
}

// Pass 3: decode all comma-separated elements in `src[lo..hi]` directly into partitioned slice `dst`.
// Returns -1 on success, or byte offset of the first failing element.
fn decode_array_span<T>(
    src:    const u8[:],
    lo:     i64,
    hi:     i64,
    dst:    distinct T[:],
    init:   T,
    reused: bool,
    opts:   Options,
) -> i64 {
    let view = src[..hi];
    var opts_mut = opts;
    var dec = jsontext::Decoder {
        src:  view,
        cls:  "",
        opts: opts.text,
        st:   jsontext::StateMachine { max_depth: opts.text.max_depth, .. },
        fast: true,
        ..
    };
    var err = no_error();
    var pos = lo;
    let total = dst.len;
    for k in total {
        if pos < hi && view[pos] <= ' ' { pos = jsontext::skip_ws_src(view, pos); }
        guard pos < hi else { return pos; }
        if reused { dst[k] = init; }
        dec.pos = pos;
        dec.depth = 1;
        guard unmarshal_json_from(view, dec, dst[k], opts_mut, err) else { return pos; }
        pos = dec.pos;
        if k + 1 < total {
            if pos < hi && view[pos] == ',' {
                pos += 1;
            } else {
                pos = jsontext::skip_ws_src(view, pos);
                guard pos < hi && view[pos] == ',' else { return pos; }
                pos += 1;
            }
        }
    }
    if pos < hi && view[pos] <= ' ' { pos = jsontext::skip_ws_src(view, pos); }
    guard pos == hi else { return pos; }
    return -1;
}

fn unmarshal_array_seq<T>(src: const u8[:], out: T[>..]&, opts: Options) -> Error {
    var dec = jsontext::Decoder {
        src:  src,
        cls:  "",
        opts: opts.text,
        st:   jsontext::StateMachine { max_depth: opts.text.max_depth, .. },
        fast: true,
        ..
    };
    var opts_mut = opts;
    var err = no_error();
    guard unmarshal_array(src, dec, out, opts_mut, err) else { return err; }
    dec.st.cur_state = jsontext::ST_TOP_AFTER;
    guard jsontext::finish(dec) else { return from_syntax("unmarshal", dec.err); }
    return err;
}

// Parallel multi-core unmarshaler for a top-level JSON array `[elem0, elem1, ...]`.
// Uses a 2-state speculative 64-byte SIMD prefix-scan to split at exact depth-0 commas,
// then decodes all elements in parallel directly into `out.chunk_at(offsets, s)`.
fn unmarshal_array_par<T>(src: const u8[:], out: distinct T[>..]&, opts: Options = Options { .. }) -> Error {
    let p0 = jsontext::skip_ws_src(src, 0);
    guard p0 < src.len && src[p0] == '[' else { return unmarshal_array_seq(src, out, opts); }
    var p1 = src.len;
    while p1 > p0 + 1 && jsontext::is_ws(src[p1 - 1]) { p1 -= 1; }
    guard p1 > p0 + 1 && src[p1 - 1] == ']' else { return unmarshal_array_seq(src, out, opts); }

    let inner_lo = p0 + 1;
    let inner_hi = p1 - 1;
    let first_non_ws = jsontext::skip_ws_src(src[..inner_hi], inner_lo);
    if first_non_ws == inner_hi {
        out.clear();
        return no_error();
    }
    let inner_len = inner_hi - inner_lo;
    if inner_len < 65536 {
        return unmarshal_array_seq(src, out, opts);
    }

    let inner = src[inner_lo..inner_hi];
    const NCHUNKS: i64 = 64;
    var bounds: i64[65] = [0; 65];
    bounds[0] = 0;
    for c in 1..NCHUNKS {
        var b = ((inner_len * c) / NCHUNKS) & (~63);
        if b < bounds[c - 1] { b = bounds[c - 1]; }
        if b > inner_len { b = inner_len; }
        bounds[c] = b;
    }
    bounds[NCHUNKS] = inner_len;

    // Pass 1: speculative 64-byte SIMD summary per chunk
    var c_d0:     i64[64]  = [0; 64];
    var c_d1:     i64[64]  = [0; 64];
    var c_parity: bool[64] = [false; 64];
    par for c in NCHUNKS {
        let lo = bounds[c];
        let hi = bounds[c + 1];
        if lo < hi {
            scan_array_chunk_summary(inner, lo, hi, c_d0[c], c_d1[c], c_parity[c]);
        }
    }

    // 64-step serial prefix scan resolves exact `(in_str, depth)` entering every chunk
    var in_str: bool[65] = [false; 65];
    var depth:  i64[65]  = [0; 65];
    for c in NCHUNKS {
        depth[c + 1] = depth[c] + (if in_str[c] { c_d1[c] } else { c_d0[c] });
        in_str[c + 1] = if in_str[c] { !c_parity[c] } else { c_parity[c] };
    }
    guard !in_str[NCHUNKS] && depth[NCHUNKS] == 0 else {
        return unmarshal_array_seq(src, out, opts);
    }

    // Pass 2: exact first depth-0 comma + depth-0 comma count per chunk
    var first_c: i64[64] = [-1; 64];
    var cnt_c:   i64[64] = [0; 64];
    par for c in NCHUNKS {
        let lo = bounds[c];
        let hi = bounds[c + 1];
        if lo < hi {
            first_c[c], cnt_c[c] = scan_array_chunk_commas(inner, lo, hi, in_str[c], depth[c]);
        }
    }

    // Build exact element-aligned spans `[span_lo[s] .. span_hi[s])` with exact element counts
    var span_lo:  i64[65] = [0; 65];
    var span_hi:  i64[65] = [0; 65];
    var span_cnt: i64[65] = [0; 65];
    var nspans:   i64     = 0;
    var prev_lo:  i64     = 0;
    var prev_cnt: i64     = 1;
    for c in NCHUNKS {
        if first_c[c] >= 0 {
            span_lo[nspans] = prev_lo;
            span_hi[nspans] = first_c[c];
            span_cnt[nspans] = prev_cnt;
            nspans += 1;
            prev_lo = first_c[c] + 1;
            prev_cnt = cnt_c[c];
        }
    }
    span_lo[nspans] = prev_lo;
    span_hi[nspans] = inner_len;
    span_cnt[nspans] = prev_cnt;
    nspans += 1;

    var offsets: i64[66] = [0; 66];
    for s in nspans { offsets[s + 1] = offsets[s] + span_cnt[s]; }
    let total = offsets[nspans];
    let init = default_value<T>();
    let reused = out.len >= total;
    out.resize(total, init);

    // Pass 3: decode every span directly into its disjoint `out.chunk_at(offsets, s)` slice
    var fail_pos: i64[65] = [-1; 65];
    par for s in nspans {
        let dst = out.chunk_at(offsets[..nspans + 1], s);
        fail_pos[s] = decode_array_span(inner, span_lo[s], span_hi[s], dst, init, reused, opts);
    }
    for s in nspans {
        if fail_pos[s] >= 0 {
            return unmarshal_array_seq(src, out, opts);
        }
    }
    return no_error();
}

// Parallel multi-core unmarshaler for a wrapper object containing one array field, e.g. `{"orders":[...]}`.
fn unmarshal_field_array_par<T>(
    src:   const u8[:],
    field: const u8[:],
    out:   distinct T[>..]&,
    opts:  Options = Options { .. },
) -> Error {
    var pos = jsontext::skip_ws_src(src, 0);
    guard pos < src.len && src[pos] == '{' else { return unmarshal_array_seq(src, out, opts); }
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
        e.msg.append("expected closing '}' for wrapper object");
        return e;
    }
    return unmarshal_array_par<T>(src[np..end - 1], out, opts);
}
