// Benchmark harness for Goose memory-model JSON features:
// - Parallel multi-core marshal (`marshal_array_par`, `marshal_lines_par`)
// - Parallel multi-core array unmarshal (`unmarshal_field_array_par`, `unmarshal_array_par`)
// - Variable-size packed structs (`u8[varint]`, `T[varint]`) + `to_bytes` / `from_bytes`
// - Compact position-independent DOMs (`jsonv2::Dom` and `jsonv2::PackedNode`)
import std;
import os;
import math;
import goosejson from "..";

enum Side { Buy, Sell }

fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: Side&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_enum(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, v: Side&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_enum(enc, v, opts, err)
}
fn jsonv2::measure_json(v: const Side&) -> i64 { jsonv2::measure_enum_par(v) }
fn jsonv2::write_json(w: jsonv2::SliceWriter&, v: const Side&) { jsonv2::write_enum_par(w, v); }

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
fn jsonv2::measure_json(xs: const Fill[..8]&) -> i64 { jsonv2::measure_seq_par(xs) }
fn jsonv2::write_json(w: jsonv2::SliceWriter&, xs: const Fill[..8]&) { jsonv2::write_seq_par(w, xs); }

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

// Variable-size packed structs (`u8[varint]` + `Fill[varint]` + `i32[varint]`)
struct UserP {
    uid:      u8[varint],
    tier:     u8[varint],
    verified: bool = false,
    score:    f64,
    email:    u8[varint],
}
struct OrderP {
    symbol: u8[varint],
    side:   Side = Side.Buy,
    price:  f64,
    qty:    f64,
    user:   UserP,
    fills:  Fill[varint],
    flags:  i32[varint],
}

fn jsonv2::empty_packed_field(_: jsonv2::TypeTag<Side>) -> Side { Side.Buy }
fn jsonv2::unmarshal_packed_field(
    src:  const u8[:],
    dec:  jsontext::Decoder&,
    opts: jsonv2::Options&,
    err:  jsonv2::Error&,
    ok:   bool&,
    _:    jsonv2::TypeTag<Side>,
) -> Side {
    jsonv2::unmarshal_packed_enum(src, dec, opts, err, ok, Side.Buy)
}
fn jsonv2::empty_packed_field(_: jsonv2::TypeTag<Fill[varint]>) -> Fill[varint] { [] }
fn jsonv2::unmarshal_packed_field(
    src:  const u8[:],
    dec:  jsontext::Decoder&,
    opts: jsonv2::Options&,
    err:  jsonv2::Error&,
    ok:   bool&,
    _:    jsonv2::TypeTag<Fill[varint]>,
) -> Fill[varint] {
    jsonv2::unmarshal_packed_vec<Fill>(src, dec, opts, err, ok)
}

fn report(label: const u8[:], times_ms: f64[:], total_bytes: u64, checksum: u64) {
    var sum:  f64 = 0.0;
    var best: f64 = times_ms[0];
    for t in times_ms {
        sum += t;
        if t < best { best = t; }
    }
    let mean = sum / times_ms.len;
    var var_sum: f64 = 0.0;
    for t in times_ms {
        let d = t - mean;
        var_sum += d * d;
    }
    let sd = sqrt(var_sum / times_ms.len);
    let mb = total_bytes / (1024.0 * 1024.0);
    print(label, ": runs=", times_ms.len, " checksum=", checksum, " bytes=", total_bytes,
          " mean_ms=", mean, " sd_ms=", sd, " min_ms=", best, " MB/s=", (mb * 1000.0) / mean);
}

fn checksum_orders_o(orders: const OrderO[:]) -> u64 {
    var acc: u64 = orders.len as u64;
    for o in orders {
        acc += o.symbol.len as u64;
        acc += (o.user.uid.len + o.user.tier.len + o.user.email.len) as u64;
        acc += (o.price as! i64) as u64;
        for f in o.fills { acc += f.tx as u64; }
        for fl in o.flags { acc += fl as u64; }
    }
    return acc;
}

fn checksum_orders_p(orders: const OrderP[>..]&) -> u64 {
    var acc: u64 = orders.len as u64;
    for o in orders {
        acc += o.symbol.len as u64;
        acc += (o.user.uid.len + o.user.tier.len + o.user.email.len) as u64;
        acc += (o.price as! i64) as u64;
        for f in o.fills { acc += f.tx as u64; }
        for fl in o.flags { acc += fl as u64; }
    }
    return acc;
}

fn walk_dom_orders(dom: const jsonv2::Dom&) -> u64 {
    let root = jsonv2::dom_root(dom);
    guard root else { return 0; }
    let orders_node = jsonv2::dom_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64                     = 0;
    var cur: const jsonv2::DomNode&? = orders_node.first;
    while cur {
        acc += 1;
        var f: const jsonv2::DomNode&? = cur.first;
        while f {
            let k = f.key;
            if k == "symbol" {
                acc += jsonv2::dom_str(f).len as u64;
            } else if k == "price" {
                acc += (jsonv2::dom_f64(f) as! i64) as u64;
            } else if k == "user" {
                var uf: const jsonv2::DomNode&? = f.first;
                while uf {
                    let uk = uf.key;
                    if uk == "uid" || uk == "tier" || uk == "email" {
                        acc += jsonv2::dom_str(uf).len as u64;
                    }
                    uf .= uf.next;
                }
            } else if k == "fills" {
                var fi: const jsonv2::DomNode&? = f.first;
                while fi {
                    let txn = jsonv2::dom_get(fi, "tx");
                    if txn { acc += jsonv2::dom_i64(txn) as u64; }
                    fi .= fi.next;
                }
            } else if k == "flags" {
                var fl: const jsonv2::DomNode&? = f.first;
                while fl {
                    acc += jsonv2::dom_i64(fl) as u64;
                    fl .= fl.next;
                }
            }
            f .= f.next;
        }
        cur .= cur.next;
    }
    return acc;
}

fn walk_packed_dom_orders(nodes: const jsonv2::PackedNode[>..]&) -> u64 {
    let root = jsonv2::packed_dom_root(nodes);
    guard root else { return 0; }
    let orders_node = jsonv2::packed_dom_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64                        = 0;
    var cur: const jsonv2::PackedNode&? = orders_node.first;
    while cur {
        acc += 1;
        var f: const jsonv2::PackedNode&? = cur.first;
        while f {
            let k = f.key;
            if k == "symbol" {
                acc += jsonv2::packed_dom_str(f).len as u64;
            } else if k == "price" {
                acc += (jsonv2::packed_dom_f64(f) as! i64) as u64;
            } else if k == "user" {
                var uf: const jsonv2::PackedNode&? = f.first;
                while uf {
                    let uk = uf.key;
                    if uk == "uid" || uk == "tier" || uk == "email" {
                        acc += jsonv2::packed_dom_str(uf).len as u64;
                    }
                    uf .= uf.next;
                }
            } else if k == "fills" {
                var fi: const jsonv2::PackedNode&? = f.first;
                while fi {
                    let txn = jsonv2::packed_dom_get(fi, "tx");
                    if txn { acc += jsonv2::packed_dom_i64(txn) as u64; }
                    fi .= fi.next;
                }
            } else if k == "flags" {
                var fl: const jsonv2::PackedNode&? = f.first;
                while fl {
                    acc += jsonv2::packed_dom_i64(fl) as u64;
                    fl .= fl.next;
                }
            }
            f .= f.next;
        }
        cur .= cur.next;
    }
    return acc;
}

fn main() {
    let argv = args();
    guard argv.len >= 4 else {
        write_stderr("usage: bench_mem <marshal-par|marshal-lines-par|unmarshal-par|unmarshal-arr-par|packed|packed-reload|dom-parse|dom-walk|packed-dom|packed-dom-reload> <file.json> <iters> [runs=10]\n");
        exit(1);
    }
    let mode = argv[1];
    var src: u8[>..] = [];
    guard read_file(argv[2], src) else { write_stderr("cannot read file\n"); exit(1); }
    let iters, iok = parse_int(argv[3]);
    assert(iok);
    var runs: i64 = 10;
    if argv.len >= 5 {
        let r, rok = parse_int(argv[4]);
        assert(rok && r > 0);
        runs = r;
    }
    var times: f64[>..] = [];

    if mode == "marshal-par" || mode == "marshal-lines-par" {
        var orders: OrderO[>..] = [];
        let err0 = jsonv2::unmarshal_field_array_par<OrderO>(src, "orders", orders);
        assert(jsonv2::is_ok(err0));
        var out: u8[>..] = [];
        for _ in 5 {
            if mode == "marshal-par" {
                jsonv2::marshal_array_par(orders, out);
            } else {
                jsonv2::marshal_lines_par(orders, out);
            }
        }
        var last_bytes: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var total_bytes: u64 = 0;
            for _ in iters {
                if mode == "marshal-par" {
                    jsonv2::marshal_array_par(orders, out);
                } else {
                    jsonv2::marshal_lines_par(orders, out);
                }
                total_bytes += out.len as u64;
            }
            times.push((clock_ns() - t0) / 1000000.0);
            last_bytes = total_bytes;
        }
        report(if mode == "marshal-par" { "goosejson_marshal_array_par" } else { "goosejson_marshal_lines_par" },
               times, last_bytes, orders.len as u64);
    } else if mode == "unmarshal-par" {
        var orders: OrderO[>..] = [];
        for _ in 5 {
            let e = jsonv2::unmarshal_field_array_par<OrderO>(src, "orders", orders);
            if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
        }
        var last_checksum: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var checksum: u64 = 0;
            for _ in iters {
                let e = jsonv2::unmarshal_field_array_par<OrderO>(src, "orders", orders);
                if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
                checksum += checksum_orders_o(orders);
            }
            times.push((clock_ns() - t0) / 1000000.0);
            last_checksum = checksum;
        }
        report("goosejson_unmarshal_field_array_par", times, (src.len * iters) as u64, last_checksum);
    } else if mode == "unmarshal-arr-par" {
        var orders: OrderO[>..] = [];
        for _ in 5 {
            let e = jsonv2::unmarshal_array_par<OrderO>(src, orders);
            if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
        }
        var last_checksum: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var checksum: u64 = 0;
            for _ in iters {
                let e = jsonv2::unmarshal_array_par<OrderO>(src, orders);
                if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
                checksum += checksum_orders_o(orders);
            }
            times.push((clock_ns() - t0) / 1000000.0);
            last_checksum = checksum;
        }
        report("goosejson_unmarshal_array_par", times, (src.len * iters) as u64, last_checksum);
    } else if mode == "packed" {
        for _ in 5 {
            var orders: OrderP[>..] = [];
            let e = jsonv2::unmarshal_packed_field_array<OrderP>(src, "orders", orders);
            if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
        }
        var last_checksum: u64 = 0;
        var snap_len:      i64 = 0;
        var count0:        i64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var checksum: u64 = 0;
            for _ in iters {
                var orders: OrderP[>..] = [];
                let e = jsonv2::unmarshal_packed_field_array<OrderP>(src, "orders", orders);
                if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
                if snap_len == 0 {
                    snap_len = to_bytes(orders).len;
                    count0 = orders.len;
                }
                checksum += checksum_orders_p(orders);
            }
            times.push((clock_ns() - t0) / 1000000.0);
            last_checksum = checksum;
        }
        print("packed_footprint: orders=", count0, " bytes=", snap_len, " bytes_per_order=", snap_len / count0);
        report("goosejson_unmarshal_packed", times, (src.len * iters) as u64, last_checksum);
    } else if mode == "packed-reload" {
        var orders0: OrderP[>..] = [];
        let e0 = jsonv2::unmarshal_packed_field_array<OrderP>(src, "orders", orders0);
        assert(jsonv2::is_ok(e0));
        let snap = to_bytes(orders0);
        for _ in 5 {
            let back, ok = from_bytes<OrderP[>..]>(snap);
            assert(ok && back.len == orders0.len);
        }
        var last_checksum: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var checksum: u64 = 0;
            for _ in iters {
                let back, ok = from_bytes<OrderP[>..]>(snap);
                assert(ok);
                checksum += checksum_orders_p(back);
            }
            times.push((clock_ns() - t0) / 1000000.0);
            last_checksum = checksum;
        }
        print("packed_snap_bytes=", snap.len, " vs json_bytes=", src.len);
        report("goosejson_packed_from_bytes", times, (snap.len * iters) as u64, last_checksum);
    } else if mode == "dom-parse" || mode == "dom-walk" {
        for _ in 5 {
            var dom = jsonv2::Dom { .. };
            let e = jsonv2::dom_parse(src, dom);
            if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
        }
        var last_checksum: u64 = 0;
        var nodes_bytes:   i64 = 0;
        var node_cnt:      i64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var checksum: u64 = 0;
            for _ in iters {
                var dom = jsonv2::Dom { .. };
                let e = jsonv2::dom_parse(src, dom);
                if !jsonv2::is_ok(e) { write_stderr(str(jsonv2::error_string(e), "\n")); exit(1); }
                if node_cnt == 0 {
                    node_cnt = dom.nodes.len;
                    nodes_bytes = dom.nodes.len;
                }
                if mode == "dom-walk" {
                    checksum += walk_dom_orders(dom);
                } else {
                    checksum += dom.nodes.len as u64;
                }
            }
            times.push((clock_ns() - t0) / 1000000.0);
            last_checksum = checksum;
        }
        print("dom_footprint: nodes=", node_cnt, " bytes=", nodes_bytes, " bytes_per_node=", nodes_bytes / node_cnt);
        report(if mode == "dom-walk" { "goosejson_dom_walk" } else { "goosejson_dom_parse" },
               times, (src.len * iters) as u64, last_checksum);
    } else if mode == "packed-dom" || mode == "packed-dom-reload" {
        var nodes0: jsonv2::PackedNode[>..] = [];
        let e0 = jsonv2::parse_packed_dom(src, nodes0);
        assert(jsonv2::is_ok(e0));
        let snap = to_bytes(nodes0);
        print("packed_dom_footprint: nodes=", nodes0.len, " snap_bytes=", snap.len,
              " bytes_per_node=", snap.len / nodes0.len, " vs json_bytes=", src.len);
        if mode == "packed-dom" {
            for _ in 5 {
                var p: jsonv2::PackedNode[>..] = [];
                let e = jsonv2::parse_packed_dom(src, p);
                assert(jsonv2::is_ok(e));
            }
            var last_checksum: u64 = 0;
            for _ in runs {
                let t0 = clock_ns();
                var checksum: u64 = 0;
                for _ in iters {
                    var p: jsonv2::PackedNode[>..] = [];
                    let e = jsonv2::parse_packed_dom(src, p);
                    assert(jsonv2::is_ok(e));
                    checksum += walk_packed_dom_orders(p);
                }
                times.push((clock_ns() - t0) / 1000000.0);
                last_checksum = checksum;
            }
            report("goosejson_packed_dom_walk", times, (src.len * iters) as u64, last_checksum);
        } else {
            for _ in 5 {
                let back, ok = from_bytes<jsonv2::PackedNode[>..]>(snap);
                assert(ok && back.len == nodes0.len);
            }
            var last_checksum: u64 = 0;
            for _ in runs {
                let t0 = clock_ns();
                var checksum: u64 = 0;
                for _ in iters {
                    let back, ok = from_bytes<jsonv2::PackedNode[>..]>(snap);
                    assert(ok);
                    checksum += walk_packed_dom_orders(back);
                }
                times.push((clock_ns() - t0) / 1000000.0);
                last_checksum = checksum;
            }
            report("goosejson_packed_dom_from_bytes", times, (snap.len * iters) as u64, last_checksum);
        }
    }
}
