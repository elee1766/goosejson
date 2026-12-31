// Lazy L1-block 64-byte SIMD + SWAR bitmask structural scanner for jsontext.
// Computes 64-bit structural/quote/backslash/whitespace/control/non-ASCII bitmasks per 64-byte
// block in L1 cache without allocating a full-document tape or cls buffer.
//
// `classify_block64` is isolated as a single function so future Goose SIMD movemask/shuffle
// primitives can replace its body without changing any downstream parser or validator logic.
namespace jsontext;

import std;
import .scan;

const PACK8:     u64 = 0x0102040810204080;
const EVEN_BITS: u64 = 0x5555555555555555;
const LO_BIT0:   u64 = 0x0101010101010101;
const LO_BIT1:   u64 = 0x0202020202020202;
const LO_BIT2:   u64 = 0x0404040404040404;
const LO_BIT3:   u64 = 0x0808080808080808;
const LO_BIT4:   u64 = 0x1010101010101010;
const LO_BIT5:   u64 = 0x2020202020202020;

// Container-skipper grammar states (0..7)
const MS_OBJ_FIRST: u8 = 0; // after '{': expects '"' or '}'
const MS_OBJ_KEY:   u8 = 1; // after ',' in obj: expects '"'
const MS_OBJ_COLON: u8 = 2; // after key string: expects ':'
const MS_OBJ_VAL:   u8 = 3; // after ':': expects value
const MS_OBJ_AFTER: u8 = 4; // after obj value: expects ',' or '}'
const MS_ARR_FIRST: u8 = 5; // after '[': expects value or ']'
const MS_ARR_VAL:   u8 = 6; // after ',' in arr: expects value
const MS_ARR_AFTER: u8 = 7; // after arr value: expects ',' or ']'

// Action codes in NEXT_ST (>= 8)
const MA_PUSH_OBJ_O: u8 = 8;  // push object; parent resumes at MS_OBJ_AFTER
const MA_PUSH_OBJ_A: u8 = 9;  // push object; parent resumes at MS_ARR_AFTER
const MA_PUSH_ARR_O: u8 = 10; // push array; parent resumes at MS_OBJ_AFTER
const MA_PUSH_ARR_A: u8 = 11; // push array; parent resumes at MS_ARR_AFTER
const MA_POP:        u8 = 12; // close container ('}' or ']')
const MA_SCALAR_O:   u8 = 13; // validate scalar; next state = MS_OBJ_AFTER
const MA_SCALAR_A:   u8 = 14; // validate scalar; next state = MS_ARR_AFTER
const MA_ERR:        u8 = 255;

// Token classes (0..7): 0='"', 1='{', 2='}', 3='[', 4=']', 5=':', 6=',', 7=scalar/other
const CHAR_TOK: u8[128] = [
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, // 0x00..0x0F
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, // 0x10..0x1F
    7, 7, 0, 7, 7, 7, 7, 7, 7, 7, 7, 7, 6, 7, 7, 7, // 0x20..0x2F ('"'=0x22->0, ','=0x2C->6)
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 5, 7, 7, 7, 7, 7, // 0x30..0x3F (':'=0x3A->5)
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, // 0x40..0x4F
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 3, 7, 4, 7, 7, // 0x50..0x5F ('['=0x5B->3, ']'=0x5D->4)
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, // 0x60..0x6F
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 1, 7, 2, 7, 7, // 0x70..0x7F ('{'=0x7B->1, '}'=0x7D->2)
];

// 1-instruction lookup for valid JSON scalar terminators: ws (' ', '\t', '\n', '\r') or structural ({ } [ ] : ,).
const JSON_DELIM: u8[256] = [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 1, 0, 0, // 0x00..0x0F (\t=9, \n=10, \r=13)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x10..0x1F
    1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, // 0x20..0x2F (' '=0x20, ','=0x2C)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, // 0x30..0x3F (':'=0x3A)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x40..0x4F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, // 0x50..0x5F ('['=0x5B, ']'=0x5D)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x60..0x6F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, // 0x70..0x7F ('{'=0x7B, '}'=0x7D)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x80..0x8F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x90..0x9F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xA0..0xAF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xB0..0xBF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xC0..0xCF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xD0..0xDF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xE0..0xEF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xF0..0xFF
];

// Branchless 8x8 transition table indexed by `(st << 3) | tok_class`.
// Columns:     '"'           '{'            '}'     '['            ']'     ':'           ','         scalar
const NEXT_ST: u8[64] = [
    // MS_OBJ_FIRST (0)
    MS_OBJ_COLON, MA_ERR, MA_POP, MA_ERR, MA_ERR, MA_ERR, MA_ERR, MA_ERR,
    // MS_OBJ_KEY (1)
    MS_OBJ_COLON, MA_ERR, MA_ERR, MA_ERR, MA_ERR, MA_ERR, MA_ERR, MA_ERR,
    // MS_OBJ_COLON (2)
    MA_ERR, MA_ERR, MA_ERR, MA_ERR, MA_ERR, MS_OBJ_VAL, MA_ERR, MA_ERR,
    // MS_OBJ_VAL (3)
    MS_OBJ_AFTER, MA_PUSH_OBJ_O, MA_ERR, MA_PUSH_ARR_O, MA_ERR, MA_ERR, MA_ERR, MA_SCALAR_O,
    // MS_OBJ_AFTER (4)
    MA_ERR, MA_ERR, MA_POP, MA_ERR, MA_ERR, MA_ERR, MS_OBJ_KEY, MA_ERR,
    // MS_ARR_FIRST (5)
    MS_ARR_AFTER, MA_PUSH_OBJ_A, MA_ERR, MA_PUSH_ARR_A, MA_POP, MA_ERR, MA_ERR, MA_SCALAR_A,
    // MS_ARR_VAL (6)
    MS_ARR_AFTER, MA_PUSH_OBJ_A, MA_ERR, MA_PUSH_ARR_A, MA_ERR, MA_ERR, MA_ERR, MA_SCALAR_A,
    // MS_ARR_AFTER (7)
    MA_ERR, MA_ERR, MA_ERR, MA_ERR, MA_POP, MA_ERR, MS_ARR_VAL, MA_ERR,
];

struct BlockMasks {
    quote:      u64 = 0, // '"'
    backslash:  u64 = 0, // '\'
    structural: u64 = 0, // '{' '}' '[' ']' ':' ','
    whitespace: u64 = 0, // ' ' '\t' '\n' '\r'
    ctrl:       u64 = 0, // < 0x20
    non_ascii:  u64 = 0, // >= 0x80
}

// Pack 8 0/1 byte flags (bit 0 of each byte) into an 8-bit bitmask (bit i = byte i).
inline fn pack8_lo(m: u64) -> u64 {
    (m * PACK8) >> 56
}

// Pack one bit-lane `shift` (0..5) across 8 u64 words (64 bytes of flags) into a u64 bitmask.
inline fn pack64_lane(
    w0:    u64,
    w1:    u64,
    w2:    u64,
    w3:    u64,
    w4:    u64,
    w5:    u64,
    w6:    u64,
    w7:    u64,
    shift: i64,
) -> u64 {
    pack8_lo((w0 >> shift) & LO_BIT0)
        | (pack8_lo((w1 >> shift) & LO_BIT0) << 8)
        | (pack8_lo((w2 >> shift) & LO_BIT0) << 16)
        | (pack8_lo((w3 >> shift) & LO_BIT0) << 24)
        | (pack8_lo((w4 >> shift) & LO_BIT0) << 32)
        | (pack8_lo((w5 >> shift) & LO_BIT0) << 40)
        | (pack8_lo((w6 >> shift) & LO_BIT0) << 48)
        | (pack8_lo((w7 >> shift) & LO_BIT0) << 56)
}

// Bounds-check-free u64 load from a fixed u8[64] array at a constant 8-byte offset `at`.
inline fn flags64_u64le(f: u8[64]&, at: i64) -> u64 {
    f[at]
        | ((f[at + 1] as u64) << 8)
        | ((f[at + 2] as u64) << 16)
        | ((f[at + 3] as u64) << 24)
        | ((f[at + 4] as u64) << 32)
        | ((f[at + 5] as u64) << 40)
        | ((f[at + 6] as u64) << 48)
        | ((f[at + 7] as u64) << 56)
}

// Classify a 64-byte block into 6 parallel 64-bit masks using `simd for` + SWAR bit-packing.
// Rare lanes (backslash, whitespace, control, non-ASCII) are gated on a single OR of all 8 words.
// Single swap point for future Goose SIMD movemask / byte-shuffle primitives.
inline fn classify_block64(chunk: const u8[:]) -> BlockMasks {
    var flags: u8[64] = [0; 64];
    simd for i in 64 {
        let c = chunk[i];
        let lo = c | 0x20;
        var m: u8 = 0;
        if c == '"' { m |= 1; }
        if c == '\\' { m |= 2; }
        if lo == '{' || lo == '}' || c == ':' || c == ',' { m |= 4; }
        if c == ' ' || c == '\t' || c == '\n' || c == '\r' { m |= 8; }
        if c < 0x20 { m |= 16; }
        if c >= 0x80 { m |= 32; }
        flags[i] = m;
    }
    let w0 = flags64_u64le(flags, 0);
    let w1 = flags64_u64le(flags, 8);
    let w2 = flags64_u64le(flags, 16);
    let w3 = flags64_u64le(flags, 24);
    let w4 = flags64_u64le(flags, 32);
    let w5 = flags64_u64le(flags, 40);
    let w6 = flags64_u64le(flags, 48);
    let w7 = flags64_u64le(flags, 56);
    let any = w0 | w1 | w2 | w3 | w4 | w5 | w6 | w7;

    var out = BlockMasks {
        quote:      if (any & LO_BIT0) != 0 { pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 0) } else { 0 },
        structural: if (any & LO_BIT2) != 0 { pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 2) } else { 0 },
        ..
    };
    if (any & LO_BIT1) != 0 { out.backslash = pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 1); }
    if (any & LO_BIT3) != 0 { out.whitespace = pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 3); }
    if (any & LO_BIT4) != 0 { out.ctrl = pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 4); }
    if (any & LO_BIT5) != 0 { out.non_ascii = pack64_lane(w0, w1, w2, w3, w4, w5, w6, w7, 5); }
    return out;
}

// Cold tail-block helper (< 64 bytes remaining at end of input); fills caller-free tail and classifies it.
fn fill_and_classify_tail64(src: const u8[:], blk: i64, rem: i64, tail: u8[64]&) -> BlockMasks {
    for i in rem { tail[i] = src[blk + i]; }
    for i in rem..64 { tail[i] = ' '; }
    return classify_block64(tail);
}

// Compute mask of ALL escaped bytes (both interior escaped backslashes and escaped non-backslashes),
// updating `prev_escaped` (0 or 1) for the next 64-byte block.
inline fn find_escaped(bs: u64, prev_escaped: u64&) -> u64 {
    if bs == 0 {
        let e = prev_escaped;
        prev_escaped = 0;
        return e;
    }
    let prev = prev_escaped;
    let b = bs & ~prev;
    let starts = b & ~(b << 1);
    let even_starts = starts & EVEN_BITS;
    let odd_starts = starts & ~EVEN_BITS;
    let even_carries = b + even_starts;
    let odd_carries = b + odd_starts;
    prev_escaped = if odd_carries < b { 1 } else { 0 };
    let even_escaped = (even_carries ^ b) & ~EVEN_BITS;
    let odd_escaped = (odd_carries ^ b) & EVEN_BITS;
    return even_escaped | odd_escaped | prev;
}

// Inclusive prefix XOR (portable 6-shift replacement for PCLMULQDQ carry-less multiply by ~0).
inline fn prefix_xor(m: u64) -> u64 {
    var x = m;
    x ^= x << 1;
    x ^= x << 2;
    x ^= x << 4;
    x ^= x << 8;
    x ^= x << 16;
    x ^= x << 32;
    return x;
}

// Validate every active backslash escape sequence in `active_bs` (relative to `blk`).
// Uses `skip_bs_until` to avoid re-validating the `\uDCxx` half of a surrogate pair.
fn validate_block_escapes(
    src:           const u8[:],
    blk:           i64,
    active_bs:     u64,
    check_utf8:    bool,
    skip_bs_until: i64&,
) -> bool {
    var m = active_bs;
    while m != 0 {
        let p = blk + ctz(m);
        m &= m - 1;
        if p < skip_bs_until { continue; }
        guard p + 1 < src.len else { return false; }
        let esc = src[p + 1];
        if esc == '"' || esc == '\\' || esc == '/' || esc == 'b' || esc == 'f' || esc == 'n' || esc == 'r' || esc == 't' {
            continue;
        }
        guard esc == 'u' && p + 6 <= src.len else { return false; }
        var cp: i64 = 0;
        for k in 4 {
            let d = ascii::hex_value(src[p + 2 + k]);
            guard d >= 0 else { return false; }
            cp = cp * 16 + d;
        }
        if check_utf8 {
            if cp >= 0xD800 && cp < 0xDC00 {
                guard p + 12 <= src.len && src[p + 6] == '\\' && src[p + 7] == 'u' else { return false; }
                var lo: i64 = 0;
                for k in 4 {
                    let d = ascii::hex_value(src[p + 8 + k]);
                    guard d >= 0 else { return false; }
                    lo = lo * 16 + d;
                }
                guard lo >= 0xDC00 && lo < 0xE000 else { return false; }
                skip_bs_until = p + 12;
            } else if cp >= 0xDC00 && cp < 0xE000 {
                return false;
            }
        }
    }
    return true;
}

// Fast BCE-clean validator for a non-string JSON primitive (number / true / false / null) at `p`.
inline fn validate_scalar_at(src: const u8[:], p: i64) -> bool {
    let c = src[p];
    let zero: u8 = '0';
    if c == '-' || (c - zero) <= 9 {
        if p + 17 <= src.len {
            var q = p;
            if c == '-' { q += 1; }
            let win = src[q..q + 16];
            let d0 = win[0] - zero;
            var i: i64 = 0;
            if d0 == 0 {
                i = 1;
                if (win[1] - zero) <= 9 { return false; }
            } else if d0 <= 9 {
                i = 1;
                while i < 15 && (win[i] - zero) <= 9 { i += 1; }
            } else {
                return false;
            }
            if i < 15 && win[i] == '.' {
                i += 1;
                let fs = i;
                while i < 16 && (win[i] - zero) <= 9 { i += 1; }
                if i == fs { return false; }
            }
            if i < 16 && win[i] != 'e' && win[i] != 'E' && (win[i] - zero) > 9 {
                return JSON_DELIM[win[i]] != 0;
            }
        }
        let end = scan_number_end(src, p);
        guard end > p else { return false; }
        return end >= src.len || JSON_DELIM[src[end]] != 0;
    }
    if c == 't' {
        guard p + 4 <= src.len && scan_u32le(src, p) == 0x65757274 else { return false; }
        return p + 4 >= src.len || JSON_DELIM[src[p + 4]] != 0;
    }
    if c == 'f' {
        guard p + 5 <= src.len && scan_u32le(src, p) == 0x736c6166 && src[p + 4] == 'e' else { return false; }
        return p + 5 >= src.len || JSON_DELIM[src[p + 5]] != 0;
    }
    if c == 'n' {
        guard p + 4 <= src.len && scan_u32le(src, p) == 0x6c6c756e else { return false; }
        return p + 4 >= src.len || JSON_DELIM[src[p + 4]] != 0;
    }
    return false;
}

// Validate and skip a complete JSON object or array starting at `src[start]` ('{' or '['),
// using lazy 64-byte SIMD+SWAR bitmask blocks + fused `"key":` / `"key":"val",` token stepping.
// Returns the byte offset just past the closing '}' or ']', or -1 on any RFC 8259 / 7493 error.
fn skip_container_masked(
    src:        const u8[:],
    start:      i64,
    max_depth:  i32,
    cur_depth:  i32,
    check_utf8: bool,
) -> i64 {
    let lim_depth = if max_depth < 128 { max_depth } else { 128 };
    guard start >= 0 && start < src.len else { return -1; }
    guard cur_depth < lim_depth else { return -1; }

    var stack: u8[128] = [0; 128];
    var depth: i32     = 1;
    var st:    u8      = 0;

    let c0 = src[start];
    if c0 == '{' {
        st = MS_OBJ_FIRST;
    } else if c0 == '[' {
        st = MS_ARR_FIRST;
    } else {
        return -1;
    }

    var prev_escaped:   u64    = 0;
    var prev_in_string: u64    = 0;
    var prev_scalar:    u64    = 0;
    var skip_bs_until:  i64    = 0;
    var saw_non_ascii:  bool   = false;
    var tail_buf:       u8[64] = [0; 64];

    var blk: i64 = start + 1;
    let n = src.len;
    while blk < n {
        let rem = n - blk;
        var blk_len:    i64 = 64;
        var valid_mask: u64 = ~0;
        var bm = BlockMasks { .. };
        let is_full = rem >= 64;
        if is_full {
            bm = classify_block64(src[blk..blk + 64]);
        } else {
            blk_len = rem;
            bm = fill_and_classify_tail64(src, blk, rem, tail_buf);
            valid_mask = ((1 as u64) << rem) - 1;
        }
        let cur_blk = if is_full { src[blk..blk + 64] } else { tail_buf };

        let escaped = find_escaped(bm.backslash, prev_escaped);
        let quotes = bm.quote & ~escaped;
        let str_mask = prefix_xor(quotes) ^ prev_in_string;
        prev_in_string = ((str_mask as! i64) >> 63) as! u64;

        let real_struct = bm.structural & ~str_mask & valid_mask;
        let real_ws = bm.whitespace & ~str_mask & valid_mask;
        let open_quotes = quotes & str_mask & valid_mask;
        let in_str_body = str_mask & ~quotes & valid_mask;
        let scalars = ~(real_struct | real_ws | str_mask | quotes) & valid_mask;
        let scalar_starts = scalars & ~((scalars << 1) | prev_scalar);
        prev_scalar = scalars >> 63;

        var tokens = real_struct | open_quotes | scalar_starts;
        var end_bit: i64 = -1;

        while tokens != 0 {
            let bit = ctz(tokens) & 63;
            tokens &= tokens - 1;
            let ch = cur_blk[bit];
            guard ch < 128 else { return -1; }
            let ns = NEXT_ST[((st as i64) << 3) | CHAR_TOK[ch]];
            if ns < 8 {
                st = ns;
                // Fused `"key":` fast-forward (taken ~99.99% of the time; skips 1 serial NEXT_ST load).
                if st == MS_OBJ_COLON && tokens != 0 {
                    let b2 = ctz(tokens) & 63;
                    if cur_blk[b2] == ':' {
                        tokens &= tokens - 1;
                        st = MS_OBJ_VAL;
                    }
                }
                continue;
            }
            if ns == MA_SCALAR_O || ns == MA_SCALAR_A {
                guard validate_scalar_at(src, blk + bit) else { return -1; }
                st = if ns == MA_SCALAR_O { MS_OBJ_AFTER } else { MS_ARR_AFTER };
            } else if ns == MA_POP {
                depth -= 1;
                if depth == 0 { end_bit = bit; break; }
                st = stack[depth];
            } else if ns == MA_PUSH_OBJ_O || ns == MA_PUSH_OBJ_A {
                guard cur_depth + depth < lim_depth else { return -1; }
                stack[depth] = if ns == MA_PUSH_OBJ_O { MS_OBJ_AFTER } else { MS_ARR_AFTER };
                depth += 1;
                st = MS_OBJ_FIRST;
            } else if ns == MA_PUSH_ARR_O || ns == MA_PUSH_ARR_A {
                guard cur_depth + depth < lim_depth else { return -1; }
                stack[depth] = if ns == MA_PUSH_ARR_O { MS_OBJ_AFTER } else { MS_ARR_AFTER };
                depth += 1;
                st = MS_ARR_FIRST;
            } else {
                return -1;
            }
        }

        // Mask block-level error checks to bytes belonging to this container (up to end_bit if closed).
        let check_mask: u64 = if end_bit >= 0 {
            if end_bit == 63 { valid_mask } else { (((1 as u64) << (end_bit + 1)) - 1) & valid_mask }
        } else {
            valid_mask
        };

        if bm.ctrl != 0 {
            guard (bm.ctrl & in_str_body & check_mask) == 0 else { return -1; }
            guard (bm.ctrl & ~str_mask & ~real_ws & check_mask) == 0 else { return -1; }
        }
        if bm.non_ascii != 0 {
            guard (bm.non_ascii & ~str_mask & check_mask) == 0 else { return -1; }
            if check_utf8 && (bm.non_ascii & in_str_body & check_mask) != 0 {
                saw_non_ascii = true;
            }
        }
        if bm.backslash != 0 {
            let active_bs = bm.backslash & ~escaped & in_str_body & check_mask;
            if active_bs != 0 {
                guard validate_block_escapes(src, blk, active_bs, check_utf8, skip_bs_until) else { return -1; }
            }
        }

        if end_bit >= 0 {
            let end_pos = blk + end_bit + 1;
            if saw_non_ascii && !valid_utf8(src[start..end_pos]) {
                return -1;
            }
            return end_pos;
        }
        blk += blk_len;
    }

    return -1;
}

// Fast inline skipper for tiny flat compact integer arrays (e.g. [0,-1,3] or []) without 64-byte SIMD setup.
// Returns new pos after ']' on hit, or -1 to fall back to `skip_container_masked`.
inline fn try_skip_small_int_array(src: const u8[:], start: i64) -> i64 {
    if start >= 0 && start + 2 <= src.len {
        var p = start + 1;
        if src[p] == ']' { return p + 1; }
        let zero: u8 = '0';
        var lim = start + 32;
        if lim > src.len { lim = src.len; }
        while p < lim {
            if src[p] == '-' {
                p += 1;
                if p >= lim { return -1; }
            }
            let d0 = src[p] - zero;
            if d0 == 0 {
                p += 1;
                if p < lim && (src[p] - zero) <= 9 { return -1; }
            } else if d0 <= 9 {
                p += 1;
                while p < lim && (src[p] - zero) <= 9 { p += 1; }
            } else {
                return -1;
            }
            if p >= lim { return -1; }
            let sep = src[p];
            if sep == ',' { p += 1; continue; }
            if sep == ']' { return p + 1; }
            return -1;
        }
    }
    return -1;
}

// Validate and skip any single JSON value starting at `pos_in` (returns byte offset just past value, or -1).
// Inline fast path handles scalars and tiny int arrays directly; delegates containers to `skip_container_masked`.
inline fn skip_value_src(src: const u8[:], pos_in: i64, max_depth: i32, cur_depth: i32, check_utf8: bool) -> i64 {
    var p = pos_in;
    if p >= 0 && p < src.len && src[p] <= ' ' { p = skip_ws_src(src, p); }
    guard p >= 0 && p < src.len else { return -1; }
    let c = src[p];
    if c == '"' {
        let start = p + 1;
        let slen = scan_string_len_fast(src, start, check_utf8);
        if slen >= 0 { return start + slen + 1; }
        let end, _ = scan_string_end_src_slow(src, start, check_utf8);
        guard end >= 0 else { return -1; }
        return end + 1;
    }
    if c == '-' || (c >= '0' && c <= '9') {
        let nend = scan_number_end(src, p);
        guard nend > p else { return -1; }
        return nend;
    }
    if c == '[' {
        let fast_end = try_skip_small_int_array(src, p);
        if fast_end >= 0 {
            let lim_depth = if max_depth < 128 { max_depth } else { 128 };
            if cur_depth < lim_depth { return fast_end; }
            return -1;
        }
        return skip_container_masked(src, p, max_depth, cur_depth, check_utf8);
    }
    if c == '{' {
        return skip_container_masked(src, p, max_depth, cur_depth, check_utf8);
    }
    if c == 't' {
        guard p + 4 <= src.len && scan_u32le(src, p) == 0x65757274 else { return -1; }
        return p + 4;
    }
    if c == 'f' {
        guard p + 5 <= src.len && scan_u32le(src, p) == 0x736c6166 && src[p + 4] == 'e' else { return -1; }
        return p + 5;
    }
    if c == 'n' {
        guard p + 4 <= src.len && scan_u32le(src, p) == 0x6c6c756e else { return -1; }
        return p + 4;
    }
    return -1;
}

// Fast zero-allocation RFC 8259 / 7493 JSON document validator powered by `skip_value_src`.
fn is_valid_fast(src: const u8[:], max_depth: i32, check_utf8: bool) -> bool {
    let end = skip_value_src(src, 0, max_depth, 0, check_utf8);
    guard end >= 0 else { return false; }
    let tail = skip_ws_src(src, end);
    return tail == src.len;
}
