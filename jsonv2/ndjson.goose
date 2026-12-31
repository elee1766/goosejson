// NDJSON (newline-delimited JSON) batch unmarshaling using Goose `simd for` + `par for` + `chunk_at`.
// - `split_ndjson_lines` / `split_ndjson_lines_par`: line span splitters (`simd for` + `par for` + `chunk_at`).
// - `unmarshal_lines`: sequential NDJSON unmarshaler.
// - `unmarshal_lines_par`: 2-pass zero-allocation-index multi-core NDJSON unmarshaler using
//   `out.chunk_at(offsets, c)` so each core scans and decodes its contiguous slice directly in L1 cache.
namespace jsonv2;

import std;
import jsontext.scan;
import .options;
import .error;
import .unmarshal;

// Count non-empty lines in `src[lo..hi]` (must start/end on line boundaries) using stack-chunked `simd for`.
fn count_ndjson_lines_range(src: const u8[:], lo: i64, hi: i64) -> i64 {
    var count:      i64     = 0;
    var flags:      u8[256] = [0; 256];
    var line_start: i64     = lo;
    var off:        i64     = lo;
    while off < hi {
        let rem = hi - off;
        let n = if rem > 256 { 256 } else { rem };
        let chunk = src[off..off + n];
        simd for i in n {
            flags[i] = if chunk[i] == '\n' { 1 } else { 0 };
        }
        var j: i64 = 0;
        let lim = n - 8;
        while j <= lim {
            var w = jsontext::scan_u64le(flags, j);
            while w != 0 {
                let nl = off + j + (ctz(w) >> 3);
                var line_end = nl;
                if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
                let s = jsontext::skip_ws_src(src[..line_end], line_start);
                if s < line_end { count += 1; }
                line_start = nl + 1;
                w &= w - 1;
            }
            j += 8;
        }
        while j < n {
            if flags[j] != 0 {
                let nl = off + j;
                var line_end = nl;
                if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
                let s = jsontext::skip_ws_src(src[..line_end], line_start);
                if s < line_end { count += 1; }
                line_start = nl + 1;
            }
            j += 1;
        }
        off += n;
    }
    if line_start < hi {
        var line_end = hi;
        if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
        let s = jsontext::skip_ws_src(src[..line_end], line_start);
        if s < line_end { count += 1; }
    }
    return count;
}

// Fill non-empty line (start, end) spans for `src[lo..hi]` into pre-partitioned slices `rs` / `re`.
fn fill_ndjson_lines_range(src: const u8[:], lo: i64, hi: i64, rs: distinct i64[:], re: distinct i64[:]) {
    var k:          i64     = 0;
    var flags:      u8[256] = [0; 256];
    var line_start: i64     = lo;
    var off:        i64     = lo;
    while off < hi {
        let rem = hi - off;
        let n = if rem > 256 { 256 } else { rem };
        let chunk = src[off..off + n];
        simd for i in n {
            flags[i] = if chunk[i] == '\n' { 1 } else { 0 };
        }
        var j: i64 = 0;
        let lim = n - 8;
        while j <= lim {
            var w = jsontext::scan_u64le(flags, j);
            while w != 0 {
                let nl = off + j + (ctz(w) >> 3);
                var line_end = nl;
                if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
                let s = jsontext::skip_ws_src(src[..line_end], line_start);
                if s < line_end && k < rs.len {
                    rs[k] = s;
                    re[k] = line_end;
                    k += 1;
                }
                line_start = nl + 1;
                w &= w - 1;
            }
            j += 8;
        }
        while j < n {
            if flags[j] != 0 {
                let nl = off + j;
                var line_end = nl;
                if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
                let s = jsontext::skip_ws_src(src[..line_end], line_start);
                if s < line_end && k < rs.len {
                    rs[k] = s;
                    re[k] = line_end;
                    k += 1;
                }
                line_start = nl + 1;
            }
            j += 1;
        }
        off += n;
    }
    if line_start < hi {
        var line_end = hi;
        if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
        let s = jsontext::skip_ws_src(src[..line_end], line_start);
        if s < line_end && k < rs.len {
            rs[k] = s;
            re[k] = line_end;
        }
    }
}

// Decode all non-empty lines in `src[lo..hi]` directly into partitioned slice `dst`.
// Reuses one `Decoder` + `Error` across the entire chunk and streams directly across `src[..hi]`
// so the fast 16/24-byte SWAR windows stay active on every line (zero Pass-2 newline scan).
// Returns -1 on success, or the byte offset of the first failing line.
fn decode_ndjson_chunk<T>(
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
    var k: i64 = 0;
    while pos < hi {
        if view[pos] <= ' ' {
            pos = jsontext::skip_ws_src(view, pos);
            if pos >= hi { break; }
        }
        guard k < dst.len else { return pos; }
        if reused { dst[k] = init; }
        dec.pos = pos;
        dec.depth = 0;
        guard unmarshal_json_from(view, dec, dst[k], opts_mut, err) else { return pos; }
        var end = dec.pos;
        if end < hi && view[end] == '\n' {
            pos = end + 1;
        } else {
            while end < hi && (view[end] == ' ' || view[end] == '\t' || view[end] == '\r') { end += 1; }
            guard end == hi || view[end] == '\n' else { return pos; }
            pos = if end < hi { end + 1 } else { hi };
        }
        k += 1;
    }
    guard k == dst.len else { return lo; }
    return -1;
}

// Collect (start, end) byte spans of non-empty NDJSON lines using stack-chunked `simd for`.
fn split_ndjson_lines(src: const u8[:], starts: i64[>..]&, ends: i64[>..]&) {
    starts.clear();
    ends.clear();
    var flags:      u8[256] = [0; 256];
    var line_start: i64     = 0;
    var off:        i64     = 0;
    while off < src.len {
        let rem = src.len - off;
        let n = if rem > 256 { 256 } else { rem };
        let chunk = src[off..off + n];
        simd for i in n {
            flags[i] = if chunk[i] == '\n' { 1 } else { 0 };
        }
        var j: i64 = 0;
        let lim = n - 8;
        while j <= lim {
            var w = jsontext::scan_u64le(flags, j);
            while w != 0 {
                let nl = off + j + (ctz(w) >> 3);
                var line_end = nl;
                if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
                let s = jsontext::skip_ws_src(src[..line_end], line_start);
                if s < line_end {
                    starts.push(s);
                    ends.push(line_end);
                }
                line_start = nl + 1;
                w &= w - 1;
            }
            j += 8;
        }
        while j < n {
            if flags[j] != 0 {
                let nl = off + j;
                var line_end = nl;
                if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
                let s = jsontext::skip_ws_src(src[..line_end], line_start);
                if s < line_end {
                    starts.push(s);
                    ends.push(line_end);
                }
                line_start = nl + 1;
            }
            j += 1;
        }
        off += n;
    }
    if line_start < src.len {
        var line_end = src.len;
        if line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1; }
        let s = jsontext::skip_ws_src(src[..line_end], line_start);
        if s < line_end {
            starts.push(s);
            ends.push(line_end);
        }
    }
}

// Parallel multi-core NDJSON line splitter (`par for` + `chunk_at` + `simd for`).
fn split_ndjson_lines_par(src: const u8[:], starts: distinct i64[>..]&, ends: distinct i64[>..]&) {
    if src.len < 65536 {
        split_ndjson_lines(src, starts, ends);
        return;
    }
    const NCHUNKS: i64 = 64;
    var bounds: i64[65] = [0; 65];
    bounds[0] = 0;
    for c in 1..NCHUNKS {
        var p = (src.len * c) / NCHUNKS;
        if p < bounds[c - 1] { p = bounds[c - 1]; }
        while p < src.len && src[p] != '\n' { p += 1; }
        if p < src.len { p += 1; }
        bounds[c] = p;
    }
    bounds[NCHUNKS] = src.len;

    var counts: i64[64] = [0; 64];
    par for c in NCHUNKS {
        let lo = bounds[c];
        let hi = bounds[c + 1];
        counts[c] = if lo < hi { count_ndjson_lines_range(src, lo, hi) } else { 0 };
    }

    var offsets: i64[65] = [0; 65];
    for c in NCHUNKS { offsets[c + 1] = offsets[c] + counts[c]; }
    let total = offsets[NCHUNKS];
    starts.clear();
    ends.clear();
    if total == 0 { return; }

    starts.resize(total, 0);
    ends.resize(total, 0);
    par for c in NCHUNKS {
        let lo = bounds[c];
        let hi = bounds[c + 1];
        if lo < hi && counts[c] > 0 {
            let rs = starts.chunk_at(offsets, c);
            let re = ends.chunk_at(offsets, c);
            fill_ndjson_lines_range(src, lo, hi, rs, re);
        }
    }
}

// Unmarshal newline-delimited JSON records directly into `out` (single-pass, zero index arrays).
fn unmarshal_lines<T>(src: const u8[:], out: T[>..]&, opts: Options = Options { .. }) -> Error {
    out.clear();
    let n = src.len;
    if n == 0 { return no_error(); }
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
    let init = default_value<T>();
    var pos: i64 = 0;
    while pos < n {
        if src[pos] <= ' ' {
            pos = jsontext::skip_ws_src(src, pos);
            if pos >= n { break; }
        }
        let elem .= out.push(init);
        dec.pos = pos;
        dec.depth = 0;
        let ok = unmarshal_json_from(src, dec, elem, opts_mut, err);
        var end = dec.pos;
        var trailing_ok = false;
        if ok {
            if end < n && src[end] == '\n' {
                pos = end + 1;
                trailing_ok = true;
            } else {
                while end < n && (src[end] == ' ' || src[end] == '\t' || src[end] == '\r') { end += 1; }
                if end == n || src[end] == '\n' {
                    pos = if end < n { end + 1 } else { n };
                    trailing_ok = true;
                }
            }
        }
        if !trailing_ok {
            var le = pos;
            while le < n && src[le] != '\n' { le += 1; }
            if le > pos && src[le - 1] == '\r' { le -= 1; }
            var dummy = init;
            return unmarshal(src[pos..le], dummy, opts);
        }
    }
    return no_error();
}

// Parallel multi-core NDJSON unmarshal using Goose `par for` + `chunk_at` + `simd for`.
// Zero intermediate line-index arrays for inputs >= 64 KiB: each core counts its newline-snapped
// chunk in Pass 1, then scans and decodes directly into `out.chunk_at(offsets, c)` in Pass 2.
fn unmarshal_lines_par<T>(src: const u8[:], out: distinct T[>..]&, opts: Options = Options { .. }) -> Error {
    if src.len < 65536 {
        var starts: i64[>..] = [];
        var ends:   i64[>..] = [];
        split_ndjson_lines(src, starts, ends);
        let count = starts.len;
        if count == 0 { out.clear(); return no_error(); }
        let init = default_value<T>();
        if count < 64 {
            out.clear();
            out.resize(count, init);
            for i in count {
                let err = unmarshal(src[starts[i]..ends[i]], out[i], opts);
                if !is_ok(err) { return err; }
            }
            return no_error();
        }
        let reused = out.len >= count;
        out.resize(count, init);
        var errs: u8[>..] = [];
        errs.resize(count, 0);
        par for i in count {
            if reused { out[i] = init; }
            let err = unmarshal(src[starts[i]..ends[i]], out[i], opts);
            if !is_ok(err) { errs[i] = 1; }
        }
        for i in count {
            if errs[i] != 0 {
                out[i] = init;
                return unmarshal(src[starts[i]..ends[i]], out[i], opts);
            }
        }
        return no_error();
    }

    const NCHUNKS: i64 = 64;
    var bounds: i64[65] = [0; 65];
    bounds[0] = 0;
    for c in 1..NCHUNKS {
        var p = (src.len * c) / NCHUNKS;
        if p < bounds[c - 1] { p = bounds[c - 1]; }
        while p < src.len && src[p] != '\n' { p += 1; }
        if p < src.len { p += 1; }
        bounds[c] = p;
    }
    bounds[NCHUNKS] = src.len;

    // Pass 1: count non-empty lines per chunk in parallel
    var counts: i64[64] = [0; 64];
    par for c in NCHUNKS {
        let lo = bounds[c];
        let hi = bounds[c + 1];
        counts[c] = if lo < hi { count_ndjson_lines_range(src, lo, hi) } else { 0 };
    }

    var offsets: i64[65] = [0; 65];
    for c in NCHUNKS { offsets[c + 1] = offsets[c] + counts[c]; }
    let total = offsets[NCHUNKS];
    if total == 0 {
        out.clear();
        return no_error();
    }

    let init = default_value<T>();
    let reused = out.len >= total;
    out.resize(total, init);

    // Pass 2: each chunk scans and decodes directly into its own disjoint `out.chunk_at(offsets, c)`
    var fail_pos: i64[64] = [-1; 64];
    par for c in NCHUNKS {
        let lo = bounds[c];
        let hi = bounds[c + 1];
        if lo < hi && counts[c] > 0 {
            let dst = out.chunk_at(offsets, c);
            fail_pos[c] = decode_ndjson_chunk(src, lo, hi, dst, init, reused, opts);
        }
    }

    // Re-parse the first failing line (if any) to return a full Error with exact RFC 6901 pointer
    for c in NCHUNKS {
        let fp = fail_pos[c];
        if fp >= 0 {
            var le = fp;
            while le < bounds[c + 1] && src[le] != '\n' { le += 1; }
            if le > fp && src[le - 1] == '\r' { le -= 1; }
            var dummy = init;
            return unmarshal(src[fp..le], dummy, opts);
        }
    }
    return no_error();
}
