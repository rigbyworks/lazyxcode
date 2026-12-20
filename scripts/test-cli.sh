#!/usr/bin/env bash
set -euo pipefail
binary_dir="$(swift build --show-bin-path)"
executable="$binary_dir/lazyxcode"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
cd "$work_dir"
"$executable" --help | grep -q 'Usage: lazyxcode'
"$executable" --version | grep -q '^lazyxcode '
"$executable" --snapshot | grep -q 'Example.xcworkspace'
"$executable" --help | grep -q 'lazyxcode cache'
"$executable" --help | grep -q 'lazyxcode build | run | test'
"$executable" test --help | grep -q -- '--only <test>'
"$executable" analyze --help | grep -q 'new, unchanged, or resolved'
"$executable" --help | grep -q 'lazyxcode last'
"$executable" logs --help | grep -q -- '--follow'
"$executable" logs --help | grep -q -- '--unified'
"$executable" screenshot --help | grep -q -- '--clean'
"$executable" --help | grep -q 'lazyxcode mcp'
"$executable" destinations --help | grep -q -- '--scheme <name>'
"$executable" --help | grep -q 'lazyxcode settings'
"$executable" settings --help | grep -q -- '--filter <text>'
"$executable" mcp --help | grep -q 'claude mcp add lazyxcode'
"$executable" build --help | grep -q -- '--standalone'
"$executable" test --help | grep -q -- '--watch'
"$executable" --help | grep -q 'lazyxcode lsp setup'
"$executable" lsp --help | grep -q 'add it to .gitignore'
"$executable" bsp --help | grep -q 'Usage: lazyxcode bsp'
export XDG_CACHE_HOME="$work_dir/cache" XDG_STATE_HOME="$work_dir/state"
# Only protocol messages on stdout, one JSON-RPC response per request.
printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"schemes"}}' |
    "$executable" mcp > mcp.jsonl 2> mcp-errors.txt
test "$(wc -l < mcp.jsonl | tr -d ' ')" = 3
python3 - mcp.jsonl <<'PYTHON'
import json, sys
messages = [json.loads(line) for line in open(sys.argv[1])]
assert [message["id"] for message in messages] == [1, 2, 3], messages
assert messages[0]["result"]["serverInfo"]["name"] == "lazyxcode"
names = [tool["name"] for tool in messages[1]["result"]["tools"]]
assert names == ["build", "run", "test", "last", "activities", "schemes", "destinations"], names
assert messages[2]["result"]["isError"] is True
assert messages[2]["result"]["structuredContent"]["status"] == "usage_error"
PYTHON
grep -q 'no .xcworkspace or .xcodeproj' mcp-errors.txt
"$executable" cache status | grep -q 'DerivedData in'
"$executable" cache prune | grep -q 'Nothing to remove'
"$executable" cache clear --all | grep -q 'No DerivedData to clear'
set +e
"$executable" --invalid > invalid.txt 2>&1
invalid_status=$?
"$executable" > empty.txt 2>&1
empty_status=$?
"$executable" cache clear > cache-clear.txt 2>&1
cache_clear_status=$?
"$executable" cache bogus > cache-bogus.txt 2>&1
cache_bogus_status=$?
"$executable" build > build-empty.txt 2>&1
build_empty_status=$?
"$executable" run --json > run-empty.json 2>&1
run_empty_status=$?
"$executable" build --only AppTests > build-only.txt 2>&1
build_only_status=$?
"$executable" build --watch > build-watch-empty.txt 2>&1
build_watch_empty_status=$?
"$executable" run --watch > run-watch.txt 2>&1
run_watch_status=$?
"$executable" test --watch --json > test-watch-json.txt 2>&1
test_watch_json_status=$?
"$executable" last --json > last-empty.json 2>&1
last_empty_status=$?
"$executable" logs --bogus > logs-bogus.txt 2>&1
logs_bogus_status=$?
set -e
test "$invalid_status" = 2
test "$empty_status" = 1
test "$cache_clear_status" = 1
test "$cache_bogus_status" = 2
grep -q 'clear --all' cache-clear.txt
grep -q 'unknown argument' invalid.txt
grep -q 'no .xcworkspace or .xcodeproj' empty.txt
test "$build_empty_status" = 2
test "$run_empty_status" = 2
test "$build_only_status" = 2
grep -q 'No .xcworkspace or .xcodeproj' build-empty.txt
grep -q '"status" : "usage_error"' run-empty.json
grep -q -- '--only applies to lazyxcode test' build-only.txt
test "$build_watch_empty_status" = 2
grep -q 'No .xcworkspace or .xcodeproj' build-watch-empty.txt
test "$run_watch_status" = 2
grep -q -- '--watch applies to lazyxcode build and test' run-watch.txt
test "$test_watch_json_status" = 2
grep -q -- "--watch can't be combined with --json" test-watch-json.txt
test "$last_empty_status" = 2
grep -q '"status" : "usage_error"' last-empty.json
test "$logs_bogus_status" = 2
grep -q 'unknown option --bogus' logs-bogus.txt
