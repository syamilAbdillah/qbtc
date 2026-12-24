#!/bin/sh
# Alice pays Bob, then undoes the payment by secretly mining a branch with more work.
set -eu
q=${QBTC:-./qbtc}
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
step() { printf '\n== %s\n' "$*"; }

step "Alice and Bob each run a node; Alice mines 5 blocks and Bob syncs"
alice=$("$q" "$d/alice" init)
bob=$("$q" "$d/bob" init)
"$q" "$d/alice" mine 5
"$q" "$d/bob" sync "$d/alice"

step "Alice copies her node to mine in secret later"
cp -r "$d/alice" "$d/secret"

step "Alice pays Bob 30; Bob's node picks it up and mines it"
"$q" "$d/alice" send "$bob" 30
"$q" "$d/bob" sync "$d/alice"
"$q" "$d/bob" mine 1
"$q" "$d/bob" balance

step "In secret, Alice spends the same coins on herself and mines 3 blocks"
"$q" "$d/secret" send "$alice" 40
"$q" "$d/secret" mine 3

step "Alice releases her branch; Bob's node follows the most work"
"$q" "$d/bob" sync "$d/secret"
"$q" "$d/bob" balance
"$q" "$d/bob" chain 4
