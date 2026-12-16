#!/bin/bash
# Runs setup.sh's helpers against the shared fixtures in test/fixtures. macOS only (needs osascript).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FIX="$ROOT/test/fixtures"
export DOMO_MCP_SETUP_LIB=1
# shellcheck source=setup.sh
source "$ROOT/setup.sh"
set +e

PASS=0 FAIL=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

ok() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$(diff <(printf '%s\n' "$3") <(printf '%s\n' "$2"))"; fi; }
kinds() { awk -F '\t' '{ print ($1 == "backup" || $1 == "comments") ? $1 : $1 " " $2 }'; }

echo "normalize_host / host_suffix"
for pair in "acme|acme.domo.com|acme" "ACME.domo.com|acme.domo.com|acme" "https://acme.domo.com/page/1?x=y|acme.domo.com|acme" \
	"domo.demo.domo.com|domo.demo.domo.com|domo-demo" "https://x.domo.com:443/|x.domo.com|x"; do
	IFS='|' read -r input host suffix <<<"$pair"
	got=$(normalize_host "$input")
	check "$input -> $host" "$got" "$host"
	check "$host suffix -> $suffix" "$(host_suffix "$got")" "$suffix"
done
if (normalize_host 'bad host!' >/dev/null 2>&1); then bad "rejects 'bad host!'"; else ok "rejects 'bad host!'"; fi

echo "merge"
for dir in "$FIX"/merge/*/; do
	name=$(basename "$dir")
	read -r key style <"$dir/case"
	servers="$FIX/merge/servers.tsv"
	[ -f "$dir/servers.tsv" ] && servers="$dir/servers.tsv"
	file="$TMP/merge-$name/config.json"
	mkdir -p "$(dirname "$file")"
	[ -f "$dir/input.json" ] && cp "$dir/input.json" "$file"

	js merge "$file" "$key" "$style" 0 dry "$servers" >/dev/null
	if [ -f "$dir/input.json" ]; then check "$name: dry run leaves the file alone" "$(cat "$file")" "$(cat "$dir/input.json")"
	else check "$name: dry run creates nothing" "$([ -e "$file" ] && echo exists || echo absent)" absent; fi

	out=$(js merge "$file" "$key" "$style" 1 t1 "$servers")
	check "$name: results" "$(printf '%s\n' "$out" | kinds)" "$(cat "$dir/expected.txt")"
	check "$name: file" "$(cat "$file")" "$(cat "$dir/expected.json")"
	if grep -q '^backup$' "$dir/expected.txt"; then
		check "$name: backup is the original" "$(cat "$file.bak-t1" 2>/dev/null)" "$(cat "$dir/input.json")"
	fi

	again=$(js merge "$file" "$key" "$style" 1 t2 "$servers" | kinds)
	check "$name: second run adds nothing" "$(printf '%s\n' "$again" | grep -c '^added')" 0
	check "$name: second run leaves the file alone" "$(cat "$file")" "$(cat "$dir/expected.json")"
done

echo "remove"
for dir in "$FIX"/remove/*/; do
	name=$(basename "$dir")
	read -r key host suffix only <"$dir/case"
	[ "${only:-}" = old ] && old=1 || old=0
	file="$TMP/remove-$name/config.json"
	mkdir -p "$(dirname "$file")"
	cp "$dir/input.json" "$file"
	out=$(js remove "$file" "$key" "$host" "$suffix" 1 t1 "$old")
	check "$name: results" "$(printf '%s\n' "$out" | kinds)" "$(cat "$dir/expected.txt")"
	check "$name: file" "$(cat "$file")" "$(cat "$dir/expected.json")"
	check "$name: missing file is fine" "$(js remove "$TMP/none.json" "$key" "$host" "$suffix" 1 t1 "$old")" ""
	js merge "$file" "$key" type-url 1 t1 "$FIX/merge/servers.tsv" >/dev/null
	check "$name: a second save in the same run keeps the original backup" "$(cat "$file.bak-t1")" "$(cat "$dir/input.json")"
done

echo "discovery naming"
for c in 0 1; do
	js candidates "$FIX/naming/catalog" "$ROOT/toolkits.json" "$c" >"$TMP/cand"
	js toolcounts "$FIX/naming/probe" >"$TMP/counts"
	check "include custom = $c" "$(js servers "$TMP/cand" "$TMP/counts" "$ROOT/toolkits.json" acme.domo.com acme)" "$(cat "$FIX/naming/expected-custom-$c.tsv")"
done
js candidates "$FIX/knowhow/catalog" "$ROOT/toolkits.json" 1 >"$TMP/cand"
js toolcounts "$FIX/knowhow/probe" >"$TMP/counts"
check "include custom names know-how" "$(js servers "$TMP/cand" "$TMP/counts" "$ROOT/toolkits.json" acme.domo.com acme)" "$(cat "$FIX/knowhow/expected-custom-1.tsv")"

echo "--toolkits"
for dir in "$FIX"/request/*/; do
	name=$(basename "$dir")
	read -r fixture request <"$dir/case"
	js candidates "$FIX/$fixture/catalog" "$ROOT/toolkits.json" 0 "$request" >"$TMP/cand"
	check "$name: probes only what was asked for" "$(cut -f1 "$TMP/cand")" "$(cat "$dir/candidates.txt")"
	js toolcounts "$FIX/$fixture/probe" >"$TMP/counts"
	check "$name: servers and notes" "$(js servers "$TMP/cand" "$TMP/counts" "$ROOT/toolkits.json" acme.domo.com acme "$request")" "$(cat "$dir/expected.tsv")"
done

echo "know-how removal"
dir="$FIX/knowhow/remove"
read -r key host suffix <"$dir/case"
file="$TMP/knowhow/config.json"
mkdir -p "$(dirname "$file")"
cp "$dir/input.json" "$file"
check "dry run finds them" "$(js knowhow "$file" "$key" "$host" "$suffix" "$ROOT/toolkits.json" 0 t1 | kinds)" "$(grep -v '^backup$' "$dir/expected.txt")"
check "dry run leaves the file alone" "$(cat "$file")" "$(cat "$dir/input.json")"
check "results" "$(js knowhow "$file" "$key" "$host" "$suffix" "$ROOT/toolkits.json" 1 t1 | kinds)" "$(cat "$dir/expected.txt")"
check "file" "$(cat "$file")" "$(cat "$dir/expected.json")"
echo "sign-in callback"
printf 'GET /callback?code=a%%2Fb&state=s1 HTTP/1.1\r\n' >"$TMP/cb"
check "code and state" "$(js callback "$TMP/cb")" "$(printf 'ok\ta/b\ts1')"
printf 'GET /callback?error=access_denied&error_description=User+said+no HTTP/1.1\r\n' >"$TMP/cb"
check "error" "$(js callback "$TMP/cb")" "$(printf 'error\taccess_denied: User said no')"

echo "client menu"
check "Enter picks copilot" "$(client_choice '')" copilot
check "numbers and names" "$(client_choice '4, 2 Antigravity')" "claude-code vscode antigravity"
if (client_choice '6' >/dev/null 2>&1); then bad "rejects 6"; else ok "rejects 6"; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
