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

fn jsonv2::measure_json(v: const Side&) -> i64 { jsonv2::measure_enum_par(v) }
fn jsonv2::write_json(w: jsonv2::SliceWriter&, v: const Side&) { jsonv2::write_enum_par(w, v); }

fn test_parallel_array_and_marshal() {
    // Build a >64 KiB JSON array with tricky strings containing `},{` and escaped quotes `\"`
    var arr_json: u8[>..] = [];
    arr_json.push('[');
    for i in 1200 {
        if i > 0 { arr_json.push(','); }
        format(
            arr_json,
            "{\"id\":",
            i,
            ",\"name\":\"k},{",
            i,
            "\\\"x\",\"side\":\"",
            if i % 2 == 0 { "Buy" } else { "Sell" },
            "\",\"ok\":",
            if i % 3 == 0 { "true" } else { "false" },
            ",\"nested\":{\"a\":[1,2,\"a,b\"]}}",
        );
    }
    arr_json.push(']');
    assert(arr_json.len >= 65536);

    // Parallel JSON array unmarshal (2-state speculative 64-byte SIMD prefix-scan)
    var out: ParRec[>..] = [];
    let err = jsonv2::unmarshal_array_par(arr_json, out);
    assert(jsonv2::is_ok(err) && out.len == 1200);
    assert(out[0].id == 0 && out[0].name == "k},{0\"x" && out[0].side == Side.Buy && out[0].ok);
    assert(out[1199].id == 1199 && out[1199].name == "k},{1199\"x" && out[1199].side == Side.Sell && !out[1199].ok);

    // Reused output buffer path
    let err2 = jsonv2::unmarshal_array_par(arr_json, out);
    assert(jsonv2::is_ok(err2) && out.len == 1200 && out[777].id == 777);

    // Wrapper object `{"items":[...]}` parallel array unmarshal
    var wrapped: u8[>..] = [];
    wrapped.append("{\"items\":");
    wrapped.append(arr_json);
    wrapped.push('}');
    var out_w: ParRec[>..] = [];
    let err_w = jsonv2::unmarshal_field_array_par(wrapped, "items", out_w);
    assert(jsonv2::is_ok(err_w) && out_w.len == 1200 && out_w[500].id == 500);

    // Parallel JSON array marshal + round-trip back through parallel array unmarshal
    var marshaled_arr: u8[>..] = [];
    jsonv2::marshal_array_par(out, marshaled_arr);
    var rt_arr: ParRec[>..] = [];
    let err_rt = jsonv2::unmarshal_array_par(marshaled_arr, rt_arr);
    assert(jsonv2::is_ok(err_rt) && rt_arr.len == 1200);
    assert(rt_arr[42].id == 42 && rt_arr[42].name == "k},{42\"x" && rt_arr[42].side == Side.Buy && rt_arr[42].ok);

    // Parallel NDJSON marshal + round-trip back through parallel NDJSON unmarshal
    var marshaled_nd: u8[>..] = [];
    jsonv2::marshal_lines_par(out, marshaled_nd);
    var rt_nd: ParRec[>..] = [];
    let err_nd = jsonv2::unmarshal_lines_par(marshaled_nd, rt_nd);
    assert(jsonv2::is_ok(err_nd) && rt_nd.len == 1200);
    assert(rt_nd[999].id == 999 && rt_nd[999].name == "k},{999\"x" && rt_nd[999].side == Side.Sell && rt_nd[999].ok);
}

struct PackedFill {
    tx:    i64,
    fee:   f64  = 0.0,
    maker: bool = false,
}

struct PackedUser {
    uid:      u8[varint],
    tier:     u8[varint],
    verified: bool = false,
    score:    f64,
    email:    u8[varint],
}

struct PackedOrder {
    symbol: u8[varint],
    side:   Side = Side.Buy,
    price:  f64,
    qty:    f64,
    user:   PackedUser,
    fills:  PackedFill[varint],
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
fn jsonv2::empty_packed_field(_: jsonv2::TypeTag<PackedFill[varint]>) -> PackedFill[varint] { [] }
fn jsonv2::unmarshal_packed_field(
    src:  const u8[:],
    dec:  jsontext::Decoder&,
    opts: jsonv2::Options&,
    err:  jsonv2::Error&,
    ok:   bool&,
    _:    jsonv2::TypeTag<PackedFill[varint]>,
) -> PackedFill[varint] {
    jsonv2::unmarshal_packed_vec<PackedFill>(src, dec, opts, err, ok)
}
fn jsonv2::marshal_json_to(
    enc:  jsontext::Encoder&,
    xs:   const PackedFill[varint]&,
    opts: jsonv2::Options&,
    err:  jsonv2::Error&,
) -> bool {
    jsonv2::marshal_lim_array(enc, xs, opts, err)
}

fn test_packed_variable_size_structs() {
    // 1. Ordered JSON with >8 fills (unbounded!) and >32-byte email string
    var ordered_src: u8[>..] = [];
    ordered_src.append("[{\"symbol\":\"ETH-USDC\",\"side\":\"Sell\",\"price\":3456.75,\"qty\":2.5,");
    ordered_src.append("\"user\":{\"uid\":\"u1\",\"tier\":\"vip\",\"verified\":true,\"score\":99.5,");
    ordered_src.append("\"email\":\"very.long.unbounded.email.address.beyond.32.bytes@example.com\"},");
    ordered_src.append("\"fills\":[{\"tx\":1,\"fee\":0.1,\"maker\":true},{\"tx\":2,\"fee\":0.2,\"maker\":false},");
    ordered_src.append("{\"tx\":3,\"fee\":0.3,\"maker\":true},{\"tx\":4,\"fee\":0.4,\"maker\":false},");
    ordered_src.append("{\"tx\":5,\"fee\":0.5,\"maker\":true},{\"tx\":6,\"fee\":0.6,\"maker\":false},");
    ordered_src.append("{\"tx\":7,\"fee\":0.7,\"maker\":true},{\"tx\":8,\"fee\":0.8,\"maker\":false},");
    ordered_src.append("{\"tx\":9,\"fee\":0.9,\"maker\":true},{\"tx\":10,\"fee\":1.0,\"maker\":false}],");
    ordered_src.append("\"flags\":[1,-2,3,4,5,6,7,8,9,10]}]");
    var packed: PackedOrder[>..] = [];
    let e1 = jsonv2::unmarshal_packed_array<PackedOrder>(ordered_src, packed);
    assert(jsonv2::is_ok(e1) && packed.len == 1);
    for o in packed {
        assert(o.symbol == "ETH-USDC" && o.side == Side.Sell && o.price == 3456.75);
        assert(o.user.email == "very.long.unbounded.email.address.beyond.32.bytes@example.com");
        assert(o.fills.len == 10 && o.fills[9].tx == 10 && o.flags.len == 10 && o.flags[9] == 10);
        // Marshal packed struct back to JSON
        let m, me = jsonv2::marshal(o);
        assert(jsonv2::is_ok(me) && m.len > 100);
    }

    // 2. Position-independent flat binary snapshot via Goose `to_bytes` / `from_bytes`!
    let snap = to_bytes(packed);
    assert(snap.len < 450);
    let restored, rok = from_bytes<PackedOrder[]>(snap);
    assert(rok && restored.len == 1);
    for o in restored {
        assert(o.symbol == "ETH-USDC" && o.fills.len == 10 && o.flags.len == 10);
    }

    // 3. Randomly-shuffled keys + escaped string + omitted optional field (`maker`)
    var shuffled_src: u8[>..] = [];
    shuffled_src.append("[{\"flags\":[7,8],\"qty\":1.25,\"user\":{\"email\":\"a\\u00e9@b.c\",\"score\":42.0,");
    shuffled_src.append("\"tier\":\"pro\",\"uid\":\"u2\"},\"fills\":[{\"tx\":99}],\"price\":100.5,\"symbol\":\"BTC-USDC\",\"side\":\"Buy\"}]");
    var packed2: PackedOrder[>..] = [];
    let e2 = jsonv2::unmarshal_packed_array<PackedOrder>(shuffled_src, packed2);
    assert(jsonv2::is_ok(e2) && packed2.len == 1);
    for o in packed2 {
        assert(o.symbol == "BTC-USDC" && o.side == Side.Buy && o.price == 100.5 && o.qty == 1.25);
        assert(o.user.uid == "u2" && o.user.email == "aé@b.c" && !o.user.verified);
        assert(o.fills.len == 1 && o.fills[0].tx == 99 && o.fills[0].fee == 0.0 && !o.fills[0].maker);
        assert(o.flags.len == 2 && o.flags[0] == 7 && o.flags[1] == 8);
    }
}

fn test_dom_and_packed_dom() {
    var doc: u8[>..] = [];
    doc.append("{\"name\":\"caf\\u00e9\",\"count\":42,\"ratio\":3.25,\"active\":true,\"none\":null,");
    doc.append("\"items\":[{\"id\":1,\"tag\":\"a\\nb\"},{\"id\":2,\"tag\":\"plain\"}],\"empty\":{}}");

    // 1. Zero-copy borrowed DOM (`root struct Dom` with 4-byte self-relative links)
    var dom = jsonv2::Dom { .. };
    let e1 = jsonv2::dom_parse(doc, dom);
    assert(jsonv2::is_ok(e1));
    let root = jsonv2::dom_root(dom);
    assert(root != null);
    if root {
        let name = jsonv2::dom_get(root, "name");
        assert(name != null);
        if name { assert(jsonv2::dom_str(name) == "café"); }
        let cnt = jsonv2::dom_get(root, "count");
        assert(cnt != null);
        if cnt { assert(jsonv2::dom_i64(cnt) == 42); }
        let rat = jsonv2::dom_get(root, "ratio");
        assert(rat != null);
        if rat { assert(jsonv2::dom_f64(rat) == 3.25); }
        let act = jsonv2::dom_get(root, "active");
        assert(act != null);
        if act { assert(jsonv2::dom_bool(act)); }
        let items = jsonv2::dom_get(root, "items");
        assert(items != null);
        if items {
            let second = jsonv2::dom_at(items, 1);
            assert(second != null);
            if second {
                let id2 = jsonv2::dom_get(second, "id");
                let tag2 = jsonv2::dom_get(second, "tag");
                assert(id2 != null && tag2 != null);
                if id2 && tag2 {
                    assert(jsonv2::dom_i64(id2) == 2 && jsonv2::dom_str(tag2) == "plain");
                }
            }
            let first = jsonv2::dom_at(items, 0);
            if first {
                let tag1 = jsonv2::dom_get(first, "tag");
                if tag1 { assert(jsonv2::dom_str(tag1) == "a\nb"); }
            }
        }
    }

    // Malformed JSON rejection in both DOM parsers
    var bad_dom1 = jsonv2::Dom { .. };
    let be1 = jsonv2::dom_parse("{\"a\":1,}", bad_dom1);
    assert(!jsonv2::is_ok(be1));
    var bad_dom2 = jsonv2::Dom { .. };
    let be2 = jsonv2::dom_parse("[1,2,]", bad_dom2);
    assert(!jsonv2::is_ok(be2));
    var bad_dom3 = jsonv2::Dom { .. };
    let be3 = jsonv2::dom_parse("{\"a\":1} trailing", bad_dom3);
    assert(!jsonv2::is_ok(be3));

    // 2. Position-independent Packed DOM (`PackedNode` with `PackedVal..` + `u8[varint]` + `&<u32>?`)
    var pnodes: jsonv2::PackedNode[>..] = [];
    let e2 = jsonv2::parse_packed_dom(doc, pnodes);
    assert(jsonv2::is_ok(e2) && pnodes.len == 14);
    let snap = to_bytes(pnodes);
    // Entire 14-node DOM including all keys, strings, numbers and self-relative links fits in <300 B!
    assert(snap.len < 300);

    // Reload from flat bytes via `from_bytes` — self-relative links verified automatically!
    let restored, rok = from_bytes<jsonv2::PackedNode[>..]>(snap);
    assert(rok && restored.len == pnodes.len);
    let proot = jsonv2::packed_dom_root(restored);
    assert(proot != null);
    if proot {
        let pn = jsonv2::packed_dom_get(proot, "name");
        assert(pn != null);
        if pn { assert(jsonv2::packed_dom_str(pn) == "café"); }
        let pc = jsonv2::packed_dom_get(proot, "count");
        if pc { assert(jsonv2::packed_dom_i64(pc) == 42); }
        let pr = jsonv2::packed_dom_get(proot, "ratio");
        if pr { assert(jsonv2::packed_dom_f64(pr) == 3.25); }
        let pa = jsonv2::packed_dom_get(proot, "active");
        if pa { assert(jsonv2::packed_dom_bool(pa)); }
        let pitems = jsonv2::packed_dom_get(proot, "items");
        assert(pitems != null);
        if pitems {
            let p1 = jsonv2::packed_dom_at(pitems, 1);
            assert(p1 != null);
            if p1 {
                let pt = jsonv2::packed_dom_get(p1, "tag");
                assert(pt != null);
                if pt { assert(jsonv2::packed_dom_str(pt) == "plain"); }
            }
        }
    }

    var bad_pnodes: jsonv2::PackedNode[>..] = [];
    let bp = jsonv2::parse_packed_dom("{\"a\":1,}", bad_pnodes);
    assert(!jsonv2::is_ok(bp));
}

fn main() {
    test_basic_unmarshal_and_marshal();
    test_root_struct_and_raw_value();
    test_strict_v2_policies();
    test_rename_nullable_omit_zero_stringify();
    test_order_handoff_and_ndjson();
    test_parallel_array_and_marshal();
    test_packed_variable_size_structs();
    test_dom_and_packed_dom();
    print("jsonv2 tests passed!");
}
