// Tests for jsonv2 semantic marshal/unmarshal layer: plain structs, root structs,
// required vs defaulted fields, duplicate keys, unknown members, RawValue, Nullable,
// enums, field renaming/ignoring, stringify_numbers, omit_zero, pretty output, and round-trips.
import std;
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

fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: Fill[>..]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_array(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, xs: Fill[>..]&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_array(enc, xs, opts, err)
}

struct User {
    uid:      const u8[:] = "",
    tier:     u8[..16]    = "free",
    verified: bool        = false,
    score:    f64,
    email:    u8[>..] = [],
}

root struct Order {
    symbol: const u8[:] = "",
    side:   Side        = Side.Buy,
    price:  f64,
    qty:    f64,
    user:   User,
    meta:   jsonv2::RawValue = jsonv2::RawValue { .. },
    fills:  Fill[>..]        = [],
    flags:  i32[>..]         = [],
}

// Example of Go's `json:"alias"` and `json:"-"` via optional `field_name` overload
struct Renamed {
    user_id: i64,
    secret:  const u8[:] = "hidden",
    note:    const u8[:] = "",
}

fn jsonv2::field_name(v: Renamed&, name: const u8[:]) -> const u8[:] {
    if name == "user_id" { return "userId"; }
    if name == "secret" { return ""; }
    return name;
}

// Nullable<i64> hook
fn jsonv2::unmarshal_json_from(src: const u8[:], dec: jsontext::Decoder&, out: jsonv2::Nullable<i64>&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::unmarshal_nullable(src, dec, out, opts, err)
}
fn jsonv2::marshal_json_to(enc: jsontext::Encoder&, v: jsonv2::Nullable<i64>&, opts: jsonv2::Options&, err: jsonv2::Error&) -> bool {
    jsonv2::marshal_nullable(enc, v, opts, err)
}

struct WithNullable {
    name:  const u8[:]           = "",
    limit: jsonv2::Nullable<i64> = jsonv2::Nullable<i64> { has: false, val: 0 },
}

fn test_basic_unmarshal_and_marshal() {
    // 1. Plain struct returned by value (borrowed + inline + escaped owned + default)
    let u, err = jsonv2::unmarshal<User>("{\"uid\":\"u_1\",\"email\":\"a\\u0040b.com\",\"verified\":true,\"score\":99.5}");
    assert(jsonv2::is_ok(err));
    assert(u.uid == "u_1" && u.tier == "free" && u.verified && u.score == 99.5 && u.email == "a@b.com");

    // Round-trip marshal -> unmarshal
    var u_mut = u;
    let encoded, merr = jsonv2::marshal(u_mut);
    assert(jsonv2::is_ok(merr));
    assert(encoded == "{\"uid\":\"u_1\",\"tier\":\"free\",\"verified\":true,\"score\":99.5,\"email\":\"a@b.com\"}");

    let u2, err2 = jsonv2::unmarshal<User>(encoded);
    assert(jsonv2::is_ok(err2) && u2.email == "a@b.com" && u2.score == 99.5);
}

fn test_root_struct_and_raw_value() {
    let payload = "{\"symbol\":\"BTC-USD\",\"side\":\"Sell\",\"price\":95420.5,\"qty\":1.25,\"user\":{\"uid\":\"usr_001\",\"email\":\"a@b.com\",\"verified\":true,\"score\":98.5},\"meta\":{\"source\":\"api\",\"tags\":[1,2]},\"fills\":[{\"tx\":101,\"fee\":0.0005,\"maker\":true},{\"tx\":102,\"fee\":0.0012}],\"flags\":[1,0,-5,42]}";
    var ord = Order { price: 0.0, qty: 0.0, user: jsonv2::default_value<User>() };
    let err = jsonv2::unmarshal(payload, ord);
    assert(jsonv2::is_ok(err));
    assert(ord.symbol == "BTC-USD" && ord.side == Side.Sell && ord.price == 95420.5);
    assert(ord.user.uid == "usr_001" && ord.user.tier == "free" && ord.user.score == 98.5);
    assert(ord.meta.raw == "{\"source\":\"api\",\"tags\":[1,2]}");
    assert(ord.fills.len == 2 && ord.fills[0].tx == 101 && ord.fills[1].tx == 102 && !ord.fills[1].maker);
    assert(ord.flags.len == 4 && ord.flags[2] == -5);

    // Marshal back with pretty indentation and re-unmarshal
    let pretty, merr = jsonv2::marshal(ord, jsonv2::Options {
        text: jsontext::Options { multiline: true, indent: "  ", .. },
        ..
    });
    assert(jsonv2::is_ok(merr));
    var ord2 = Order { price: 0.0, qty: 0.0, user: jsonv2::default_value<User>() };
    let err2 = jsonv2::unmarshal(pretty, ord2);
    assert(jsonv2::is_ok(err2));
    assert(ord2.price == ord.price && ord2.fills.len == 2 && ord2.flags[3] == 42);
}

fn test_strict_v2_policies() {
    // Missing required field with RFC 6901 pointer
    var ord = Order { price: 0.0, qty: 0.0, user: jsonv2::default_value<User>() };
    let e_miss = jsonv2::unmarshal("{\"price\":1,\"qty\":2,\"user\":{\"score\":1},\"fills\":[{\"fee\":0.1}]}", ord);
    assert(!jsonv2::is_ok(e_miss));
    assert(e_miss.pointer == "/fills/0");

    // Duplicate object member rejected by default (RFC 7493 / Go json/v2)
    let _, e_dup = jsonv2::unmarshal<User>("{\"score\":1.0,\"score\":2.0}");
    assert(!jsonv2::is_ok(e_dup) && e_dup.pointer == "/score");

    // Allowed when allow_duplicate_names = true
    let u_dup, e_dup_ok = jsonv2::unmarshal<User>("{\"score\":1.0,\"score\":2.0}", jsonv2::Options {
        text: jsontext::Options { allow_duplicate_names: true, .. },
        ..
    });
    assert(jsonv2::is_ok(e_dup_ok) && u_dup.score == 2.0);

    // Unknown members ignored by default, rejected with reject_unknown_members = true
    let u_unk, e_unk_ok = jsonv2::unmarshal<User>("{\"score\":5.0,\"extra\":[1,2,{\"x\":true}]}");
    assert(jsonv2::is_ok(e_unk_ok) && u_unk.score == 5.0);

    let _, e_unk_bad = jsonv2::unmarshal<User>("{\"score\":5.0,\"extra\":1}", jsonv2::Options {
        reject_unknown_members: true,
        ..
    });
    assert(!jsonv2::is_ok(e_unk_bad) && e_unk_bad.pointer == "/extra");

    // Case-sensitive by default; opt-in case-insensitive
    let _, e_ci_bad = jsonv2::unmarshal<User>("{\"SCORE\":7.5}");
    assert(!jsonv2::is_ok(e_ci_bad));
    let u_ci, e_ci_ok = jsonv2::unmarshal<User>("{\"SCORE\":7.5}", jsonv2::Options {
        match_case_insensitive_names: true,
        ..
    });
    assert(jsonv2::is_ok(e_ci_ok) && u_ci.score == 7.5);
}

fn test_rename_nullable_omit_zero_stringify() {
    // Field rename + ignore
    let r, er = jsonv2::unmarshal<Renamed>("{\"userId\":42,\"secret\":\"ignored\",\"note\":\"hi\"}");
    assert(jsonv2::is_ok(er) && r.user_id == 42 && r.secret == "hidden" && r.note == "hi");
    var r_mut = r;
    let rj, mr = jsonv2::marshal(r_mut);
    assert(jsonv2::is_ok(mr) && rj == "{\"userId\":42,\"note\":\"hi\"}");

    // OmitZeroStructFields
    var r_zero = Renamed { user_id: 42, secret: "hidden", note: "" };
    let rj2, mr2 = jsonv2::marshal(r_zero, jsonv2::Options { omit_zero_struct_fields: true, .. });
    assert(jsonv2::is_ok(mr2) && rj2 == "{\"userId\":42}");

    // StringifyNumbers
    var r_str = Renamed { user_id: 99, secret: "hidden", note: "ok" };
    let rj3, mr3 = jsonv2::marshal(r_str, jsonv2::Options { stringify_numbers: true, .. });
    assert(jsonv2::is_ok(mr3) && rj3 == "{\"userId\":\"99\",\"note\":\"ok\"}");
    let r_back, er3 = jsonv2::unmarshal<Renamed>(rj3, jsonv2::Options { stringify_numbers: true, .. });
    assert(jsonv2::is_ok(er3) && r_back.user_id == 99);

    // Nullable<i64>
    let n1, en1 = jsonv2::unmarshal<WithNullable>("{\"name\":\"a\",\"limit\":null}");
    assert(jsonv2::is_ok(en1) && !n1.limit.has);
    var n1m = n1;
    let nj1, _ = jsonv2::marshal(n1m);
    assert(nj1 == "{\"name\":\"a\",\"limit\":null}");

    let n2, en2 = jsonv2::unmarshal<WithNullable>("{\"name\":\"b\",\"limit\":500}");
    assert(jsonv2::is_ok(en2) && n2.limit.has && n2.limit.val == 500);
    var n2m = n2;
    let nj2, _ = jsonv2::marshal(n2m);
    assert(nj2 == "{\"name\":\"b\",\"limit\":500}");
}

struct SmallRec {
    a: i64,
    b: f64  = 1.5,
    c: bool = false,
}

struct ParRec {
    id:   i64,
    name: u8[..32] = "",
    side: Side     = Side.Buy,
    ok:   bool     = false,
}

fn test_order_handoff_and_ndjson() {
    // Empty object: fails by default (missing required field 'a'), succeeds when require_non_default_fields = false
    let _, ereq = jsonv2::unmarshal<SmallRec>("{}");
    assert(!jsonv2::is_ok(ereq));
    let e0, er0 = jsonv2::unmarshal<SmallRec>("{}", jsonv2::Options { require_non_default_fields: false, .. });
    assert(jsonv2::is_ok(er0) && e0.a == 0 && e0.b == 1.5 && !e0.c);

    // Middle field missing (a matches in-order, c triggers handoff to unordered)
    let e1, er1 = jsonv2::unmarshal<SmallRec>("{\"a\":7,\"c\":true}");
    assert(jsonv2::is_ok(er1) && e1.a == 7 && e1.b == 1.5 && e1.c);

    // Duplicate field AFTER all fields matched in order
    let _, edup = jsonv2::unmarshal<SmallRec>("{\"a\":1,\"b\":2.5,\"c\":true,\"a\":9}");
    assert(!jsonv2::is_ok(edup));

    // Trailing comma after in-order field
    let _, ecomma = jsonv2::unmarshal<SmallRec>("{\"a\":1,}");
    assert(!jsonv2::is_ok(ecomma));

    // Unknown field AFTER all fields matched in order (ignored by default, rejected when strict)
    let e2, er2 = jsonv2::unmarshal<SmallRec>("{\"a\":3,\"b\":4.25,\"c\":true,\"extra\":99}");
    assert(jsonv2::is_ok(er2) && e2.a == 3 && e2.b == 4.25 && e2.c);
    let _, er3 = jsonv2::unmarshal<SmallRec>(
        "{\"a\":3,\"b\":4.25,\"c\":true,\"extra\":99}",
        jsonv2::Options { reject_unknown_members: true, .. },
    );
    assert(!jsonv2::is_ok(er3));

    // Pretty-printed JSON with newlines and indentation
    let ep, erp = jsonv2::unmarshal<SmallRec>("{\n  \"a\": 12,\n  \"b\": 3.75,\n  \"c\": true\n}");
    assert(jsonv2::is_ok(erp) && ep.a == 12 && ep.b == 3.75 && ep.c);

    // Parallel `par for` NDJSON batch unmarshal (200 lines > 64 parallel threshold)
    var nd: u8[>..] = [];
    for i in 200 {
        format(nd, "{\"a\":", i, ",\"b\":", i, ".25,\"c\":", if i % 2 == 0 { "true" } else { "false" }, "}\n");
    }
    var recs: SmallRec[>..] = [];
    let endj = jsonv2::unmarshal_lines(nd, recs);
    assert(jsonv2::is_ok(endj) && recs.len == 200);
    assert(recs[0].a == 0 && recs[0].b == 0.25 && recs[0].c);
    assert(recs[199].a == 199 && recs[199].b == 199.25 && !recs[199].c);

    // Error propagation in NDJSON
    nd.append("{\"a\":\"bad\"}\n");
    var bad_recs: SmallRec[>..] = [];
    let ebad = jsonv2::unmarshal_lines(nd, bad_recs);
    assert(!jsonv2::is_ok(ebad) && ebad.pointer == "/a");

    // Multi-core `par for` + `chunk_at` NDJSON unmarshal (>= 64 KiB to exercise 2-pass chunked path)
    var pnd: u8[>..] = [];
    for i in 1500 {
        format(
            pnd,
            "{\"id\":",
            i,
            ",\"name\":\"item_\\u00e9_",
            i,
            "\",\"side\":\"",
            if i % 2 == 0 { "Buy" } else { "Sell" },
            "\",\"ok\":",
            if i % 2 == 0 { "true" } else { "false" },
            ",\"extra\":3.14159}\n",
        );
    }
    assert(pnd.len >= 65536);
    var precs: ParRec[>..] = [];
    let epar = jsonv2::unmarshal_lines_par(pnd, precs);
    assert(jsonv2::is_ok(epar) && precs.len == 1500);
    assert(precs[42].id == 42 && precs[42].name == "item_é_42" && precs[42].side == Side.Buy && precs[42].ok);
    assert(precs[1499].id == 1499 && precs[1499].side == Side.Sell && !precs[1499].ok);

    // Reused buffer path
    let epar2 = jsonv2::unmarshal_lines_par(pnd, precs);
    assert(jsonv2::is_ok(epar2) && precs.len == 1500 && precs[1000].id == 1000);

    // Parallel chunked error propagation returns exact RFC 6901 pointer
    pnd.append("{\"id\":\"oops\"}\n");
    var bad_precs: ParRec[>..] = [];
    let epar_bad = jsonv2::unmarshal_lines_par(pnd, bad_precs);
    assert(!jsonv2::is_ok(epar_bad) && epar_bad.pointer == "/id");
}

fn main() {
    test_basic_unmarshal_and_marshal();
    test_root_struct_and_raw_value();
    test_strict_v2_policies();
    test_rename_nullable_omit_zero_stringify();
    test_order_handoff_and_ndjson();
    print("jsonv2 tests passed!");
}
