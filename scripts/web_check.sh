#!/usr/bin/env bash
# The playground runs the reference model compiled to JavaScript, where OCaml's integers are 32
# bits wide instead of 63. This builds the model both ways (hw/web/core), writes test cases with
# the native build's result (hw/web/check/web_check.ml: every firmware, and random programs with
# random fabric configurations and 32-bit CRC settings), runs them in the JavaScript build and
# compares the two, pin by pin and cycle by cycle (through an MD5 of each run).
# usage: bash scripts/web_check.sh [number of random programs, default 300]   (needs node)
set -e
cd "$(dirname "$0")/../hw"
n=${1:-300}
dune build --profile release ./web/pemu_web.bc.js ./web/check/web_check.exe
out=$(mktemp -d)
./_build/default/web/check/web_check.exe firmware "$n" > "$out/cases.jsonl"
echo "$(wc -l < "$out/cases.jsonl") cases written by the native build"
node web/check/check.js _build/default/web/pemu_web.bc.js "$out/cases.jsonl"
