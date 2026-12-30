// Compact container state machine + on-demand RFC 6901 JSON Pointer recovery for jsontext.
// Hot-path state is just `cur_state: u8` + `frames: u8[..128]` (zero pointer/path overhead on valid JSON);
// RFC 6901 pointers are reconstructed from `src[..err_pos]` only when an error or `stack_pointer` is requested.
namespace jsontext;

import std;
import .scan;

const ST_TOP_BEFORE: u8 = 0;
const ST_TOP_AFTER:  u8 = 1;
const ST_OBJ_FIRST:  u8 = 2;
const ST_OBJ_VAL:    u8 = 3;
const ST_OBJ_NEXT:   u8 = 4;
const ST_ARR_FIRST:  u8 = 5;
const ST_ARR_NEXT:   u8 = 6;

struct StateMachine {
    cur_state: u8        = 0,
    frames:    u8[..128] = [],
    max_depth: i32       = 128,
}

inline fn state_cur(s: StateMachine&) -> u8 { s.cur_state }
inline fn state_set(s: StateMachine&, st: u8) { s.cur_state = st; }
inline fn state_depth(s: StateMachine&) -> i64 { s.frames.len }

inline fn state_push_obj(s: StateMachine&) -> bool {
    let lim = if s.max_depth < 128 { s.max_depth } else { 128 };
    guard s.frames.len < lim else { return false; }
    s.frames.push(s.cur_state);
    s.cur_state = ST_OBJ_FIRST;
    return true;
}

inline fn state_push_arr(s: StateMachine&) -> bool {
    let lim = if s.max_depth < 128 { s.max_depth } else { 128 };
    guard s.frames.len < lim else { return false; }
    s.frames.push(s.cur_state);
    s.cur_state = ST_ARR_FIRST;
    return true;
}

inline fn state_pop(s: StateMachine&) {
    if s.frames.len > 0 {
        let pst = s.frames.pop();
        if pst == ST_TOP_BEFORE { s.cur_state = ST_TOP_AFTER; }
        else if pst == ST_OBJ_VAL { s.cur_state = ST_OBJ_NEXT; }
        else if pst == ST_ARR_FIRST { s.cur_state = ST_ARR_NEXT; }
        else { s.cur_state = pst; }
    }
}

struct PathFrame {
    is_obj:    bool = false,
    key_start: u32  = 0,
    key_len:   u32  = 0,
    index:     i64  = 0,
    expect_v:  bool = false,
}

fn append_pointer_token<B>(dst: B&, tok: const u8[:]) {
    for c in tok {
        if c == '~' {
            const if !same<B, u8[>..]> { guard dst.len + 2 <= dst.cap else { return; } }
            dst.append("~0");
        } else if c == '/' {
            const if !same<B, u8[>..]> { guard dst.len + 2 <= dst.cap else { return; } }
            dst.append("~1");
        } else {
            const if !same<B, u8[>..]> { guard dst.len < dst.cap else { return; } }
            dst.push(c);
        }
    }
}

// Reconstruct RFC 6901 JSON Pointer at byte offset `target_pos` by scanning `src[..target_pos]` once.
// Called ONLY on error or explicit `stack_pointer`, so the happy path pays zero tracking cost.
fn format_pointer_at<B>(src: const u8[:], target_pos: i64, dst: B&) {
    dst.clear();
    let lim = if target_pos > src.len { src.len } else { target_pos };
    var path: PathFrame[..128] = [];
    var pos:  i64              = 0;

    while pos < lim {
        while pos < lim && is_ws(src[pos]) { pos += 1; }
        if pos >= lim { break; }
        let c = src[pos];
        if c == '{' {
            if path.len < 128 { path.push(PathFrame { is_obj: true, .. }); }
            pos += 1;
        } else if c == '[' {
            if path.len < 128 { path.push(PathFrame { is_obj: false, index: 0, .. }); }
            pos += 1;
        } else if c == '}' || c == ']' {
            if path.len > 0 { path.pop(); }
            if path.len > 0 && path[path.len - 1].is_obj {
                path[path.len - 1].expect_v = false;
            }
            pos += 1;
        } else if c == ',' {
            if path.len > 0 {
                let top = path.len - 1;
                if path[top].is_obj {
                    path[top].expect_v = false;
                    path[top].key_len = 0;
                    path[top].key_start = 0;
                } else {
                    path[top].index += 1;
                }
            }
            pos += 1;
        } else if c == ':' {
            if path.len > 0 && path[path.len - 1].is_obj {
                path[path.len - 1].expect_v = true;
            }
            pos += 1;
        } else if c == '"' {
            let start = pos + 1;
            pos = start;
            while pos < lim {
                if src[pos] == '\\' { pos += 2; continue; }
                if src[pos] == '"' { break; }
                pos += 1;
            }
            let end = pos;
            if pos < lim { pos += 1; }
            if path.len > 0 {
                let top = path.len - 1;
                if path[top].is_obj && !path[top].expect_v {
                    path[top].key_start = start as! u32;
                    path[top].key_len = (end - start) as! u32;
                }
            }
        } else {
            // Number / literal token
            while pos < lim && !is_ws(src[pos]) && src[pos] != ',' && src[pos] != '}' && src[pos] != ']' && src[pos] != ':' {
                pos += 1;
            }
        }
    }

    for f in path {
        if f.is_obj {
            if f.key_len == 0 && f.key_start == 0 { continue; }
            const if !same<B, u8[>..]> { guard dst.len < dst.cap else { return; } }
            dst.push('/');
            let end = f.key_start + f.key_len;
            if end <= src.len {
                append_pointer_token(dst, src[f.key_start..end]);
            }
        } else {
            const if !same<B, u8[>..]> { guard dst.len < dst.cap else { return; } }
            dst.push('/');
            var tmp: u8[..24] = "";
            format(tmp, f.index);
            const if !same<B, u8[>..]> { guard dst.len + tmp.len <= dst.cap else { return; } }
            dst.append(tmp);
        }
    }
}
