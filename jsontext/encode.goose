// Streaming syntactic JSON Encoder (modeled on Go's encoding/json/jsontext.Encoder).
// Validates container nesting, emits implicit ':' and ',', supports compact and pretty output,
// HTML/JS escaping, and shortest round-trip IEEE-754 float formatting.
namespace jsontext;

import std;
import .token;
import .state;
import .scan;
import .decode;

struct Encoder {
    out:     u8[>..]&,
    st:      StateMachine = StateMachine { .. },
    opts:    Options      = Options { .. },
    err:     SyntaxError  = SyntaxError { .. },
    compact: bool         = false,
}

inline fn is_compact_opts(o: Options&) -> bool {
    !o.multiline && o.indent.len == 0 && !o.space_after_colon && !o.space_after_comma
        && !o.escape_for_html && !o.escape_for_js
}

fn enc_fail(e: Encoder&, msg: const u8[:]) {
    if e.err.ok {
        e.err.ok = false;
        e.err.byte_offset = e.out.len;
        e.err.msg.clear();
        let n = if msg.len > e.err.msg.cap { e.err.msg.cap } else { msg.len };
        e.err.msg.append(msg[..n]);
    }
}

inline fn enc_newline(e: Encoder&) {
    if e.opts.multiline || e.opts.indent.len > 0 {
        e.out.push('\n');
        if e.opts.indent_prefix.len > 0 {
            e.out.append(e.opts.indent_prefix);
        }
        let d = state_depth(e.st);
        if e.opts.indent.len > 0 {
            for _ in d { e.out.append(e.opts.indent); }
        } else {
            for _ in d { e.out.append("  "); }
        }
    }
}

fn enc_before_value_slow(e: Encoder&) -> bool {
    guard e.err.ok else { return false; }
    let st = state_cur(e.st);
    if st == ST_TOP_BEFORE { return true; }
    if st == ST_OBJ_VAL {
        e.out.push(':');
        if e.opts.space_after_colon || e.opts.multiline || e.opts.indent.len > 0 {
            e.out.push(' ');
        }
        return true;
    }
    if st == ST_ARR_FIRST {
        enc_newline(e);
        return true;
    }
    if st == ST_ARR_NEXT {
        e.out.push(',');
        if e.opts.multiline || e.opts.indent.len > 0 {
            enc_newline(e);
        } else if e.opts.space_after_comma {
            e.out.push(' ');
        }
        return true;
    }
    if st == ST_TOP_AFTER {
        enc_fail(e, "cannot write second top-level value");
        return false;
    }
    enc_fail(e, "expected object member name");
    return false;
}

// Emit separator/colon/indent before writing a value (inline fast path for compact nested writes).
inline fn enc_before_value(e: Encoder&) -> bool {
    if e.err.ok && e.st.cur_state == ST_TOP_BEFORE { return true; }
    return enc_before_value_slow(e);
}

inline fn enc_after_scalar(e: Encoder&) {
    let st = state_cur(e.st);
    if st == ST_TOP_BEFORE { state_set(e.st, ST_TOP_AFTER); }
    else if st == ST_OBJ_VAL { state_set(e.st, ST_OBJ_NEXT); }
    else if st == ST_ARR_FIRST { state_set(e.st, ST_ARR_NEXT); }
}

// SIMD byte-scan for large output strings (>= 64 bytes): zero-allocation stack-chunked AVX2/AVX-512 scan.
fn simd_check_out_ascii(s: const u8[:]) -> bool {
    var flags: u8[256] = [0; 256];
    var off:   i64     = 0;
    while off < s.len {
        let rem = s.len - off;
        let n = if rem > 256 { 256 } else { rem };
        let chunk = s[off..off + n];
        simd for i in n {
            let c = chunk[i];
            flags[i] = if c < 0x20 || c >= 0x80 || c == '"' || c == '\\' { 1 } else { 0 };
        }
        let lim = n - 8;
        var pos: i64 = 0;
        while pos <= lim {
            if scan_u64le(flags, pos) != 0 { return false; }
            pos += 8;
        }
        while pos < n {
            if flags[pos] != 0 { return false; }
            pos += 1;
        }
        off += n;
    }
    return true;
}

// Byte-class table for branchless string output scanning:
// bit 0 (1) = control (<0x20), '"', or '\'; bit 1 (2) = HTML ('<', '>', '&'); bit 2 (4) = non-ASCII (>=0x80).
const OUT_CLASS: u8[256] = [
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 2, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
];

fn classify_out_string_slow(s: const u8[:], html: bool, js: bool, check_utf8: bool) -> i32 {
    if !html && !js && s.len >= 64 {
        if simd_check_out_ascii(s) { return 0; }
    }
    var bad: u8 = 0;
    for c in s { bad |= OUT_CLASS[c]; }
    if (bad & 4) != 0 {
        if check_utf8 && !valid_utf8(s) { return 2; }
        if js { return 1; }
    }
    let esc_mask: u8 = if html { 3 } else { 1 };
    return if (bad & esc_mask) != 0 { 1 } else { 0 };
}

// Fast 8-byte SWAR check for compact plain ASCII strings (< 64 bytes); returns true if no escape/UTF-8 needed.
inline fn is_plain_ascii_short(s: const u8[:]) -> bool {
    var pos: i64 = 0;
    let lim = s.len - 8;
    while pos <= lim {
        if swar_str_mask(scan_u64le(s, pos), true) != 0 { return false; }
        pos += 8;
    }
    var bad: u8 = 0;
    while pos < s.len {
        bad |= OUT_CLASS[s[pos]];
        pos += 1;
    }
    return (bad & 5) == 0;
}

// Single-pass branchless/SWAR/SIMD ASCII fast check: returns 0=plain valid ASCII, 1=needs escaping, 2=invalid UTF-8.
inline fn classify_out_string(s: const u8[:], html: bool, js: bool, check_utf8: bool) -> i32 {
    if !html && !js && s.len < 64 {
        guard is_plain_ascii_short(s) else { return classify_out_string_slow(s, false, false, check_utf8); }
        return 0;
    }
    return classify_out_string_slow(s, html, js, check_utf8);
}

fn write_hex4(out: u8[>..]&, v: u64) {
    let hex = "0123456789abcdef";
    out.append("\\u");
    out.push(hex[(v >> 12) & 15]);
    out.push(hex[(v >> 8) & 15]);
    out.push(hex[(v >> 4) & 15]);
    out.push(hex[v & 15]);
}

fn append_quoted_escaped(out: u8[>..]&, s: const u8[:], html: bool, js: bool) {
    out.push('"');
    var i:     i64 = 0;
    var start: i64 = 0;
    let n = s.len;
    while i < n {
        let c = s[i];
        var esc = c < 0x20 || c == '"' || c == '\\' || (html && (c == '<' || c == '>' || c == '&'));
        if !esc && js && c == 0xE2 && i + 2 < n && s[i + 1] == 0x80 && (s[i + 2] == 0xA8 || s[i + 2] == 0xA9) {
            out.append(s[start..i]);
            write_hex4(out, if s[i + 2] == 0xA8 { 0x2028 } else { 0x2029 });
            i += 3;
            start = i;
            continue;
        }
        if !esc { i += 1; continue; }
        out.append(s[start..i]);
        i += 1;
        start = i;
        if c == '"' || c == '\\' { out.push('\\'); out.push(c); }
        else if c == '\n' { out.append("\\n"); }
        else if c == '\r' { out.append("\\r"); }
        else if c == '\t' { out.append("\\t"); }
        else if c == 8 { out.append("\\b"); }
        else if c == 12 { out.append("\\f"); }
        else { write_hex4(out, c); }
    }
    out.append(s[start..]);
    out.push('"');
}

inline fn append_quoted(out: u8[>..]&, s: const u8[:], html: bool, js: bool) {
    if classify_out_string(s, html, js, false) == 0 {
        out.push('"');
        out.append(s);
        out.push('"');
        return;
    }
    append_quoted_escaped(out, s, html, js);
}

const DIGIT_PAIRS: u8[200] = [
    '0', '0', '0', '1', '0', '2', '0', '3', '0', '4', '0', '5', '0', '6', '0', '7', '0', '8', '0', '9',
    '1', '0', '1', '1', '1', '2', '1', '3', '1', '4', '1', '5', '1', '6', '1', '7', '1', '8', '1', '9',
    '2', '0', '2', '1', '2', '2', '2', '3', '2', '4', '2', '5', '2', '6', '2', '7', '2', '8', '2', '9',
    '3', '0', '3', '1', '3', '2', '3', '3', '3', '4', '3', '5', '3', '6', '3', '7', '3', '8', '3', '9',
    '4', '0', '4', '1', '4', '2', '4', '3', '4', '4', '4', '5', '4', '6', '4', '7', '4', '8', '4', '9',
    '5', '0', '5', '1', '5', '2', '5', '3', '5', '4', '5', '5', '5', '6', '5', '7', '5', '8', '5', '9',
    '6', '0', '6', '1', '6', '2', '6', '3', '6', '4', '6', '5', '6', '6', '6', '7', '6', '8', '6', '9',
    '7', '0', '7', '1', '7', '2', '7', '3', '7', '4', '7', '5', '7', '6', '7', '7', '7', '8', '7', '9',
    '8', '0', '8', '1', '8', '2', '8', '3', '8', '4', '8', '5', '8', '6', '8', '7', '8', '8', '8', '9',
    '9', '0', '9', '1', '9', '2', '9', '3', '9', '4', '9', '5', '9', '6', '9', '7', '9', '8', '9', '9',
];

// 8 digits at once into out[at..at + 8] using reciprocal multiplication (no division).
inline fn put8(out: u8[:], at: i64, v: u64) {
    let merged = (v / 10000) | ((v % 10000) << 32);
    let top = ((merged * 10486) >> 20) & 0x0000007F0000007F;
    let hundreds = ((merged - 100 * top) << 16) + top;
    var tens = ((hundreds * 103) >> 10) & 0x000F000F000F000F;
    tens += (hundreds - 10 * tens) << 8;
    let w = tens | 0x3030303030303030;
    let o = out[at..at + 8];
    for j in 8 { o[j] = (w >> (8 * j)) as! u8; }
}

inline fn put_digits(out: u8[:], v: u64) {
    var x = v;
    var i = out.len;
    while i >= 8 {
        put8(out, i - 8, x % 100000000);
        x /= 100000000;
        i -= 8;
    }
    while i >= 2 {
        let r = x % 100;
        x /= 100;
        i -= 2;
        out[i] = DIGIT_PAIRS[2 * r];
        out[i + 1] = DIGIT_PAIRS[2 * r + 1];
    }
    if i == 1 { out[0] = ('0' + x) as! u8; }
}

// Fast 2-digit-at-a-time signed integer formatter into `out` (itoa-style).
inline fn append_i64_fast(out: u8[>..]&, v: i64) {
    if v >= 0 && v < 100 {
        if v < 10 {
            out.push(('0' + v) as! u8);
        } else {
            let p = v * 2;
            out.append(DIGIT_PAIRS[p..p + 2]);
        }
        return;
    }
    var buf: u8[24] = [0; 24];
    var u:   u64    = if v < 0 { (0 - (v as! u64)) } else { v as! u64 };
    var i:   i64    = 24;
    while u >= 100 {
        let r = (u % 100) * 2;
        u /= 100;
        i -= 2;
        buf[i] = DIGIT_PAIRS[r];
        buf[i + 1] = DIGIT_PAIRS[r + 1];
    }
    if u >= 10 {
        let r = u * 2;
        i -= 2;
        buf[i] = DIGIT_PAIRS[r];
        buf[i + 1] = DIGIT_PAIRS[r + 1];
    } else {
        i -= 1;
        buf[i] = ('0' + u) as! u8;
    }
    if v < 0 {
        i -= 1;
        buf[i] = '-';
    }
    out.append(buf[i..24]);
}

inline fn append_u64_fast(out: u8[>..]&, v: u64) {
    if v < 100 {
        if v < 10 {
            out.push(('0' + v) as! u8);
        } else {
            let p = v * 2;
            out.append(DIGIT_PAIRS[p..p + 2]);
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
        buf[i] = DIGIT_PAIRS[r];
        buf[i + 1] = DIGIT_PAIRS[r + 1];
    }
    if u >= 10 {
        let r = u * 2;
        i -= 2;
        buf[i] = DIGIT_PAIRS[r];
        buf[i + 1] = DIGIT_PAIRS[r + 1];
    } else {
        i -= 1;
        buf[i] = ('0' + u) as! u8;
    }
    out.append(buf[i..24]);
}

// Fast exact Ryu shortest-digits path with 8/4/2/1-digit batch stripping; falls back to big-int shortest_digits.
fn ryu_digits(x: f64, out: u8[:]) -> i64, i64 {
    let b = float_text::bits_of(x);
    let be = ((b >> 52) & 0x7FF) as! i64;
    let frac = b & 0xFFFFFFFFFFFFF;
    let k = 17 - (((be - 1023) * 78913) >> 18);
    let t = 1077 - be - k;
    guard k >= 0 && k <= 27 && t >= 1 && t <= 63 else { return 0, 0; }
    let m = frac | 0x10000000000000;
    let even = (m & 1) == 0;
    let p = float_text::POW5[k];
    let nh, nl = float_text::mul_wide(m, p);
    let xh = (nh << 2) | (nl >> 62);
    let xl = nl << 2;
    var uh = xh;
    var ul = xl;
    for _ in 2 {
        ul += p;
        if ul < p { uh += 1; }
    }
    var lh = xh;
    var ll = xl;
    for _ in (if frac != 0 { 2 } else { 1 }) {
        if ll < p { lh -= 1; }
        ll -= p;
    }
    let low = ((1 as u64) << t) - 1;
    var vr = (xh << (64 - t)) | (xl >> t);
    var vp = (uh << (64 - t)) | (ul >> t);
    var vm = (lh << (64 - t)) | (ll >> t);
    let digits0 = if vr >= 1000000000000000000 { 19 } else { 18 };
    var vr_exact = (xl & low) == 0;
    var vm_exact = even && (ll & low) == 0;
    if !even && (ul & low) == 0 { vp -= 1; }
    var removed: i64 = 0;
    var c:       u64 = 0;
    if !vr_exact && !vm_exact {
        var round_up = false;
        // Strip 8 digits, then 4, then 2, then 1 (cuts 64-bit divisions by ~5x)
        let vp8 = vp / 100000000;
        let vm8 = vm / 100000000;
        if vp8 > vm8 {
            let vr8 = vr / 100000000;
            round_up = vr - 100000000 * vr8 >= 50000000;
            vr = vr8;
            vp = vp8;
            vm = vm8;
            removed += 8;
        }
        let vp4 = vp / 10000;
        let vm4 = vm / 10000;
        if vp4 > vm4 {
            let vr4 = vr / 10000;
            round_up = vr - 10000 * vr4 >= 5000;
            vr = vr4;
            vp = vp4;
            vm = vm4;
            removed += 4;
        }
        let vp2 = vp / 100;
        let vm2 = vm / 100;
        if vp2 > vm2 {
            let vr2 = vr / 100;
            round_up = vr - 100 * vr2 >= 50;
            vr = vr2;
            vp = vp2;
            vm = vm2;
            removed += 2;
        }
        loop {
            let vp10 = vp / 10;
            let vm10 = vm / 10;
            if vp10 <= vm10 { break; }
            let vr10 = vr / 10;
            round_up = vr - 10 * vr10 >= 5;
            vr = vr10;
            vp = vp10;
            vm = vm10;
            removed += 1;
        }
        c = vr + (if vr == vm || round_up { 1 } else { 0 });
    } else {
        var last: u64 = 0;
        loop {
            let vp10 = vp / 10;
            let vm10 = vm / 10;
            if vp10 <= vm10 { break; }
            let vr10 = vr / 10;
            vm_exact = vm_exact && vm - 10 * vm10 == 0;
            vr_exact = vr_exact && last == 0;
            last = vr - 10 * vr10;
            vr = vr10;
            vp = vp10;
            vm = vm10;
            removed += 1;
        }
        if vm_exact {
            loop {
                let vm10 = vm / 10;
                if vm - 10 * vm10 != 0 { break; }
                let vr10 = vr / 10;
                vr_exact = vr_exact && last == 0;
                last = vr - 10 * vr10;
                vr = vr10;
                vp /= 10;
                vm = vm10;
                removed += 1;
            }
        }
        if vr_exact && last == 5 && vr % 2 == 0 { last = 4; }
        c = vr + (if (vr == vm && !vm_exact) || last >= 5 { 1 } else { 0 });
    }
    var len = digits0 - removed;
    if c >= float_text::POW10_U64[len] { len += 1; }
    put_digits(out[..len], c);
    return len, len + removed - k;
}

inline fn lay_out_float(out: u8[>..]&, buf: u8[24]&, digits: i64, point: i64) {
    var len = digits;
    while len > 1 && buf[len] == '0' { len -= 1; }
    if point > 0 && point < len {
        for i in point { buf[i] = buf[i + 1]; }
        buf[point] = '.';
        out.append(buf[..len + 1]);
    } else if point >= len && point <= 16 {
        out.append(buf[1..len + 1]);
        for _ in point - len { out.push('0'); }
    } else if point > -5 && point <= 0 {
        out.append("0.");
        for _ in -point { out.push('0'); }
        out.append(buf[1..len + 1]);
    } else {
        out.push(buf[1]);
        if len > 1 {
            out.push('.');
            out.append(buf[2..len + 1]);
        }
        out.push('e');
        format(out, point - 1);
    }
}

fn append_float_slow(out: u8[>..]&, v: f64) {
    if v != v || v - v != 0.0 {
        out.append("null");
        return;
    }
    if v == 0.0 {
        out.append(if 1.0 / v < 0.0 { "-0" } else { "0" });
        return;
    }
    if v < 0.0 { out.push('-'); }
    let av = if v < 0.0 { -v } else { v };
    var buf:   u8[24] = [0; 24];
    var point: i64    = 0;
    let digits = float_text::shortest_digits(av, buf[1..18], point);
    lay_out_float(out, buf, digits, point);
}

// Shortest round-trip JSON float formatter:
// 1. Exact integer fast path (<= 2^53)
// 2. Exact 1-4 decimal fast path (|v| < 1e9, where ULP <= 1.2e-7 << 1e-4 guarantees uniqueness & shortest round-trip)
// 3. Exact 8/4/2/1-digit Ryu + big-int fallback for arbitrary IEEE-754 doubles
fn append_float(out: u8[>..]&, v: f64) {
    // Fast exact integer & short decimal paths
    if v >= -1000000000.0 && v <= 1000000000.0 {
        let iv = v as! i64;
        if iv == v {
            if iv == 0 && (float_text::bits_of(v) >> 63) != 0 {
                out.append("-0");
            } else {
                append_i64_fast(out, iv);
            }
            return;
        }
        // Check exact 1..4 decimal places (av < 1e9 -> ULP < 1.2e-7, so s4/10000.0 is unique & shortest)
        let neg = v < 0.0;
        let av = if neg { -v } else { v };
        let s4 = (av * 10000.0 + 0.5) as! u64;
        if s4 > 0 && s4 / 10000.0 == av {
            var buf: u8[24] = [0; 24];
            let ip = s4 / 10000;
            let fp = s4 - ip * 10000;
            // Write '.' + fractional digits directly into buf[19..24], strip trailing zeros
            let hi = (fp / 100) * 2;
            let lo = (fp % 100) * 2;
            buf[19] = '.';
            buf[20] = DIGIT_PAIRS[hi];
            buf[21] = DIGIT_PAIRS[hi + 1];
            buf[22] = DIGIT_PAIRS[lo];
            buf[23] = DIGIT_PAIRS[lo + 1];
            var end: i64 = 24;
            while end > 21 && buf[end - 1] == '0' { end -= 1; }
            // Write integer part right-to-left into buf[..19]
            var u = ip;
            var i: i64 = 19;
            while u >= 100 {
                let r = (u % 100) * 2;
                u /= 100;
                i -= 2;
                buf[i] = DIGIT_PAIRS[r];
                buf[i + 1] = DIGIT_PAIRS[r + 1];
            }
            if u >= 10 {
                let r = u * 2;
                i -= 2;
                buf[i] = DIGIT_PAIRS[r];
                buf[i + 1] = DIGIT_PAIRS[r + 1];
            } else {
                i -= 1;
                buf[i] = ('0' + u) as! u8;
            }
            if neg {
                i -= 1;
                buf[i] = '-';
            }
            out.append(buf[i..end]);
            return;
        }
    } else if v >= -9007199254740992.0 && v <= 9007199254740992.0 {
        let iv = v as! i64;
        if iv == v {
            append_i64_fast(out, iv);
            return;
        }
    }
    var buf: u8[24] = [0; 24];
    let digits, point = ryu_digits(v, buf[1..]);
    guard digits > 0 else { append_float_slow(out, v); return; }
    if v < 0.0 { out.push('-'); }
    lay_out_float(out, buf, digits, point);
}

// Fast validated compact string write directly into `out` (with optional `":"` prefix fusion).
inline fn append_colon_string_direct(out: u8[>..]&, e: Encoder&, s: const u8[:]) -> bool {
    let kind = classify_out_string(s, false, false, !e.opts.allow_invalid_utf8);
    if kind == 0 {
        out.append("\":\"");
        out.append(s);
        out.push('"');
        return true;
    }
    if kind == 2 {
        enc_fail(e, "invalid UTF-8 in string");
        return false;
    }
    out.append("\":");
    append_quoted_escaped(out, s, false, false);
    return true;
}

// Fast validated compact string write directly into `out` (no Encoder double-indirection).
inline fn append_string_direct(out: u8[>..]&, e: Encoder&, s: const u8[:]) -> bool {
    let kind = classify_out_string(s, false, false, !e.opts.allow_invalid_utf8);
    if kind == 0 {
        out.push('"');
        out.append(s);
        out.push('"');
        return true;
    }
    if kind == 2 {
        enc_fail(e, "invalid UTF-8 in string");
        return false;
    }
    append_quoted_escaped(out, s, false, false);
    return true;
}

// Fast validated compact string write directly into `e.out` (no state-machine overhead).
inline fn append_string_checked(e: Encoder&, s: const u8[:]) -> bool {
    let out .= e.out;
    return append_string_direct(out, e, s);
}

// --- Encoder write methods --------------------------------------------------

fn write_begin_object(e: Encoder&) -> bool {
    guard enc_before_value(e) else { return false; }
    guard state_push_obj(e.st) else { enc_fail(e, "exceeded max nesting depth"); return false; }
    e.out.push('{');
    return true;
}

fn write_end_object(e: Encoder&) -> bool {
    guard e.err.ok else { return false; }
    let st = state_cur(e.st);
    guard st == ST_OBJ_FIRST || st == ST_OBJ_NEXT else {
        enc_fail(e, "unexpected '}'");
        return false;
    }
    let non_empty = st == ST_OBJ_NEXT;
    state_pop(e.st);
    if non_empty { enc_newline(e); }
    e.out.push('}');
    return true;
}

fn write_begin_array(e: Encoder&) -> bool {
    guard enc_before_value(e) else { return false; }
    guard state_push_arr(e.st) else { enc_fail(e, "exceeded max nesting depth"); return false; }
    e.out.push('[');
    return true;
}

fn write_end_array(e: Encoder&) -> bool {
    guard e.err.ok else { return false; }
    let st = state_cur(e.st);
    guard st == ST_ARR_FIRST || st == ST_ARR_NEXT else {
        enc_fail(e, "unexpected ']'");
        return false;
    }
    let non_empty = st == ST_ARR_NEXT;
    state_pop(e.st);
    if non_empty { enc_newline(e); }
    e.out.push(']');
    return true;
}

fn write_null(e: Encoder&) -> bool {
    guard enc_before_value(e) else { return false; }
    e.out.append("null");
    enc_after_scalar(e);
    return true;
}

fn write_bool(e: Encoder&, b: bool) -> bool {
    guard enc_before_value(e) else { return false; }
    e.out.append(if b { "true" } else { "false" });
    enc_after_scalar(e);
    return true;
}

fn write_int(e: Encoder&, v: i64) -> bool {
    guard enc_before_value(e) else { return false; }
    append_i64_fast(e.out, v);
    enc_after_scalar(e);
    return true;
}

fn write_uint(e: Encoder&, v: u64) -> bool {
    guard enc_before_value(e) else { return false; }
    append_u64_fast(e.out, v);
    enc_after_scalar(e);
    return true;
}

fn write_float(e: Encoder&, v: f64) -> bool {
    guard enc_before_value(e) else { return false; }
    append_float(e.out, v);
    enc_after_scalar(e);
    return true;
}

// Fast trusted ASCII object key writer (skips UTF-8/escape scan for compile-time struct field names).
fn write_key_plain(e: Encoder&, key: const u8[:]) -> bool {
    guard e.err.ok else { return false; }
    let st = state_cur(e.st);
    if st == ST_OBJ_NEXT {
        e.out.push(',');
        if e.opts.multiline || e.opts.indent.len > 0 {
            enc_newline(e);
        } else if e.opts.space_after_comma {
            e.out.push(' ');
        }
    } else if st == ST_OBJ_FIRST {
        enc_newline(e);
    } else {
        enc_fail(e, "write_key_plain called outside object key position");
        return false;
    }
    e.out.push('"');
    e.out.append(key);
    e.out.push('"');
    state_set(e.st, ST_OBJ_VAL);
    return true;
}

// Writes either an object member name (when in ST_OBJ_FIRST/ST_OBJ_NEXT) or a string value.
fn write_string(e: Encoder&, s: const u8[:]) -> bool {
    guard e.err.ok else { return false; }
    let kind = classify_out_string(s, e.opts.escape_for_html, e.opts.escape_for_js, !e.opts.allow_invalid_utf8);
    if kind == 2 {
        enc_fail(e, "invalid UTF-8 in string");
        return false;
    }
    let st = state_cur(e.st);
    if st == ST_OBJ_FIRST || st == ST_OBJ_NEXT {
        if st == ST_OBJ_NEXT {
            e.out.push(',');
            if e.opts.multiline || e.opts.indent.len > 0 {
                enc_newline(e);
            } else if e.opts.space_after_comma {
                e.out.push(' ');
            }
        } else {
            enc_newline(e);
        }
        if kind == 0 {
            e.out.push('"');
            e.out.append(s);
            e.out.push('"');
        } else {
            append_quoted_escaped(e.out, s, e.opts.escape_for_html, e.opts.escape_for_js);
        }
        state_set(e.st, ST_OBJ_VAL);
        return true;
    }
    guard enc_before_value(e) else { return false; }
    if kind == 0 {
        e.out.push('"');
        e.out.append(s);
        e.out.push('"');
    } else {
        append_quoted_escaped(e.out, s, e.opts.escape_for_html, e.opts.escape_for_js);
    }
    enc_after_scalar(e);
    return true;
}

// Write any jsontext.Token.
fn write_token(e: Encoder&, tok: Token) -> bool {
    match tok {
        Null => write_null(e),
        Bool b => write_bool(e, b.v),
        Int i => write_int(e, i.v),
        Uint u => write_uint(e, u.v),
        Float f => write_float(e, f.v),
        String s => {
            if !s.escaped { return write_string(e, s.raw); }
            var tmp: u8[>..] = [];
            guard unescape_into(s.raw, tmp, true) else { enc_fail(e, "invalid escaped string"); return false; }
            return write_string(e, tmp);
        },
        BeginObject => write_begin_object(e),
        EndObject => write_end_object(e),
        BeginArray => write_begin_array(e),
        EndArray => write_end_array(e),
    }
}

// Validate and stream-copy a raw JSON value into the encoder (reformatting according to e.opts).
fn write_value(e: Encoder&, raw: const u8[:]) -> bool {
    guard e.err.ok else { return false; }
    var cls: u8[>..] = [];
    if raw.len >= 128 {
        cls.resize(raw.len, 0);
        scan_build(raw, cls);
    }
    var dec = Decoder { src: raw, cls: cls, opts: e.opts, st: StateMachine { max_depth: e.opts.max_depth, .. }, .. };
    loop {
        let tok, ok = read_token(dec);
        guard ok else {
            e.err = dec.err;
            return false;
        }
        guard write_token(e, tok) else { return false; }
        if state_depth(dec.st) == 0 { break; }
    }
    guard finish(dec) else {
        e.err = dec.err;
        return false;
    }
    return true;
}
