// Structured Syntax and Semantic errors with byte offset and RFC 6901 JSON Pointer.
namespace jsonv2;

import std;
import jsontext.token;
import jsontext.state;
import jsontext.decode;
import jsontext.encode;

enum ErrorKind {
    Ok,
    Syntax,
    Semantic,
}

struct Error {
    kind:        ErrorKind = ErrorKind.Ok,
    action:      u8[..16]  = "",
    byte_offset: i64       = 0,
    pointer:     u8[..128] = "",
    msg:         u8[..128] = "",
}

inline fn no_error() -> Error {
    Error { .. }
}

inline fn is_ok(e: Error&) -> bool {
    e.kind == ErrorKind.Ok
}

fn from_syntax(action: const u8[:], se: jsontext::SyntaxError&) -> Error {
    if se.ok { return no_error(); }
    var e = Error {
        kind:        ErrorKind.Syntax,
        byte_offset: se.byte_offset,
        ..
    };
    let an = if action.len > e.action.cap { e.action.cap } else { action.len };
    e.action.append(action[..an]);
    let pn = if se.pointer.len > e.pointer.cap { e.pointer.cap } else { se.pointer.len };
    e.pointer.append(se.pointer[..pn]);
    let mn = if se.msg.len > e.msg.cap { e.msg.cap } else { se.msg.len };
    e.msg.append(se.msg[..mn]);
    return e;
}

fn semantic_dec(dec: jsontext::Decoder&, msg: const u8[:]) -> Error {
    if !dec.err.ok {
        return from_syntax("unmarshal", dec.err);
    }
    var e = Error {
        kind:        ErrorKind.Semantic,
        action:      "unmarshal",
        byte_offset: dec.pos,
        ..
    };
    jsontext::format_pointer_at(dec.src, dec.pos, e.pointer);
    let mn = if msg.len > e.msg.cap { e.msg.cap } else { msg.len };
    e.msg.append(msg[..mn]);
    return e;
}

fn semantic_enc(enc: jsontext::Encoder&, msg: const u8[:]) -> Error {
    if !enc.err.ok {
        return from_syntax("marshal", enc.err);
    }
    var e = Error {
        kind:        ErrorKind.Semantic,
        action:      "marshal",
        byte_offset: enc.out.len,
        ..
    };
    let mn = if msg.len > e.msg.cap { e.msg.cap } else { msg.len };
    e.msg.append(msg[..mn]);
    return e;
}

fn set_syntax_err(err: Error&, action: const u8[:], se: jsontext::SyntaxError&) -> bool {
    if se.ok { return true; }
    err.kind = ErrorKind.Syntax;
    err.byte_offset = se.byte_offset;
    err.action.clear();
    let an = if action.len > err.action.cap { err.action.cap } else { action.len };
    err.action.append(action[..an]);
    err.pointer.clear();
    let pn = if se.pointer.len > err.pointer.cap { err.pointer.cap } else { se.pointer.len };
    err.pointer.append(se.pointer[..pn]);
    err.msg.clear();
    let mn = if se.msg.len > err.msg.cap { err.msg.cap } else { se.msg.len };
    err.msg.append(se.msg[..mn]);
    return false;
}

fn set_semantic_dec(err: Error&, dec: jsontext::Decoder&, msg: const u8[:]) -> bool {
    if !dec.err.ok {
        return set_syntax_err(err, "unmarshal", dec.err);
    }
    err.kind = ErrorKind.Semantic;
    err.byte_offset = dec.pos;
    err.action.clear();
    err.action.append("unmarshal");
    jsontext::format_pointer_at(dec.src, dec.pos, err.pointer);
    err.msg.clear();
    let mn = if msg.len > err.msg.cap { err.msg.cap } else { msg.len };
    err.msg.append(msg[..mn]);
    return false;
}

fn set_semantic_enc(err: Error&, enc: jsontext::Encoder&, msg: const u8[:]) -> bool {
    if !enc.err.ok {
        return set_syntax_err(err, "marshal", enc.err);
    }
    err.kind = ErrorKind.Semantic;
    err.byte_offset = enc.out.len;
    err.action.clear();
    err.action.append("marshal");
    err.pointer.clear();
    err.msg.clear();
    let mn = if msg.len > err.msg.cap { err.msg.cap } else { msg.len };
    err.msg.append(msg[..mn]);
    return false;
}

fn format_error(e: Error&, out: u8[>..]&) {
    if e.kind == ErrorKind.Ok { return; }
    out.append("jsonv2: ");
    if e.action.len > 0 {
        out.append(e.action);
        out.push(' ');
    }
    if e.pointer.len > 0 {
        out.append(e.pointer);
        out.append(": ");
    }
    out.append(e.msg);
    format(out, " (byte ", e.byte_offset, ")");
}

fn error_string(e: Error&) -> u8[>..] {
    var s: u8[>..] = [];
    format_error(e, s);
    return s;
}
