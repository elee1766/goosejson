// Unit tests for linkless single-array JSON tree DOM (`json::Value..` / `json::Member`).
import std;
import goosejson from "..";

struct EventP {
    id:      i64,
    name:    u8[varint],
    payload: json::Value..,
}

fn test_tree_value_one_array() {
    let doc = "{\"name\":\"caf\\u00e9\",\"count\":42,\"ratio\":3.25,\"active\":true,\"nil\":null,\"items\":[{\"id\":1,\"tag\":\"a\\nb\"},{\"id\":2,\"tag\":\"plain\"}]}";

    // 1. Parse into linkless single-array tree (`Value..[>..]`)
    var docs: json::Value..[>..] = [];
    let e = json::parse_tree(doc, docs);
    assert(json::is_ok(e) && docs.len == 1);
    let snap = to_bytes(docs);

    // Compare footprint directly against `PackedNode` (zero 8B links + zero empty keys on array elems!)
    var pnodes: json::PackedNode[>..] = [];
    let pe = json::parse_packed_dom(doc, pnodes);
    assert(json::is_ok(pe));
    let psnap = to_bytes(pnodes);
    print("  14-node doc footprint: Value..=", snap.len, " B vs PackedNode=", psnap.len, " B");
    assert(snap.len < psnap.len);

    // Verified zero-link binary reload + built-in structural equality `==`
    let restored, rok = from_bytes<json::Value..[>..]>(snap);
    assert(rok && restored == docs);

    let root = json::tree_root(restored);
    assert(root != null);
    if root {
        let nm = json::val_get(root, "name");
        assert(nm != null);
        if nm { assert(json::val_str(nm) == "café"); }
        let cnt = json::val_get(root, "count");
        if cnt { assert(json::val_i64(cnt) == 42); }
        let rat = json::val_get(root, "ratio");
        if rat { assert(json::val_f64(rat) == 3.25); }
        let act = json::val_get(root, "active");
        if act { assert(json::val_bool(act)); }
        let items = json::val_get(root, "items");
        assert(items != null);
        if items {
            assert(json::val_len(items) == 2);
            let i0 = json::val_at(items, 0);
            if i0 {
                let t0 = json::val_get(i0, "tag");
                if t0 { assert(json::val_str(t0) == "a\nb"); }
            }
            let i1 = json::val_at(items, 1);
            if i1 {
                let t1 = json::val_get(i1, "tag");
                if t1 { assert(json::val_str(t1) == "plain"); }
                // Whole-subtree `copy`
                var sub_docs: json::Value..[>..] = [];
                sub_docs.push(copy(i1));
                let sub = json::tree_root(sub_docs);
                if sub {
                    let st = json::val_get(sub, "tag");
                    if st { assert(json::val_str(st) == "plain"); }
                }
            }
        }

        // Round-trip marshal (compact + pretty) -> parse_tree -> structural `==`
        var compact_out: u8[>..] = [];
        let me1 = json::marshal_value(root, compact_out);
        assert(json::is_ok(me1));
        var rt_docs: json::Value..[>..] = [];
        let re1 = json::parse_tree(compact_out, rt_docs);
        assert(json::is_ok(re1));
        assert(rt_docs == docs);

        var pretty_out: u8[>..] = [];
        let popts = json::Options { text: jsontext::Options { multiline: true, indent: "  ", .. }, .. };
        let me2 = json::marshal_value(root, pretty_out, popts);
        assert(json::is_ok(me2));
        var rt_pretty: json::Value..[>..] = [];
        let re2 = json::parse_tree(pretty_out, rt_pretty);
        assert(json::is_ok(re2));
        assert(rt_pretty == docs);
    }

    // 2. Escaped key + escaped value in the same Member (validates scratch reuse order!)
    let esc_doc = "{\"k\\u00e9y\":\"v\\u00e9l\",\"arr\":[1,true,null,-3.5]}";
    let ev, ee = json::parse_value(esc_doc);
    assert(json::is_ok(ee));
    let ek = json::val_get(ev, "kéy");
    assert(ek != null);
    if ek { assert(json::val_str(ek) == "vél"); }

    // 3. Error handling (syntax errors, trailing tokens, max_depth)
    var bad: json::Value..[>..] = [];
    let eb1 = json::parse_tree("{\"a\":1,}", bad);
    assert(!json::is_ok(eb1) && bad.len == 0);
    let eb2 = json::parse_tree("[1,2,]", bad);
    assert(!json::is_ok(eb2) && bad.len == 0);
    let eb3 = json::parse_tree("{\"a\":1} trailing", bad);
    assert(!json::is_ok(eb3) && bad.len == 0);
    let shallow = jsontext::Options { max_depth: 2, .. };
    let eb4 = json::parse_tree("[[[1]]]", bad, shallow);
    assert(!json::is_ok(eb4) && bad.len == 0);

    // 4. Embedded dynamic `json::Value..` inside a typed packed struct!
    let ev_json = "[{\"id\":7,\"name\":\"swap\",\"payload\":{\"pool\":\"ETH/USDC\",\"amounts\":[100,200]}},{\"id\":8,\"name\":\"ping\",\"payload\":null}]";
    var events: EventP[>..] = [];
    let eev = json::unmarshal_packed_array<EventP>(ev_json, events);
    assert(json::is_ok(eev));
    assert(events.len == 2);
    let ev_snap = to_bytes(events);
    let ev_back, ev_ok = from_bytes<EventP[>..]>(ev_snap);
    assert(ev_ok && ev_back == events);
    var seen: i64 = 0;
    for e0 in ev_back {
        if seen == 0 {
            assert(e0.id == 7 && e0.name == "swap");
            let pool = json::val_get(e0.payload, "pool");
            assert(pool != null);
            if pool { assert(json::val_str(pool) == "ETH/USDC"); }
            let amts = json::val_get(e0.payload, "amounts");
            assert(amts != null);
            if amts {
                let a1 = json::val_at(amts, 1);
                if a1 { assert(json::val_i64(a1) == 200); }
            }
        } else {
            assert(e0.id == 8 && e0.name == "ping");
            match e0.payload { Null => {}, _ => { assert(false); } }
        }
        seen += 1;
    }
}

fn main() {
    test_tree_value_one_array();
    print("tree tests passed!");
}
