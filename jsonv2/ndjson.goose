// NDJSON (newline-delimited JSON) batch unmarshaling using Goose `simd for` newline scanning.
// Phase 1: Stack-chunked `simd for` finds all non-empty record spans with zero heap temporaries.
// Phase 2: Decodes each record directly into `out[i]` via `jsonv2::unmarshal`.
namespace jsonv2;

import std;
import jsontext.scan;
import .options;
import .error;
import .unmarshal;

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
                let s = jsontext::skip_ws(src[..line_end], "", line_start);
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
                let s = jsontext::skip_ws(src[..line_end], "", line_start);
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
        let s = jsontext::skip_ws(src[..line_end], "", line_start);
        if s < line_end {
            starts.push(s);
            ends.push(line_end);
        }
    }
}

// Unmarshal newline-delimited JSON records directly into `out`.
fn unmarshal_lines<T>(src: const u8[:], out: T[>..]&, opts: Options = Options { .. }) -> Error {
    var starts: i64[>..] = [];
    var ends:   i64[>..] = [];
    split_ndjson_lines(src, starts, ends);
    let count = starts.len;
    out.clear();
    if count == 0 { return no_error(); }
    out.resize(count, default_value<T>());
    for i in count {
        let err = unmarshal(src[starts[i]..ends[i]], out[i], opts);
        if !is_ok(err) { return err; }
    }
    return no_error();
}
