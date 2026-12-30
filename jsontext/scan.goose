// SIMD byte-class scanner (`simd for` + BCE-free 8-byte SWAR/ctz), RFC 8259 string unescaping,
// and exact IEEE-754 number parsing/formatting helpers for jsontext.
namespace jsontext;

import std;

const SCAN_WS:   u8  = 1;
const SCAN_SP:   u8  = 2;
const SCAN_NA:   u8  = 4;
const SCAN_WS8:  u64 = 0x0101010101010101;
const SCAN_SP8:  u64 = 0x0202020202020202;
const SCAN_SNA8: u64 = 0x0606060606060606; // SCAN_SP | SCAN_NA

// Single-pass `simd for` byte classifier (auto-dispatched AVX2 / AVX-512, ~17+ GB/s).
// Bit 0 = RFC 8259 whitespace (' ', '\t', '\n', '\r')
// Bit 1 = string special ('"', '\\', or control byte < 0x20)
// Bit 2 = non-ASCII byte (>= 0x80, triggers UTF-8 validation only on strings that contain it)
fn scan_build(src: const u8[:], cls: distinct u8[:]) {
    simd for i in src.len {
        let c = src[i];
        var m: u8 = 0;
        if c == ' ' || c == '\t' || c == '\n' || c == '\r' { m |= 1; }
        if c == '"' || c == '\\' || c < 0x20 { m |= 2; }
        if c >= 0x80 { m |= 4; }
        cls[i] = m;
    }
}

inline fn scan_u32le(b: const u8[:], at: i64) -> u32 {
    let s = b[at..at + 4];
    s[0]
        | ((s[1] as u32) << 8)
        | ((s[2] as u32) << 16)
        | ((s[3] as u32) << 24)
}

inline fn scan_u64le(b: const u8[:], at: i64) -> u64 {
    let s = b[at..at + 8];
    s[0]
        | ((s[1] as u64) << 8)
        | ((s[2] as u64) << 16)
        | ((s[3] as u64) << 24)
        | ((s[4] as u64) << 32)
        | ((s[5] as u64) << 40)
        | ((s[6] as u64) << 48)
        | ((s[7] as u64) << 56)
}

inline fn is_four_digits(w: u32) -> bool {
    ((w & 0xF0F0F0F0) | (((w + 0x06060606) & 0xF0F0F0F0) >> 4)) == 0x33333333
}

inline fn parse_four_digits(w: u32) -> u64 {
    var v = (w - 0x30303030) as u64;
    v = (v * 10 + (v >> 8)) & 0x00FF00FF;
    return (v * 100 + (v >> 16)) & 0x0000FFFF;
}

inline fn is_eight_digits(w: u64) -> bool {
    ((w & 0xF0F0F0F0F0F0F0F0) | (((w + 0x0606060606060606) & 0xF0F0F0F0F0F0F0F0) >> 4)) == 0x3333333333333333
}

inline fn parse_eight_digits(w: u64) -> u64 {
    var v = w - 0x3030303030303030;
    v = (v * 10 + (v >> 8)) & 0x00FF00FF00FF00FF;
    v = (v * 100 + (v >> 16)) & 0x0000FFFF0000FFFF;
    return (v * 10000 + (v >> 32)) & 0x00000000FFFFFFFF;
}

inline fn is_ws(c: u8) -> bool {
    c <= ' ' && (c == ' ' || c == '\n' || c == '\r' || c == '\t')
}

// Stack-chunked `simd for` scanner for long whitespace runs (>= 64 bytes, zero heap alloc).
fn simd_skip_ws(src: const u8[:], start: i64) -> i64 {
    var flags: u8[256] = [0; 256];
    var pos = start;
    while pos < src.len {
        let rem = src.len - pos;
        let n = if rem > 256 { 256 } else { rem };
        let chunk = src[pos..pos + n];
        simd for i in n {
            let c = chunk[i];
            flags[i] = if c == ' ' || c == '\t' || c == '\n' || c == '\r' { 0 } else { 1 };
        }
        let lim = n - 8;
        var j: i64 = 0;
        while j <= lim {
            let w = scan_u64le(flags, j);
            if w != 0 { return pos + j + (ctz(w) >> 3); }
            j += 8;
        }
        while j < n {
            if flags[j] != 0 { return pos + j; }
            j += 1;
        }
        pos += n;
    }
    return pos;
}

fn skip_ws_slow(src: const u8[:], cls: const u8[:], start: i64) -> i64 {
    var pos = start;
    if cls.len == src.len {
        let lim = cls.len - 8;
        while pos <= lim {
            let w = (~scan_u64le(cls, pos)) & SCAN_WS8;
            if w != 0 { return pos + (ctz(w) >> 3); }
            pos += 8;
        }
    } else {
        var steps: i64 = 0;
        while pos < src.len && is_ws(src[pos]) {
            pos += 1;
            steps += 1;
            if steps == 32 && src.len - pos >= 64 {
                return simd_skip_ws(src, pos);
            }
        }
        return pos;
    }
    while pos < src.len && is_ws(src[pos]) { pos += 1; }
    return pos;
}

inline fn skip_ws(src: const u8[:], cls: const u8[:], start: i64) -> i64 {
    guard start >= src.len || src[start] > ' ' else { return skip_ws_slow(src, cls, start); }
    return start;
}

// 8-byte in-place SWAR check for '"', '\\', control (<0x20), and optionally non-ASCII (>=0x80).
inline fn swar_str_mask(w: u64, check_utf8: bool) -> u64 {
    let hi = if check_utf8 { w & 0x8080808080808080 } else { 0 };
    let ctl = ((w - 0x2020202020202020) & ~w) & 0x8080808080808080;
    let q = w ^ 0x2222222222222222;
    let qm = ((q - 0x0101010101010101) & ~q) & 0x8080808080808080;
    let b = w ^ 0x5C5C5C5C5C5C5C5C;
    let bm = ((b - 0x0101010101010101) & ~b) & 0x8080808080808080;
    return hi | ctl | qm | bm;
}

// Stack-chunked `simd for` scanner for long strings (>= 64 bytes, zero heap alloc, AVX2/AVX-512).
fn simd_find_str_stop(src: const u8[:], start: i64, check_utf8: bool) -> i64 {
    var flags: u8[256] = [0; 256];
    var pos = start;
    while pos < src.len {
        let rem = src.len - pos;
        let n = if rem > 256 { 256 } else { rem };
        let chunk = src[pos..pos + n];
        if check_utf8 {
            simd for i in n {
                let c = chunk[i];
                flags[i] = if c == '"' || c == '\\' || c < 0x20 || c >= 0x80 { 1 } else { 0 };
            }
        } else {
            simd for i in n {
                let c = chunk[i];
                flags[i] = if c == '"' || c == '\\' || c < 0x20 { 1 } else { 0 };
            }
        }
        let lim = n - 8;
        var j: i64 = 0;
        while j <= lim {
            let w = scan_u64le(flags, j);
            if w != 0 { return pos + j + (ctz(w) >> 3); }
            j += 8;
        }
        while j < n {
            if flags[j] != 0 { return pos + j; }
            j += 1;
        }
        pos += n;
    }
    return pos;
}

// In-place 8-byte SWAR for short strings (< 64 bytes) with automatic `simd for` handoff for long strings.
fn find_str_stop_swar(src: const u8[:], start: i64, check_utf8: bool) -> i64 {
    var pos = start;
    let lim = src.len - 8;
    let swar_lim = if start + 64 < lim { start + 64 } else { lim };
    while pos <= swar_lim {
        let m = swar_str_mask(scan_u64le(src, pos), check_utf8);
        if m != 0 { return pos + (ctz(m) >> 3); }
        pos += 8;
    }
    if pos < lim && src.len - pos >= 64 {
        return simd_find_str_stop(src, pos, check_utf8);
    }
    while pos <= lim {
        let m = swar_str_mask(scan_u64le(src, pos), check_utf8);
        if m != 0 { return pos + (ctz(m) >> 3); }
        pos += 8;
    }
    while pos < src.len {
        let c = src[pos];
        if c == '"' || c == '\\' || c < 0x20 || (check_utf8 && c >= 0x80) { return pos; }
        pos += 1;
    }
    return pos;
}

// Advance until string special ('"', '\\', <0x20) OR non-ASCII (>= 0x80 when check_utf8).
inline fn find_str_stop(src: const u8[:], cls: const u8[:], start: i64, check_utf8: bool) -> i64 {
    if cls.len != src.len {
        return find_str_stop_swar(src, start, check_utf8);
    }
    var pos = start;
    let lim = cls.len - 8;
    let mask8 = if check_utf8 { SCAN_SNA8 } else { SCAN_SP8 };
    let mask1: u8 = if check_utf8 { SCAN_SP | SCAN_NA } else { SCAN_SP };
    while pos <= lim {
        let w = scan_u64le(cls, pos) & mask8;
        if w != 0 { return pos + (ctz(w) >> 3); }
        pos += 8;
    }
    while pos < cls.len && (cls[pos] & mask1) == 0 { pos += 1; }
    return pos;
}

inline fn find_str_special(src: const u8[:], cls: const u8[:], start: i64) -> i64 {
    return find_str_stop(src, cls, start, false);
}

// Validate UTF-8 bytes in `s` (RFC 7493 / Go json/v2 strict UTF-8 default).
fn valid_utf8(s: const u8[:]) -> bool {
    var i: i64 = 0;
    let n = s.len;
    while i < n {
        let b0 = s[i];
        if b0 < 0x80 { i += 1; continue; }
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard i + 1 < n && (s[i + 1] & 0xC0) == 0x80 else { return false; }
            i += 2;
        } else if b0 >= 0xE0 && b0 <= 0xEF {
            guard i + 2 < n else { return false; }
            let b1 = s[i + 1];
            let b2 = s[i + 2];
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 else { return false; }
            if b0 == 0xE0 && b1 < 0xA0 { return false; }
            if b0 == 0xED && b1 >= 0xA0 { return false; } // UTF-16 surrogate
            i += 3;
        } else if b0 >= 0xF0 && b0 <= 0xF4 {
            guard i + 3 < n else { return false; }
            let b1 = s[i + 1];
            let b2 = s[i + 2];
            let b3 = s[i + 3];
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 else { return false; }
            if b0 == 0xF0 && b1 < 0x90 { return false; }
            if b0 == 0xF4 && b1 > 0x8F { return false; }
            i += 4;
        } else {
            return false;
        }
    }
    return true;
}

fn scan_string_slow(src: const u8[:], cls: const u8[:], start: i64, first_pos: i64, check_utf8: bool) -> i64, bool {
    var pos = first_pos;
    var escaped = false;
    loop {
        if pos >= src.len { return -1, false; }
        let ch = src[pos];
        if ch == '"' {
            if check_utf8 && !valid_utf8(src[start..pos]) { return -1, false; }
            return pos, escaped;
        }
        if ch == '\\' {
            escaped = true;
            pos += 1;
            if pos >= src.len { return -1, false; }
            let esc = src[pos];
            if esc == '"' || esc == '\\' || esc == '/' || esc == 'b' || esc == 'f' || esc == 'n' || esc == 'r' || esc == 't' {
                pos += 1;
            } else if esc == 'u' {
                pos += 1;
                if pos + 4 > src.len { return -1, false; }
                var cp: i64 = 0;
                for k in 4 {
                    let d = ascii::hex_value(src[pos + k]);
                    if d < 0 { return -1, false; }
                    cp = cp * 16 + d;
                }
                pos += 4;
                if check_utf8 {
                    if cp >= 0xD800 && cp < 0xDC00 {
                        guard pos + 6 <= src.len && src[pos] == '\\' && src[pos + 1] == 'u' else { return -1, false; }
                        var lo: i64 = 0;
                        for k in 4 {
                            let d = ascii::hex_value(src[pos + 2 + k]);
                            if d < 0 { return -1, false; }
                            lo = lo * 16 + d;
                        }
                        guard lo >= 0xDC00 && lo < 0xE000 else { return -1, false; }
                        pos += 6;
                    } else if cp >= 0xDC00 && cp < 0xE000 {
                        return -1, false;
                    }
                }
            } else {
                return -1, false;
            }
            pos = find_str_special(src, cls, pos);
            continue;
        }
        return -1, false;
    }
}

// Validate string escapes and return (closing_quote_pos, has_escape). Returns (-1, false) on error.
// Fast path: if find_str_stop lands directly on '"', every preceding byte is proven valid unescaped ASCII!
fn scan_string_end(src: const u8[:], cls: const u8[:], start: i64, check_utf8: bool) -> i64, bool {
    let pos = find_str_stop(src, cls, start, check_utf8);
    if pos < src.len && src[pos] == '"' {
        return pos, false;
    }
    // Non-ASCII byte encountered before '"': scan to end and validate UTF-8
    let next_pos = if pos < src.len && src[pos] >= 0x80 { find_str_special(src, cls, pos + 1) } else { pos };
    return scan_string_slow(src, cls, start, next_pos, check_utf8);
}

// Unescape RFC 8259 string body (without surrounding quotes) into `dst` (u8[>..] or u8[..C]).
fn unescape_into<B>(raw: const u8[:], dst: B&, escaped: bool) -> bool {
    dst.clear();
    if !escaped {
        const if !same<B, u8[>..]> {
            guard raw.len <= dst.cap else { return false; }
        }
        dst.append(raw);
        return true;
    }
    var i: i64 = 0;
    while i < raw.len {
        let c = raw[i];
        if c != '\\' {
            const if !same<B, u8[>..]> { guard dst.len < dst.cap else { return false; } }
            dst.push(c);
            i += 1;
            continue;
        }
        i += 1;
        guard i < raw.len else { return false; }
        let e = raw[i];
        i += 1;
        var out_c: u8 = 0;
        if e == '"' || e == '\\' || e == '/' { out_c = e; }
        else if e == 'b' { out_c = 8; }
        else if e == 'f' { out_c = 12; }
        else if e == 'n' { out_c = '\n'; }
        else if e == 'r' { out_c = '\r'; }
        else if e == 't' { out_c = '\t'; }
        else if e == 'u' {
            guard i + 4 <= raw.len else { return false; }
            var cp: i64 = 0;
            for k in 4 {
                let d = ascii::hex_value(raw[i + k]);
                guard d >= 0 else { return false; }
                cp = cp * 16 + d;
            }
            i += 4;
            if cp >= 0xD800 && cp < 0xDC00 && i + 6 <= raw.len && raw[i] == '\\' && raw[i + 1] == 'u' {
                var lo: i64 = 0;
                for k in 4 {
                    let d = ascii::hex_value(raw[i + 2 + k]);
                    guard d >= 0 else { return false; }
                    lo = lo * 16 + d;
                }
                if lo >= 0xDC00 && lo < 0xE000 {
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    i += 6;
                }
            }
            if cp < 128 {
                out_c = cp as! u8;
            } else {
                var tmp: u8[..4] = "";
                if cp < 0x800 {
                    tmp.push((0xC0 | (cp >> 6)) as! u8);
                    tmp.push((0x80 | (cp & 0x3F)) as! u8);
                } else if cp < 0x10000 {
                    tmp.push((0xE0 | (cp >> 12)) as! u8);
                    tmp.push((0x80 | ((cp >> 6) & 0x3F)) as! u8);
                    tmp.push((0x80 | (cp & 0x3F)) as! u8);
                } else {
                    tmp.push((0xF0 | (cp >> 18)) as! u8);
                    tmp.push((0x80 | ((cp >> 12) & 0x3F)) as! u8);
                    tmp.push((0x80 | ((cp >> 6) & 0x3F)) as! u8);
                    tmp.push((0x80 | (cp & 0x3F)) as! u8);
                }
                const if !same<B, u8[>..]> { guard dst.len + tmp.len <= dst.cap else { return false; } }
                dst.append(tmp);
                continue;
            }
        } else {
            return false;
        }
        const if !same<B, u8[>..]> { guard dst.len < dst.cap else { return false; } }
        dst.push(out_c);
    }
    return true;
}

const POW10: f64[23] = [
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
];

const MAX_I64_U: u64 = 9223372036854775807;

struct ScannedNum {
    end:     i64  = 0,
    is_int:  bool = false,
    is_uint: bool = false,
    neg:     bool = false,
    ival:    i64  = 0,
    uval:    u64  = 0,
    fval:    f64  = 0.0,
}

// Syntax-only RFC 8259 number scanner (returns end offset, or `start` on invalid number).
// Pure and stackless: used by skip_value/read_value_span without invoking float parsing.
fn scan_number_end(src: const u8[:], start: i64) -> i64 {
    var pos = start;
    guard pos < src.len else { return start; }
    if src[pos] == '-' {
        pos += 1;
        guard pos < src.len && src[pos] >= '0' && src[pos] <= '9' else { return start; }
    }
    if src[pos] == '0' {
        pos += 1;
        if pos < src.len && src[pos] >= '0' && src[pos] <= '9' { return start; }
    } else if src[pos] >= '1' && src[pos] <= '9' {
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' { pos += 1; }
    } else {
        return start;
    }
    if pos < src.len && src[pos] == '.' {
        pos += 1;
        let fstart = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' { pos += 1; }
        guard pos > fstart else { return start; }
    }
    if pos < src.len && (src[pos] == 'e' || src[pos] == 'E') {
        pos += 1;
        if pos < src.len && (src[pos] == '+' || src[pos] == '-') { pos += 1; }
        let estart = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' { pos += 1; }
        guard pos > estart else { return start; }
    }
    return pos;
}

// Pure, stackless exact signed integer scanner (handles full i64 range including -2^63).
fn scan_int_exact(src: const u8[:], start: i64) -> i64, i64, bool {
    var pos = start;
    guard pos < src.len else { return start, 0, false; }
    var neg = false;
    if src[pos] == '-' {
        neg = true;
        pos += 1;
        guard pos < src.len else { return start, 0, false; }
    }
    var mant: u64 = 0;
    if src[pos] == '0' {
        pos += 1;
        if pos < src.len && src[pos] >= '0' && src[pos] <= '9' { return start, 0, false; }
    } else if src[pos] >= '1' && src[pos] <= '9' {
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            let d = (src[pos] - '0') as u64;
            if mant > 1844674407370955161 || (mant == 1844674407370955161 && d > 5) {
                return start, 0, false;
            }
            mant = mant * 10 + d;
            pos += 1;
        }
    } else {
        return start, 0, false;
    }
    if pos < src.len && (src[pos] == '.' || src[pos] == 'e' || src[pos] == 'E') {
        return start, 0, false;
    }
    let fits_i64 = mant <= MAX_I64_U || (neg && mant == MAX_I64_U + 1);
    guard fits_i64 else { return start, 0, false; }
    let iv = if neg { (0 - mant) as! i64 } else { mant as! i64 };
    return pos, iv, true;
}

// Pure, stackless exact unsigned integer scanner (full u64 range).
fn scan_uint_exact(src: const u8[:], start: i64) -> i64, u64, bool {
    var pos = start;
    guard pos < src.len else { return start, 0, false; }
    var mant: u64 = 0;
    if src[pos] == '0' {
        pos += 1;
        if pos < src.len && src[pos] >= '0' && src[pos] <= '9' { return start, 0, false; }
    } else if src[pos] >= '1' && src[pos] <= '9' {
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            let d = (src[pos] - '0') as u64;
            if mant > 1844674407370955161 || (mant == 1844674407370955161 && d > 5) {
                return start, 0, false;
            }
            mant = mant * 10 + d;
            pos += 1;
        }
    } else {
        return start, 0, false;
    }
    if pos < src.len && (src[pos] == '.' || src[pos] == 'e' || src[pos] == 'E') {
        return start, 0, false;
    }
    return pos, mant, true;
}

// Strict RFC 8259 number scanner with fast integer + single-rounding short float path.
fn scan_number(src: const u8[:], start: i64) -> ScannedNum {
    let bad = ScannedNum { end: start, .. };
    var pos = start;
    guard pos < src.len else { return bad; }
    var neg = false;
    if src[pos] == '-' {
        neg = true;
        pos += 1;
        guard pos < src.len && src[pos] >= '0' && src[pos] <= '9' else { return bad; }
    }
    var mant:   u64 = 0;
    var digits: i64 = 0;
    var overflow = false;
    if src[pos] == '0' {
        pos += 1;
        digits = 1;
        // RFC 8259 forbids leading zeros like 01
        if pos < src.len && src[pos] >= '0' && src[pos] <= '9' { return bad; }
    } else if src[pos] >= '1' && src[pos] <= '9' {
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            let d = (src[pos] - '0') as u64;
            if mant > 1844674407370955161 || (mant == 1844674407370955161 && d > 5) {
                overflow = true;
            } else {
                mant = mant * 10 + d;
            }
            pos += 1;
            digits += 1;
        }
    } else {
        return bad;
    }

    var frac_digits: i64 = 0;
    var has_frac = false;
    var has_exp = false;
    if pos < src.len && src[pos] == '.' {
        has_frac = true;
        pos += 1;
        let fstart = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            if digits + (pos - fstart) < 18 {
                mant = mant * 10 + (src[pos] - '0');
            }
            pos += 1;
        }
        frac_digits = pos - fstart;
        guard frac_digits > 0 else { return bad; }
    }
    if pos < src.len && (src[pos] == 'e' || src[pos] == 'E') {
        has_exp = true;
        pos += 1;
        if pos < src.len && (src[pos] == '+' || src[pos] == '-') { pos += 1; }
        let estart = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' { pos += 1; }
        guard pos > estart else { return bad; }
    }

    if !has_frac && !has_exp && !overflow {
        let fits_i64 = mant <= MAX_I64_U || (neg && mant == MAX_I64_U + 1);
        let iv = if neg { (0 - mant) as! i64 } else { mant as! i64 };
        let fv = if neg { -(mant as f64) } else { mant as f64 };
        return ScannedNum {
            end:     pos,
            is_int:  fits_i64,
            is_uint: !neg,
            neg:     neg,
            ival:    iv,
            uval:    mant,
            fval:    fv,
        };
    }

    if !has_exp && !overflow && digits + frac_digits <= 15 && frac_digits <= 22 {
        let fv = mant / POW10[frac_digits];
        return ScannedNum {
            end:  pos,
            neg:  neg,
            fval: if neg { -fv } else { fv },
            ..
        };
    }

    let fv, ok = parse_flt(src[start..pos]);
    guard ok else { return bad; }
    return ScannedNum { end: pos, neg: neg, fval: fv, .. };
}

// --- Direct register-cursor scalar scanners (zero StateMachine overhead) ---

inline fn scan_bool_at(src: const u8[:], cls: const u8[:], pos: i64&) -> bool, bool {
    var p = skip_ws(src, cls, pos);
    if p + 4 <= src.len && src[p..p + 4] == "true" {
        pos = p + 4;
        return true, true;
    }
    if p + 5 <= src.len && src[p..p + 5] == "false" {
        pos = p + 5;
        return false, true;
    }
    pos = p;
    return false, false;
}

inline fn scan_null_at(src: const u8[:], cls: const u8[:], pos: i64&) -> bool {
    var p = skip_ws(src, cls, pos);
    if p + 4 <= src.len && src[p..p + 4] == "null" {
        pos = p + 4;
        return true;
    }
    pos = p;
    return false;
}

fn scan_int_at(src: const u8[:], cls: const u8[:], pos: i64&) -> i64, bool {
    var p = skip_ws(src, cls, pos);
    guard p < src.len else { pos = p; return 0, false; }
    let start = p;
    var neg = false;
    if src[p] == '-' {
        neg = true;
        p += 1;
        guard p < src.len else { pos = start; return 0, false; }
    }
    let zero: u8 = '0';
    let d0 = src[p] - zero;
    if d0 >= 1 && d0 <= 9 {
        var mant: u64 = d0;
        p += 1;
        let dstart = p;
        while p < src.len {
            let d = src[p] - zero;
            if d > 9 { break; }
            mant = mant * 10 + d;
            p += 1;
        }
        if p - dstart < 18 && (p >= src.len || (src[p] != '.' && src[p] != 'e' && src[p] != 'E')) {
            pos = p;
            return if neg { -(mant as! i64) } else { mant as! i64 }, true;
        }
    } else if d0 == 0 && (p + 1 >= src.len || (src[p + 1] - zero) > 9 && src[p + 1] != '.' && src[p + 1] != 'e' && src[p + 1] != 'E') {
        pos = p + 1;
        return 0, true;
    }
    let end, iv, ok = scan_int_exact(src, start);
    guard ok else { pos = start; return 0, false; }
    pos = end;
    return iv, true;
}

fn scan_float_at(src: const u8[:], cls: const u8[:], pos: i64&) -> f64, bool {
    var p = skip_ws(src, cls, pos);
    guard p < src.len else { pos = p; return 0.0, false; }
    let start = p;
    var neg = false;
    if src[p] == '-' {
        neg = true;
        p += 1;
        guard p < src.len else { pos = start; return 0.0, false; }
    }
    var mant:   u64 = 0;
    var digits: i64 = 0;
    let zero: u8 = '0';
    let d0 = src[p] - zero;
    if d0 == 0 {
        p += 1;
        digits = 1;
        if p < src.len && (src[p] - zero) <= 9 {
            pos = start;
            return 0.0, false;
        }
    } else if d0 <= 9 {
        mant = d0;
        p += 1;
        digits = 1;
        while p < src.len {
            let d = src[p] - zero;
            if d > 9 { break; }
            mant = mant * 10 + d;
            p += 1;
            digits += 1;
        }
    } else {
        pos = start;
        return 0.0, false;
    }
    var frac: i64 = 0;
    if p < src.len && src[p] == '.' {
        p += 1;
        let fstart = p;
        while p < src.len {
            let d = src[p] - zero;
            if d > 9 { break; }
            mant = mant * 10 + d;
            p += 1;
        }
        frac = p - fstart;
        guard frac > 0 else { pos = start; return 0.0, false; }
    }
    if (p >= src.len || (src[p] != 'e' && src[p] != 'E')) && digits + frac <= 15 && frac <= 22 {
        pos = p;
        let fv = if frac == 0 { mant as f64 } else { mant / POW10[frac] };
        return if neg { -fv } else { fv }, true;
    }
    let n = scan_number(src, start);
    guard n.end > start else { pos = start; return 0.0, false; }
    pos = n.end;
    return n.fval, true;
}

inline fn scan_string_at(src: const u8[:], cls: const u8[:], pos: i64&, check_utf8: bool) -> i64, i64, bool, bool {
    let p = skip_ws(src, cls, pos);
    guard p < src.len && src[p] == '"' else { pos = p; return 0, 0, false, false; }
    let start = p + 1;
    let end, escaped = scan_string_end(src, cls, start, check_utf8);
    guard end >= 0 else { pos = p; return 0, 0, false, false; }
    pos = end + 1;
    return start, end - start, escaped, true;
}

// --- Zero-cls register-cursor scanners (used by jsonv2::unmarshal fast path) ---

// Out-of-line cold whitespace scanner (8-byte space SWAR + SIMD handoff for long runs).
// Kept > inline threshold so `skip_ws_src` stays a 2-instruction check in hot struct loops.
fn skip_ws_src_slow(src: const u8[:], start: i64) -> i64 {
    var pos = start;
    if pos < 0 { return pos; }
    let lim = src.len - 8;
    while pos <= lim {
        let w = scan_u64le(src, pos);
        if w == 0x2020202020202020 {
            pos += 8;
            if pos - start >= 32 && src.len - pos >= 64 {
                return simd_skip_ws(src, pos);
            }
            continue;
        }
        break;
    }
    var steps: i64 = 0;
    while pos < src.len && is_ws(src[pos]) {
        pos += 1;
        steps += 1;
        if steps == 32 && src.len - pos >= 64 {
            return simd_skip_ws(src, pos);
        }
    }
    return pos;
}

inline fn skip_ws_src(src: const u8[:], start: i64) -> i64 {
    guard start < 0 || start >= src.len || src[start] > ' ' else { return skip_ws_src_slow(src, start); }
    return start;
}

// Fast BCE-clean check for exact `"<fname>":` (first) or `,"<fname>":` (!first).
// Combines delimiter checks branchlessly; returns new pos after ':' on match, or -1 on miss.
inline fn consume_key_fast(src: const u8[:], pos: i64, fname: const u8[:], first: bool) -> i64 {
    let flen = fname.len;
    if !first {
        if flen > 0 && pos >= 0 && pos + flen + 4 <= src.len {
            let d = (src[pos] ^ ',')
                | (src[pos + 1] ^ '"')
                | (src[pos + flen + 2] ^ '"')
                | (src[pos + flen + 3] ^ ':');
            if d == 0 && src[pos + 2..pos + 2 + flen] == fname {
                return pos + flen + 4;
            }
        }
    } else if flen > 0 && pos >= 0 && pos + flen + 3 <= src.len {
        let d = (src[pos] ^ '"')
            | (src[pos + flen + 1] ^ '"')
            | (src[pos + flen + 2] ^ ':');
        if d == 0 && src[pos + 1..pos + 1 + flen] == fname {
            return pos + flen + 3;
        }
    }
    return -1;
}

// Out-of-line whitespace-tolerant key match fallback (pos by value; returns new pos or -1).
fn match_key_ws(src: const u8[:], pos_in: i64, fname: const u8[:], first: bool) -> i64 {
    var p = pos_in;
    if !first {
        p = skip_ws_src(src, p);
        guard p >= 0 && p < src.len && src[p] == ',' else { return -1; }
        p += 1;
    }
    p = skip_ws_src(src, p);
    let flen = fname.len;
    guard flen > 0 && p >= 0 && p + flen + 2 <= src.len && src[p] == '"' else { return -1; }
    let ks = p + 1;
    guard src[ks + flen] == '"' && src[ks..ks + flen] == fname else { return -1; }
    p = skip_ws_src(src, ks + flen + 1);
    guard p >= 0 && p < src.len && src[p] == ':' else { return -1; }
    return p + 1;
}

fn scan_string_end_src_slow(src: const u8[:], start: i64, check_utf8: bool) -> i64, bool {
    let pos = find_str_stop_swar(src, start, check_utf8);
    if pos < src.len && src[pos] == '"' {
        return pos, false;
    }
    let next_pos = if pos < src.len && src[pos] >= 0x80 { find_str_stop_swar(src, pos + 1, false) } else { pos };
    return scan_string_slow(src, "", start, next_pos, check_utf8);
}

// Single-return 3-word (<= 23-byte) inline SWAR string-length scanner; returns 0..23 or -1 on slow path.
inline fn scan_string_len_fast(src: const u8[:], start: i64, check_utf8: bool) -> i64 {
    if start >= 0 && start + 24 <= src.len {
        let w = src[start..start + 24];
        let w0 = scan_u64le(w, 0);
        let m0 = swar_str_mask(w0, check_utf8);
        if m0 != 0 {
            let tz = ctz(m0);
            if ((w0 >> (tz & 56)) & 0xFF) == '"' { return tz >> 3; }
            return -1;
        }
        let w1 = scan_u64le(w, 8);
        let m1 = swar_str_mask(w1, check_utf8);
        if m1 != 0 {
            let tz = ctz(m1);
            if ((w1 >> (tz & 56)) & 0xFF) == '"' { return 8 + (tz >> 3); }
            return -1;
        }
        let w2 = scan_u64le(w, 16);
        let m2 = swar_str_mask(w2, check_utf8);
        if m2 != 0 {
            let tz = ctz(m2);
            if ((w2 >> (tz & 56)) & 0xFF) == '"' { return 16 + (tz >> 3); }
            return -1;
        }
    }
    return -1;
}

inline fn scan_string_end_src_fast(src: const u8[:], start: i64, check_utf8: bool) -> i64 {
    let slen = scan_string_len_fast(src, start, check_utf8);
    if slen >= 0 { return start + slen; }
    return -1;
}

// Inline 3-word SWAR fast path; falls back out-of-line for longer/escaped/non-ASCII/tail strings.
inline fn scan_string_end_src(src: const u8[:], start: i64, check_utf8: bool) -> i64, bool {
    let slen = scan_string_len_fast(src, start, check_utf8);
    guard slen >= 0 else { return scan_string_end_src_slow(src, start, check_utf8); }
    return start + slen, false;
}

inline fn scan_string_src(src: const u8[:], pos: i64&, check_utf8: bool) -> i64, i64, bool, bool {
    var p = pos;
    if p < src.len && src[p] != '"' { p = skip_ws_src(src, p); }
    guard p >= 0 && p < src.len && src[p] == '"' else { pos = p; return 0, 0, false, false; }
    let start = p + 1;
    let end, escaped = scan_string_end_src(src, start, check_utf8);
    guard end >= 0 else { pos = p; return 0, 0, false, false; }
    pos = end + 1;
    return start, end - start, escaped, true;
}

// Out-of-line slow path for long / escaped / non-ASCII / tail borrowed strings (single guard call => GS_NOINLINE).
fn scan_string_borrowed_slow(src: const u8[:], pos_in: i64, out: (const u8[:])&, check_utf8: bool) -> i64 {
    let p = skip_ws_src(src, pos_in);
    guard p >= 0 && p < src.len && src[p] == '"' else { return -1; }
    let start = p + 1;
    let stop = find_str_stop_swar(src, start, check_utf8);
    if stop < src.len && src[stop] == '"' {
        out = src[start..stop];
        return stop + 1;
    }
    let next_pos = if stop < src.len && src[stop] >= 0x80 { find_str_stop_swar(src, stop + 1, false) } else { stop };
    let end, escaped = scan_string_slow(src, "", start, next_pos, check_utf8);
    guard end >= 0 && !escaped else { return -1; }
    out = src[start..end];
    return end + 1;
}

// Single-return inlined zero-copy string scanner for `const u8[:]` fields (returns new pos >= 0, or -1 on error).
inline fn scan_string_borrowed(src: const u8[:], pos_in: i64, out: (const u8[:])&, check_utf8: bool) -> i64 {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] != '"' { p = skip_ws_src(src, p); }
    var slen: i64 = -1;
    if p >= 0 && p + 25 <= src.len && src[p] == '"' {
        slen = scan_string_len_fast(src, p + 1, check_utf8);
    }
    guard slen >= 0 && slen <= 23 else {
        return scan_string_borrowed_slow(src, p, out, check_utf8);
    }
    let start = p + 1;
    let w = src[start..start + 24];
    out = w[..slen];
    return start + slen + 1;
}

// Out-of-line slow path for long / escaped / non-ASCII / tail owned/inline strings (single guard call => GS_NOINLINE).
fn scan_string_into_slow<B>(src: const u8[:], pos_in: i64, dst: B&, check_utf8: bool) -> i64 {
    let p = skip_ws_src(src, pos_in);
    guard p >= 0 && p < src.len && src[p] == '"' else { return -1; }
    let start = p + 1;
    let stop = find_str_stop_swar(src, start, check_utf8);
    var end: i64 = -1;
    var escaped = false;
    if stop < src.len && src[stop] == '"' {
        end = stop;
    } else {
        let next_pos = if stop < src.len && src[stop] >= 0x80 { find_str_stop_swar(src, stop + 1, false) } else { stop };
        end, escaped = scan_string_slow(src, "", start, next_pos, check_utf8);
    }
    guard end >= 0 else { return -1; }
    guard unescape_into(src[start..end], dst, escaped) else { return -1; }
    return end + 1;
}

// Single-return inlined string scanner for `u8[..C]` / `u8[>..]` fields (returns new pos >= 0, or -1 on error).
inline fn scan_string_into<B>(src: const u8[:], pos_in: i64, dst: B&, check_utf8: bool) -> i64 {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] != '"' { p = skip_ws_src(src, p); }
    var slen: i64 = -1;
    if p >= 0 && p + 25 <= src.len && src[p] == '"' {
        slen = scan_string_len_fast(src, p + 1, check_utf8);
    }
    guard slen >= 0 && slen <= 23 else {
        return scan_string_into_slow(src, p, dst, check_utf8);
    }
    let start = p + 1;
    let w = src[start..start + 24];
    let raw = w[..slen];
    dst.clear();
    const if !same<B, u8[>..]> {
        guard raw.len <= dst.cap else { return -1; }
    }
    dst.append(raw);
    return start + slen + 1;
}

// Single-return inlined boolean scanner using 4-byte LE word comparisons (returns new pos >= 0, or -1 on error).
inline fn scan_bool_into(src: const u8[:], pos_in: i64, out: bool&) -> i64 {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] <= ' ' { p = skip_ws_src(src, p); }
    if p >= 0 && p + 5 <= src.len {
        let w = scan_u32le(src, p);
        if w == 0x65757274 { // "true"
            out = true;
            return p + 4;
        }
        if w == 0x736c6166 && src[p + 4] == 'e' { // "false"
            out = false;
            return p + 5;
        }
    } else if p >= 0 && p + 4 <= src.len && scan_u32le(src, p) == 0x65757274 {
        out = true;
        return p + 4;
    }
    return -1;
}

inline fn scan_bool_src(src: const u8[:], pos: i64&) -> bool, bool {
    var v = false;
    let np = scan_bool_into(src, pos, v);
    if np >= 0 { pos = np; return v, true; }
    return false, false;
}

inline fn scan_null_src(src: const u8[:], pos: i64&) -> bool {
    var p = pos;
    if p >= 0 && p < src.len && src[p] <= ' ' { p = skip_ws_src(src, p); }
    if p >= 0 && p + 4 <= src.len && scan_u32le(src, p) == 0x6c6c756e { // "null"
        pos = p + 4;
        return true;
    }
    pos = p;
    return false;
}

// Out-of-line integer fallback (single guard call + full exact parser => GS_NOINLINE).
fn scan_int_into_slow(src: const u8[:], pos_in: i64, out: i64&) -> i64 {
    let p = skip_ws_src(src, pos_in);
    guard p >= 0 && p < src.len else { return -1; }
    var pos = p;
    var neg = false;
    if src[pos] == '-' {
        neg = true;
        pos += 1;
        guard pos < src.len else { return -1; }
    }
    var mant: u64 = 0;
    if src[pos] == '0' {
        pos += 1;
        if pos < src.len && src[pos] >= '0' && src[pos] <= '9' { return -1; }
    } else if src[pos] >= '1' && src[pos] <= '9' {
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            let d = (src[pos] - '0') as u64;
            if mant > 1844674407370955161 || (mant == 1844674407370955161 && d > 5) { return -1; }
            mant = mant * 10 + d;
            pos += 1;
        }
    } else {
        return -1;
    }
    if pos < src.len && (src[pos] == '.' || src[pos] == 'e' || src[pos] == 'E') { return -1; }
    guard mant <= MAX_I64_U || (neg && mant == MAX_I64_U + 1) else { return -1; }
    out = if neg { (0 - mant) as! i64 } else { mant as! i64 };
    return pos;
}

// Single-return inlined i64 scanner with 8-digit SWAR + BCE-free 16-byte window (returns new pos >= 0, or -1).
inline fn scan_int_into(src: const u8[:], pos_in: i64, out: i64&) -> i64 {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] <= ' ' { p = skip_ws_src(src, p); }
    var res: i64 = -1;
    if p >= 0 && p + 17 <= src.len {
        var q = p;
        var neg = false;
        if src[q] == '-' { neg = true; q += 1; }
        let win = src[q..q + 16];
        let zero: u8 = '0';
        let d0 = win[0] - zero;
        if d0 >= 1 && d0 <= 9 {
            var mant: u64 = 0;
            var i:    i64 = 0;
            let w0 = scan_u64le(win, 0);
            if is_eight_digits(w0) {
                mant = parse_eight_digits(w0);
                i = 8;
            } else {
                mant = d0;
                i = 1;
            }
            while i < 16 {
                let d = win[i] - zero;
                if d > 9 { break; }
                mant = mant * 10 + d;
                i += 1;
            }
            if i < 16 {
                let term = win[i];
                if term != '.' && term != 'e' && term != 'E' {
                    out = if neg { -(mant as! i64) } else { mant as! i64 };
                    res = q + i;
                }
            }
        } else if d0 == 0 && (win[1] - zero) > 9 && win[1] != '.' && win[1] != 'e' && win[1] != 'E' {
            out = 0;
            res = q + 1;
        }
    }
    guard res >= 0 else { return scan_int_into_slow(src, p, out); }
    return res;
}

fn scan_int_src(src: const u8[:], pos: i64&) -> i64, bool {
    var v: i64 = 0;
    let np = scan_int_into(src, pos, v);
    if np >= 0 { pos = np; return v, true; }
    return 0, false;
}

// Out-of-line float fallback (single guard call + full scan_number => GS_NOINLINE).
fn scan_float_into_slow(src: const u8[:], pos_in: i64, out: f64&) -> i64 {
    let p = skip_ws_src(src, pos_in);
    guard p >= 0 && p < src.len else { return -1; }
    let n = scan_number(src, p);
    guard n.end > p else { return -1; }
    out = n.fval;
    return n.end;
}

// Single-return inlined f64 scanner with tight BCE-free 16-byte window (returns new pos >= 0, or -1).
inline fn scan_float_into(src: const u8[:], pos_in: i64, out: f64&) -> i64 {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] <= ' ' { p = skip_ws_src(src, p); }
    var res: i64 = -1;
    if p >= 0 && p + 17 <= src.len {
        var q = p;
        var neg = false;
        if src[q] == '-' { neg = true; q += 1; }
        let win = src[q..q + 16];
        let zero: u8 = '0';
        var mant:   u64 = 0;
        var digits: i64 = 0;
        var i:      i64 = 0;
        let d0 = win[0] - zero;
        var ok_int = true;
        if d0 == 0 {
            i = 1;
            digits = 1;
            if (win[1] - zero) <= 9 { ok_int = false; }
        } else if d0 <= 9 {
            mant = d0;
            i = 1;
            digits = 1;
            while i < 15 {
                let d = win[i] - zero;
                if d > 9 { break; }
                mant = mant * 10 + d;
                i += 1;
                digits += 1;
            }
        } else {
            ok_int = false;
        }
        if ok_int {
            var frac: i64 = 0;
            var ok_frac = true;
            if i < 15 && win[i] == '.' {
                i += 1;
                let fstart = i;
                while i < 16 {
                    let d = win[i] - zero;
                    if d > 9 { break; }
                    mant = mant * 10 + d;
                    i += 1;
                }
                frac = i - fstart;
                if frac == 0 { ok_frac = false; }
            }
            if ok_frac && i < 16 && digits + frac <= 15 && win[i] != 'e' && win[i] != 'E' && (win[i] - zero) > 9 {
                let fv = if frac == 0 {
                    mant as f64
                } else if mant == 0 {
                    0.0
                } else {
                    mant / POW10[frac]
                };
                out = if neg { -fv } else { fv };
                res = q + i;
            }
        }
    }
    guard res >= 0 else { return scan_float_into_slow(src, p, out); }
    return res;
}

fn scan_float_src(src: const u8[:], pos: i64&) -> f64, bool {
    var v: f64 = 0.0;
    let np = scan_float_into(src, pos, v);
    if np >= 0 { pos = np; return v, true; }
    return 0.0, false;
}
