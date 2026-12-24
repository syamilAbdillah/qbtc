#!/bin/sh
# Checks the wallet's one-time key rules against the real binary.
set -eu
q=${QBTC:-./qbtc}
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Two coins paid to the same one-time address are both needed by this payment, but the wallet
#    must refuse to sign a second message with that key, leaving its state untouched.
a=$("$q" "$d/a" init)
"$q" "$d/a" mine 5 >/dev/null
one=$("$q" "$d/a" fresh | head -1)
"$q" "$d/a" send "$one" 10 >/dev/null
"$q" "$d/a" mine 1 >/dev/null
"$q" "$d/a" send "$one" 20 >/dev/null
"$q" "$d/a" mine 1 >/dev/null
before=$("$q" "$d/a" balance)
state_before=$(sha256sum "$d/a/wallet.dat" | cut -d' ' -f1)
if "$q" "$d/a" send "$a" 240 >"$d/out" 2>&1; then fail "spent two coins of one WOTS+ key"; fi
grep -q "one-time key already signed" "$d/out" || fail "unexpected error: $(cat "$d/out")"
[ "$before" = "$("$q" "$d/a" balance)" ] || fail "failed send changed the balance"
[ "$state_before" = "$(sha256sum "$d/a/wallet.dat" | cut -d' ' -f1)" ] || fail "failed send changed wallet.dat"

# 2. Two concurrent sends with a single spendable coin: one wins, the other finds no coin, and
#    the node never sees two conflicting transactions or a reused key.
b=$("$q" "$d/b" init)
c=$("$q" "$d/c" init)
"$q" "$d/w" init >/dev/null
"$q" "$d/w" mine 3 >/dev/null
("$q" "$d/w" send "$b" 10 >"$d/one" 2>&1; echo "exit=$?" >>"$d/one") &
("$q" "$d/w" send "$c" 20 >"$d/two" 2>&1; echo "exit=$?" >>"$d/two") &
wait
ok=$(grep -c '^exit=0$' "$d/one" "$d/two" | awk -F: '{s+=$2} END {print s}')
[ "$ok" = "1" ] || fail "expected exactly one successful send, got $ok"
"$q" "$d/w" mine 1 >/dev/null
n=$("$q" "$d/w" chain 1 | sed -n 's/^4 .* \([0-9]*\) tx .*/\1/p')
[ "$n" = "2" ] || fail "block should hold only the coinbase and one payment, got $n transactions"
echo "ok: one-time keys refuse reuse and concurrent sends serialize"
