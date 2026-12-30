// Benchmark harness for goosejson (jsonv2::unmarshal & jsonv2::marshal, borrowed & inline).
import std;
import os;
import goosejson from "..";

enum Side { Buy, Sell }

fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: Side&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_enum(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, v: Side&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_enum(enc, v, opts, err)
}

struct Fill {
    tx:    i64,
    fee:   f64  = 0.0,
    maker: bool = false,
}

fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: Fill[..8]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_lim_array<Fill>(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, xs: Fill[..8]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_lim_array(enc, xs, opts, err)
}
fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: i32[..8]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_lim_array<i32>(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, xs: i32[..8]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_lim_array(enc, xs, opts, err)
}

struct UserB {
    uid:      const u8[:] = "",
    tier:     const u8[:] = "free",
    verified: bool        = false,
    score:    f64,
    email:    const u8[:] = "",
}
struct OrderB {
    symbol: const u8[:] = "",
    side:   Side        = Side.Buy,
    price:  f64,
    qty:    f64,
    user:   UserB,
    fills:  Fill[..8] = [],
    flags:  i32[..8]  = [],
}
struct BookB {
    orders: OrderB[>..] = [],
}
fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: OrderB[>..]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_array(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, xs: OrderB[>..]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_array(enc, xs, opts, err)
}

struct UserO {
    uid:      u8[..16] = "",
    tier:     u8[..8]  = "free",
    verified: bool     = false,
    score:    f64,
    email:    u8[..32] = "",
}
struct OrderO {
    symbol: u8[..16] = "",
    side:   Side     = Side.Buy,
    price:  f64,
    qty:    f64,
    user:   UserO,
    fills:  Fill[..8] = [],
    flags:  i32[..8]  = [],
}
struct BookO {
    orders: OrderO[>..] = [],
}
fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: OrderO[>..]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_array(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, xs: OrderO[>..]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_array(enc, xs, opts, err)
}

fn main() {
    let argv = args();
    guard argv.len >= 4 else {
        write_stderr("usage: bench <unmarshal-borrowed|unmarshal-inline|marshal> <file.json> <iters>\n");
        exit(1);
    }
    let mode = argv[1];
    var src: u8[>..] = [];
    guard read_file(argv[2], src) else { write_stderr("cannot read file\n"); exit(1); }
    let iters, iok = parse_int(argv[3]);
    assert(iok);

    if mode == "unmarshal-borrowed" {
        let t0 = clock_ns();
        var checksum: u64 = 0;
        for _ in iters {
            var book = BookB { .. };
            let err = jsonv2::unmarshal(src, book);
            if !jsonv2::is_ok(err) { write_stderr(str(jsonv2::error_string(err), "\n")); exit(1); }
            var acc: u64 = book.orders.len as u64;
            for o in book.orders {
                acc += o.symbol.len as u64;
                acc += (o.user.uid.len + o.user.tier.len + o.user.email.len) as u64;
                acc += (o.price as! i64) as u64;
                for f in o.fills { acc += f.tx as u64; }
                for fl in o.flags { acc += fl as u64; }
            }
            checksum += acc;
        }
        let dt_ms = (clock_ns() - t0) / 1000000.0;
        let mb = (src.len * iters) / (1024.0 * 1024.0);
        print("goosejson_unmarshal_borrowed: iters=", iters, " checksum=", checksum,
              " time_ms=", dt_ms, " MB/s=", (mb * 1000.0) / dt_ms);
    } else if mode == "unmarshal-inline" {
        let t0 = clock_ns();
        var checksum: u64 = 0;
        for _ in iters {
            var book = BookO { .. };
            let err = jsonv2::unmarshal(src, book);
            if !jsonv2::is_ok(err) { write_stderr(str(jsonv2::error_string(err), "\n")); exit(1); }
            var acc: u64 = book.orders.len as u64;
            for o in book.orders {
                acc += o.symbol.len as u64;
                acc += (o.user.uid.len + o.user.tier.len + o.user.email.len) as u64;
                acc += (o.price as! i64) as u64;
                for f in o.fills { acc += f.tx as u64; }
                for fl in o.flags { acc += fl as u64; }
            }
            checksum += acc;
        }
        let dt_ms = (clock_ns() - t0) / 1000000.0;
        let mb = (src.len * iters) / (1024.0 * 1024.0);
        print("goosejson_unmarshal_inline: iters=", iters, " checksum=", checksum,
              " time_ms=", dt_ms, " MB/s=", (mb * 1000.0) / dt_ms);
    } else if mode == "marshal" {
        var book = BookB { .. };
        let err0 = jsonv2::unmarshal(src, book);
        assert(jsonv2::is_ok(err0));
        let t0 = clock_ns();
        var total_bytes: u64 = 0;
        for _ in iters {
            let out, err = jsonv2::marshal(book);
            assert(jsonv2::is_ok(err));
            total_bytes += out.len as u64;
        }
        let dt_ms = (clock_ns() - t0) / 1000000.0;
        let mb = total_bytes / (1024.0 * 1024.0);
        print("goosejson_marshal: iters=", iters, " bytes=", total_bytes,
              " time_ms=", dt_ms, " MB/s=", (mb * 1000.0) / dt_ms);
    } else if mode == "marshal-into" {
        var book = BookB { .. };
        let err0 = jsonv2::unmarshal(src, book);
        assert(jsonv2::is_ok(err0));
        var out: u8[>..] = [];
        let t0 = clock_ns();
        var total_bytes: u64 = 0;
        for _ in iters {
            out.clear();
            let err = jsonv2::marshal_into(out, book);
            assert(jsonv2::is_ok(err));
            total_bytes += out.len as u64;
        }
        let dt_ms = (clock_ns() - t0) / 1000000.0;
        let mb = total_bytes / (1024.0 * 1024.0);
        print("goosejson_marshal_into: iters=", iters, " bytes=", total_bytes,
              " time_ms=", dt_ms, " MB/s=", (mb * 1000.0) / dt_ms);
    }
}
