#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -n "${GOOSE_BIN:-}" ]; then
    GOOSE="$GOOSE_BIN"
elif [ -x "/home/a/repo/github.com/aardappel/goose/build/goose" ]; then
    GOOSE="/home/a/repo/github.com/aardappel/goose/build/goose"
else
    GOOSE="goose"
fi

echo "==> Checking formatting"
"$GOOSE" format --check \
    "$DIR/goosejson.goose" \
    "$DIR/jsontext/"*.goose \
    "$DIR/jsonv2/"*.goose \
    "$DIR/tests/"*.goose

echo "==> Checking & running jsontext tests"
"$GOOSE" check "$DIR/tests/test_jsontext.goose"
"$GOOSE" "$DIR/tests/test_jsontext.goose"

echo "==> Checking & running jsonv2 tests"
"$GOOSE" check "$DIR/tests/test_jsonv2.goose"
"$GOOSE" "$DIR/tests/test_jsonv2.goose"

echo "==> All goosejson tests passed!"
