// Benchmark harness comparing goosejson's three DOM representations on P-core 0:
// 1. `json::Dom`        - zero-copy borrowed DOM with 4-byte `DomNode&<u32>?` links
// 2. `json::PackedNode` - flat position-independent DOM with 4-byte `PackedNode&<u32>?` links
// 3. `json::Value..`    - linkless "trees in one array" DOM (zero links, O(1) subtree skip)
import std;
import os;
import math;
import goosejson from "..";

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
          " mean_ms=", mean, " sd_ms=", sd, " min_ms=", best, " MiB/s=", (mb * 1000.0) / mean);
}

fn walk_dom_orders(dom: const json::Dom&) -> u64 {
    let root = json::dom_root(dom);
    guard root else { return 0; }
    let orders_node = json::dom_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64                   = 0;
    var cur: const json::DomNode&? = orders_node.first;
    while cur {
        acc += 1;
        var f: const json::DomNode&? = cur.first;
        while f {
            let k = f.key;
            if k == "symbol" {
                acc += json::dom_str(f).len as u64;
            } else if k == "price" {
                acc += (json::dom_f64(f) as! i64) as u64;
            } else if k == "user" {
                var uf: const json::DomNode&? = f.first;
                while uf {
                    let uk = uf.key;
                    if uk == "uid" || uk == "tier" || uk == "email" {
                        acc += json::dom_str(uf).len as u64;
                    }
                    uf .= uf.next;
                }
            } else if k == "fills" {
                var fi: const json::DomNode&? = f.first;
                while fi {
                    let txn = json::dom_get(fi, "tx");
                    if txn { acc += json::dom_i64(txn) as u64; }
                    fi .= fi.next;
                }
            } else if k == "flags" {
                var fl: const json::DomNode&? = f.first;
                while fl {
                    acc += json::dom_i64(fl) as u64;
                    fl .= fl.next;
                }
            }
            f .= f.next;
        }
        cur .= cur.next;
    }
    return acc;
}

fn lookup_dom_orders(dom: const json::Dom&) -> u64 {
    let root = json::dom_root(dom);
    guard root else { return 0; }
    let orders_node = json::dom_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64                   = 0;
    var cur: const json::DomNode&? = orders_node.first;
    while cur {
        let sym = json::dom_get(cur, "symbol");
        if sym { acc += json::dom_str(sym).len as u64; }
        let pr = json::dom_get(cur, "price");
        if pr { acc += (json::dom_f64(pr) as! i64) as u64; }
        cur .= cur.next;
    }
    return acc;
}

fn walk_packed_dom_orders(nodes: const json::PackedNode[>..]&) -> u64 {
    let root = json::packed_dom_root(nodes);
    guard root else { return 0; }
    let orders_node = json::packed_dom_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64                      = 0;
    var cur: const json::PackedNode&? = orders_node.first;
    while cur {
        acc += 1;
        var f: const json::PackedNode&? = cur.first;
        while f {
            let k = f.key;
            if k == "symbol" {
                acc += json::packed_dom_str(f).len as u64;
            } else if k == "price" {
                acc += (json::packed_dom_f64(f) as! i64) as u64;
            } else if k == "user" {
                var uf: const json::PackedNode&? = f.first;
                while uf {
                    let uk = uf.key;
                    if uk == "uid" || uk == "tier" || uk == "email" {
                        acc += json::packed_dom_str(uf).len as u64;
                    }
                    uf .= uf.next;
                }
            } else if k == "fills" {
                var fi: const json::PackedNode&? = f.first;
                while fi {
                    let txn = json::packed_dom_get(fi, "tx");
                    if txn { acc += json::packed_dom_i64(txn) as u64; }
                    fi .= fi.next;
                }
            } else if k == "flags" {
                var fl: const json::PackedNode&? = f.first;
                while fl {
                    acc += json::packed_dom_i64(fl) as u64;
                    fl .= fl.next;
                }
            }
            f .= f.next;
        }
        cur .= cur.next;
    }
    return acc;
}

fn lookup_packed_dom_orders(nodes: const json::PackedNode[>..]&) -> u64 {
    let root = json::packed_dom_root(nodes);
    guard root else { return 0; }
    let orders_node = json::packed_dom_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64                      = 0;
    var cur: const json::PackedNode&? = orders_node.first;
    while cur {
        let sym = json::packed_dom_get(cur, "symbol");
        if sym { acc += json::packed_dom_str(sym).len as u64; }
        let pr = json::packed_dom_get(cur, "price");
        if pr { acc += (json::packed_dom_f64(pr) as! i64) as u64; }
        cur .= cur.next;
    }
    return acc;
}

fn walk_tree_orders(docs: const json::Value..[>..]&) -> u64 {
    let root = json::tree_root(docs);
    guard root else { return 0; }
    let orders_node = json::val_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64 = 0;
    match orders_node {
        Arr &oa => {
            for ord in oa.elems {
                acc += 1;
                match ord {
                    Obj &oo => {
                        for m in oo.members {
                            let k = m.key;
                            if k == "symbol" {
                                acc += json::val_str(m.val).len as u64;
                            } else if k == "price" {
                                acc += (json::val_f64(m.val) as! i64) as u64;
                            } else if k == "user" {
                                match m.val {
                                    Obj &uo => {
                                        for um in uo.members {
                                            let uk = um.key;
                                            if uk == "uid" || uk == "tier" || uk == "email" {
                                                acc += json::val_str(um.val).len as u64;
                                            }
                                        }
                                    },
                                    _ => {},
                                }
                            } else if k == "fills" {
                                match m.val {
                                    Arr &fa => {
                                        for fi in fa.elems {
                                            let txn = json::val_get(fi, "tx");
                                            if txn { acc += json::val_i64(txn) as u64; }
                                        }
                                    },
                                    _ => {},
                                }
                            } else if k == "flags" {
                                match m.val {
                                    Arr &fla => {
                                        for fl in fla.elems {
                                            acc += json::val_i64(fl) as u64;
                                        }
                                    },
                                    _ => {},
                                }
                            }
                        }
                    },
                    _ => {},
                }
            }
        },
        _ => {},
    }
    return acc;
}

fn lookup_tree_orders(docs: const json::Value..[>..]&) -> u64 {
    let root = json::tree_root(docs);
    guard root else { return 0; }
    let orders_node = json::val_get(root, "orders");
    guard orders_node else { return 0; }
    var acc: u64 = 0;
    match orders_node {
        Arr &oa => {
            for ord in oa.elems {
                let sym = json::val_get(ord, "symbol");
                if sym { acc += json::val_str(sym).len as u64; }
                let pr = json::val_get(ord, "price");
                if pr { acc += (json::val_f64(pr) as! i64) as u64; }
            }
        },
        _ => {},
    }
    return acc;
}

fn main() {
    let argv = args();
    guard argv.len >= 4 else {
        write_stderr("usage: bench_tree <all|dom|packed|tree> <file.json> <iters> [runs=10]\n");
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

    // Parse once to measure footprints & verify bit-exact checksum parity across all 3 DOMs
    var dom0 = json::Dom { .. };
    let ed0 = json::dom_parse(src, dom0);
    assert(json::is_ok(ed0));
    var pnodes0: json::PackedNode[>..] = [];
    let ep0 = json::parse_packed_dom(src, pnodes0);
    assert(json::is_ok(ep0));
    var docs0: json::Value..[>..] = [];
    let et0 = json::parse_tree(src, docs0);
    assert(json::is_ok(et0));

    let psnap = to_bytes(pnodes0);
    let tsnap = to_bytes(docs0);
    print("FOOTPRINT: json=", src.len, " B | nodes=", pnodes0.len,
          " | PackedNode=", psnap.len, " B (", psnap.len / pnodes0.len, " B/node)",
          " | Value..=", tsnap.len, " B (", tsnap.len / pnodes0.len, " B/node, ",
          (psnap.len * 100) / tsnap.len, "% smaller)");

    assert(walk_dom_orders(dom0) == walk_packed_dom_orders(pnodes0));
    assert(walk_packed_dom_orders(pnodes0) == walk_tree_orders(docs0));
    assert(lookup_dom_orders(dom0) == lookup_packed_dom_orders(pnodes0));
    assert(lookup_packed_dom_orders(pnodes0) == lookup_tree_orders(docs0));

    if mode == "all" || mode == "dom" {
        var t_walk:   f64[>..] = [];
        var t_lookup: f64[>..] = [];
        for _ in 5 {
            var d = json::Dom { .. };
            let e = json::dom_parse(src, d);
            assert(json::is_ok(e));
        }
        var chk_w: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters {
                var d = json::Dom { .. };
                let e = json::dom_parse(src, d);
                assert(json::is_ok(e));
                acc += walk_dom_orders(d);
            }
            t_walk.push((clock_ns() - t0) / 1000000.0);
            chk_w = acc;
        }
        report("dom_parse_walk     ", t_walk, (src.len * iters) as u64, chk_w);

        var chk_l: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters { acc += lookup_dom_orders(dom0); }
            t_lookup.push((clock_ns() - t0) / 1000000.0);
            chk_l = acc;
        }
        report("dom_lookup         ", t_lookup, (src.len * iters) as u64, chk_l);
    }

    if mode == "all" || mode == "packed" {
        var t_walk:   f64[>..] = [];
        var t_reload: f64[>..] = [];
        var t_lookup: f64[>..] = [];
        for _ in 5 {
            var p: json::PackedNode[>..] = [];
            let e = json::parse_packed_dom(src, p);
            assert(json::is_ok(e));
        }
        var chk_w: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters {
                var p: json::PackedNode[>..] = [];
                let e = json::parse_packed_dom(src, p);
                assert(json::is_ok(e));
                acc += walk_packed_dom_orders(p);
            }
            t_walk.push((clock_ns() - t0) / 1000000.0);
            chk_w = acc;
        }
        report("packed_parse_walk  ", t_walk, (src.len * iters) as u64, chk_w);

        var chk_r: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters {
                let back, ok = from_bytes<json::PackedNode[>..]>(psnap);
                assert(ok);
                acc += walk_packed_dom_orders(back);
            }
            t_reload.push((clock_ns() - t0) / 1000000.0);
            chk_r = acc;
        }
        report("packed_from_bytes  ", t_reload, (psnap.len * iters) as u64, chk_r);

        var chk_l: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters { acc += lookup_packed_dom_orders(pnodes0); }
            t_lookup.push((clock_ns() - t0) / 1000000.0);
            chk_l = acc;
        }
        report("packed_lookup      ", t_lookup, (src.len * iters) as u64, chk_l);
    }

    if mode == "all" || mode == "tree" {
        var t_walk:    f64[>..] = [];
        var t_reload:  f64[>..] = [];
        var t_lookup:  f64[>..] = [];
        var t_marshal: f64[>..] = [];
        for _ in 5 {
            var t: json::Value..[>..] = [];
            let e = json::parse_tree(src, t);
            assert(json::is_ok(e));
        }
        var chk_w: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters {
                var t: json::Value..[>..] = [];
                let e = json::parse_tree(src, t);
                assert(json::is_ok(e));
                acc += walk_tree_orders(t);
            }
            t_walk.push((clock_ns() - t0) / 1000000.0);
            chk_w = acc;
        }
        report("tree_parse_walk    ", t_walk, (src.len * iters) as u64, chk_w);

        var chk_r: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters {
                let back, ok = from_bytes<json::Value..[>..]>(tsnap);
                assert(ok);
                acc += walk_tree_orders(back);
            }
            t_reload.push((clock_ns() - t0) / 1000000.0);
            chk_r = acc;
        }
        report("tree_from_bytes    ", t_reload, (tsnap.len * iters) as u64, chk_r);

        var chk_l: u64 = 0;
        for _ in runs {
            let t0 = clock_ns();
            var acc: u64 = 0;
            for _ in iters { acc += lookup_tree_orders(docs0); }
            t_lookup.push((clock_ns() - t0) / 1000000.0);
            chk_l = acc;
        }
        report("tree_lookup        ", t_lookup, (src.len * iters) as u64, chk_l);

        let r0 = json::tree_root(docs0);
        if r0 {
            var out:        u8[>..] = [];
            var last_bytes: u64     = 0;
            for _ in 5 {
                let em = json::marshal_value(r0, out);
                assert(json::is_ok(em));
            }
            for _ in runs {
                let t0 = clock_ns();
                var tb: u64 = 0;
                for _ in iters {
                    let em = json::marshal_value(r0, out);
                    assert(json::is_ok(em));
                    tb += out.len as u64;
                }
                t_marshal.push((clock_ns() - t0) / 1000000.0);
                last_bytes = tb;
            }
            report("tree_marshal       ", t_marshal, last_bytes, out.len as u64);
        }
    }
}
