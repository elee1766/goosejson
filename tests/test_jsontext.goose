// Tests for jsontext syntax layer: Decoder, Encoder, PeekKind, ReadValue, SkipValue,
// RFC 6901 JSON Pointer errors, compact/indent/canonicalize (RFC 8785), UTF-8 & surrogates.
import std;
import goosejson from "..";

fn test_token_stream() {
    let input = " { \"a\" : [ 1 , -2 , 3.5 , true , false , null , \"hi\\n\\u0041\\uD83D\\uDE00\" ] } ";
    var cls: u8[>..] = [];
    var dec = jsontext::Decoder { src: input, cls: cls, .. };

    assert(jsontext::peek_kind(dec) == jsontext::Kind.BeginObject);
    let t0, ok0 = jsontext::read_token(dec);
    assert(ok0 && jsontext::token_kind(t0) == jsontext::Kind.BeginObject);
    assert(jsontext::stack_depth(dec) == 1);

    assert(jsontext::peek_kind(dec) == jsontext::Kind.String);
    let t1, ok1 = jsontext::read_token(dec);
    assert(ok1 && jsontext::token_kind(t1) == jsontext::Kind.String);

    assert(jsontext::peek_kind(dec) == jsontext::Kind.BeginArray);
    let t2, ok2 = jsontext::read_token(dec);
    assert(ok2 && jsontext::token_kind(t2) == jsontext::Kind.BeginArray);
    assert(jsontext::stack_depth(dec) == 2);

    let v1, ok3 = jsontext::read_int(dec);
    assert(ok3 && v1 == 1);
    let v2, ok4 = jsontext::read_int(dec);
    assert(ok4 && v2 == -2);
    let v3, ok5 = jsontext::read_float(dec);
    assert(ok5 && v3 == 3.5);
    let v4, ok6 = jsontext::read_bool(dec);
    assert(ok6 && v4);
    let v5, ok7 = jsontext::read_bool(dec);
    assert(ok7 && !v5);
    assert(jsontext::read_null(dec));

    let ss, sl, sesc, ok8 = jsontext::read_string_span(dec);
    assert(ok8 && sesc);
    var unesc: u8[>..] = [];
    assert(jsontext::unescape_into(input[ss..ss + sl], unesc, sesc));
    assert(unesc == "hi\nA\xF0\x9F\x98\x80");

    assert(jsontext::peek_kind(dec) == jsontext::Kind.EndArray);
    let t_ea, ok9 = jsontext::read_token(dec);
    assert(ok9 && jsontext::token_kind(t_ea) == jsontext::Kind.EndArray);

    assert(jsontext::peek_kind(dec) == jsontext::Kind.EndObject);
    let t_eo, ok10 = jsontext::read_token(dec);
    assert(ok10 && jsontext::token_kind(t_eo) == jsontext::Kind.EndObject);
    assert(jsontext::finish(dec));
}

fn test_read_value_and_pointer() {
    let input = "{\"users\":[{\"id\":1},{\"id\":\"oops\",\"nested\":{\"x\":[1,2]}}]}";
    var cls: u8[>..] = [];
    var dec = jsontext::Decoder { src: input, cls: cls, .. };

    assert(jsontext::begin_object(dec));
    let ks, kl, _, more = jsontext::next_member(dec);
    assert(more && input[ks..ks + kl] == "users");
    assert(jsontext::begin_array(dec));

    // Read first element as raw value
    assert(jsontext::has_next_element(dec));
    let raw0, ok0 = jsontext::read_value(dec);
    assert(ok0 && raw0 == "{\"id\":1}");

    // Dive into second element and trigger an error to check RFC 6901 pointer "/users/1/id"
    assert(jsontext::has_next_element(dec));
    assert(jsontext::begin_object(dec));
    let ks2, kl2, _, more2 = jsontext::next_member(dec);
    assert(more2 && input[ks2..ks2 + kl2] == "id");
    let _, ok_int = jsontext::read_int(dec);
    assert(!ok_int && !dec.err.ok);
    assert(dec.err.pointer == "/users/1/id");
}

fn test_validation_and_formatting() {
    // Valid RFC 8259 inputs
    assert(jsontext::is_valid("null"));
    assert(jsontext::is_valid("0"));
    assert(jsontext::is_valid("-0.5e+2"));
    assert(jsontext::is_valid("{\"a\":[1,true,false,null,\"\\uD83D\\uDE00\"]}"));

    // Invalid inputs (trailing comma, leading zero, lone surrogate, raw control char, trailing data)
    assert(!jsontext::is_valid(""));
    assert(!jsontext::is_valid("01"));
    assert(!jsontext::is_valid("{\"a\":1,}"));
    assert(!jsontext::is_valid("[1,2,]"));
    assert(!jsontext::is_valid("\"\\uD800\""));
    assert(!jsontext::is_valid("\"a\nb\""));
    assert(!jsontext::is_valid("1 2"));
    assert(!jsontext::is_valid("{\"a\":1"));

    // Compact & indent
    var out: u8[>..] = [];
    let ce = jsontext::compact(" { \"b\" : [ 1 , 2 ] , \"a\" : true } ", out);
    assert(ce.ok && out == "{\"b\":[1,2],\"a\":true}");

    out.clear();
    let ie = jsontext::indent("{\"a\":[1,2]}", out, "", "  ");
    assert(ie.ok && out == "{\n  \"a\": [\n    1,\n    2\n  ]\n}");

    // Canonicalize (RFC 8785 JCS): sorts keys and rejects duplicates
    out.clear();
    let ke = jsontext::canonicalize("{\"z\":1,\"a\":{\"d\":2.0,\"b\":-0.0,\"c\":\"hi\"}}", out);
    assert(ke.ok && out == "{\"a\":{\"b\":-0,\"c\":\"hi\",\"d\":2},\"z\":1}");

    out.clear();
    let dup = jsontext::canonicalize("{\"a\":1,\"\\u0061\":2}", out);
    assert(!dup.ok);
}

fn test_encoder_and_html_escape() {
    var out: u8[>..] = [];
    var enc = jsontext::Encoder {
        out:  out,
        opts: jsontext::Options { escape_for_html: true, .. },
        ..
    };
    assert(jsontext::write_begin_object(enc));
    assert(jsontext::write_string(enc, "html"));
    assert(jsontext::write_string(enc, "<script>&</script>"));
    assert(jsontext::write_string(enc, "nums"));
    assert(jsontext::write_begin_array(enc));
    assert(jsontext::write_int(enc, -42));
    assert(jsontext::write_float(enc, 3.14159));
    assert(jsontext::write_end_array(enc));
    assert(jsontext::write_end_object(enc));
    assert(out == "{\"html\":\"\\u003cscript\\u003e\\u0026\\u003c/script\\u003e\",\"nums\":[-42,3.14159]}");

    // Encoder rejects invalid sequence (value in object key position)
    var bad_out: u8[>..] = [];
    var bad_enc = jsontext::Encoder { out: bad_out, .. };
    assert(jsontext::write_begin_object(bad_enc));
    assert(!jsontext::write_int(bad_enc, 1));
    assert(!bad_enc.err.ok);
}

fn test_float_formatting_edge_cases() {
    var out: u8[>..] = [];
    // Verify exact 1..4 decimal fast path, integer fast path, and Ryu fallback agree on shortest round-trip
    let cases: f64[20] = [
        0.0, -0.0, 1.0, -42.0, 0.1, 0.2, 0.3, 0.25, -0.25,
        0.0001, 0.00005, 0.00001, 1.0000000000000002,
        999999999.9999, -999999999.9999, 1000000000.0001,
        1e16, 1e-6, 1e-300, 1.7976931348623157e+308,
    ];
    let want: (const u8[:])[20] = [
        "0", "-0", "1", "-42", "0.1", "0.2", "0.3", "0.25", "-0.25",
        "0.0001", "0.00005", "0.00001", "1.0000000000000002",
        "999999999.9999", "-999999999.9999", "1000000000.0001",
        "1e16", "1e-6", "1e-300", "1.7976931348623157e308",
    ];
    for i in 20 {
        out.clear();
        jsontext::append_float(out, cases[i]);
        assert(out == want[i]);
        let parsed, ok = parse_flt(out);
        assert(ok && parsed == cases[i]);
    }
}

fn test_simd_large_input() {
    // Exercise >= 128 byte SIMD scan path with whitespace & escapes
    var buf: u8[>..] = [];
    buf.append("{\"items\":[");
    for i in 30 {
        if i > 0 { buf.push(','); }
        format(buf, "{\"k\":\"val_", i, "\",\"n\":", i, "}");
    }
    buf.append("]}");
    assert(buf.len > 256);
    assert(jsontext::is_valid(buf));

    // Exercise stack-chunked `simd for` string & whitespace scanning across 64/256-byte chunk boundaries
    var long_str: u8[>..] = [];
    for _ in 320 { long_str.push('a'); }
    var doc: u8[>..] = [];
    for _ in 140 { doc.push(' '); }
    doc.push('"');
    doc.append(long_str);
    doc.push('"');
    for _ in 140 { doc.push('\n'); }
    assert(jsontext::is_valid(doc));

    // Encode & decode long strings with escape/UTF-8 right at boundary offsets (63, 64, 255, 256, 257)
    let offs: i64[5] = [63, 64, 255, 256, 257];
    for off in offs {
        var s: u8[>..] = [];
        for i in 320 {
            if i == off { s.push('"'); } else { s.push('x'); }
        }
        var enc_out: u8[>..] = [];
        var enc = jsontext::Encoder { out: enc_out, .. };
        assert(jsontext::write_string(enc, s));
        assert(jsontext::is_valid(enc_out));

        var dec = jsontext::Decoder { src: enc_out, cls: "", .. };
        let st, ln, esc, ok = jsontext::read_string_span(dec);
        assert(ok && esc);
        var round: u8[>..] = [];
        assert(jsontext::unescape_into(enc_out[st..st + ln], round, esc));
        assert(round == s);
    }
}

fn test_mask_block_boundaries() {
    // 1. Backslash runs of length 1, 2, 3, 63, 64, 65 crossing 64-byte boundaries inside objects
    let run_lens: i64[6] = [1, 2, 3, 63, 64, 65];
    for p in 60..66 {
        for rlen in run_lens {
            var doc: u8[>..] = [];
            doc.append("{\"k\":\"");
            for _ in p { doc.push('a'); }
            for _ in rlen { doc.push('\\'); }
            if rlen % 2 == 1 {
                // Odd run escapes the following quote -> string continues, then closes cleanly
                doc.append("\"ok\"}");
            } else {
                // Even run does NOT escape the following 'x' -> valid string
                doc.append("x\"}");
            }
            assert(jsontext::is_valid(doc));

            // Invalid escape after even-length run (`\\` followed by `\q`)
            var bad: u8[>..] = [];
            bad.append("{\"k\":\"");
            for _ in p { bad.push('a'); }
            for _ in rlen { bad.push('\\'); }
            if rlen % 2 == 0 {
                bad.append("\\q\"}");
                assert(!jsontext::is_valid(bad));
            }
        }
    }

    // 2. Surrogate pairs and UTF-8 sequences crossing 64-byte block boundary
    for p in 56..68 {
        var ok_sur: u8[>..] = [];
        ok_sur.append("{\"s\":\"");
        for _ in p { ok_sur.push('x'); }
        ok_sur.append("\\uD83D\\uDE00\"}");
        assert(jsontext::is_valid(ok_sur));

        var bad_sur: u8[>..] = [];
        bad_sur.append("{\"s\":\"");
        for _ in p { bad_sur.push('x'); }
        bad_sur.append("\\uD83D\"}");
        assert(!jsontext::is_valid(bad_sur));

        var ok_utf8: u8[>..] = [];
        ok_utf8.append("{\"u\":\"");
        for _ in p { ok_utf8.push('x'); }
        ok_utf8.append("\xF0\x9F\x9A\x80\"}");
        assert(jsontext::is_valid(ok_utf8));

        var bad_utf8: u8[>..] = [];
        bad_utf8.append("{\"u\":\"");
        for _ in p { bad_utf8.push('x'); }
        bad_utf8.append("\xF0\x9F\"}");
        assert(!jsontext::is_valid(bad_utf8));
    }

    // 3. Numbers straddling 64-byte boundary (valid vs trailing garbage)
    for p in 55..66 {
        var ok_num: u8[>..] = [];
        ok_num.append("{\"p\":\"");
        for _ in p { ok_num.push('z'); }
        ok_num.append("\",\"n\":1234567890}");
        assert(jsontext::is_valid(ok_num));

        var bad_num: u8[>..] = [];
        bad_num.append("{\"p\":\"");
        for _ in p { bad_num.push('z'); }
        bad_num.append("\",\"n\":12345abc}");
        assert(!jsontext::is_valid(bad_num));
    }

    // 4. Container ending mid-block must not falsely trigger on bytes belonging to outer document
    var multi: u8[>..] = [];
    multi.append("{\"a\":1}\x00");
    let end = jsontext::skip_container_masked(multi, 0, 128, 0, true);
    assert(end == 7);
    assert(!jsontext::is_valid(multi));
}

fn main() {
    test_token_stream();
    test_read_value_and_pointer();
    test_validation_and_formatting();
    test_encoder_and_html_escape();
    test_float_formatting_edge_cases();
    test_simd_large_input();
    test_mask_block_boundaries();
    print("jsontext tests passed!");
}
