#!/bin/bash
# Runs real nodes over TCP on this machine: alice <- hub <- bob. Alice and Bob only know the hub, and
# --fixed keeps them from finding each other, except in the last parts.
set -eu
q=$(realpath "${QBTC:-./qbtc}")
d=$(mktemp -d)
cd "$d"
trap 'kill $(jobs -p) 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "$d"' EXIT
fail() { echo "FAIL: $*" >&2; tail -n 15 "$d"/*.log >&2; exit 1; }

# start NAME ARGS...: runs a node and leaves its port in $port and its pid in $pid.
start() {
    local name=$1; shift
    : > "$name.log"
    "$q" "$name" serve "$@" >> "$name.log" 2>&1 &
    pid=$!
    until_true "$name listens" grep -q '^listening' "$name.log"
    port=$(sed -n 's/^listening on [^ ]*:\([0-9]*\),.*/\1/p' "$name.log")
}
until_true() {
    local what=$1; shift
    for _ in $(seq 150); do "$@" >/dev/null 2>&1 && return 0; sleep 0.1; done
    fail "timed out: $what"
}
tip() { "$q" "$1" chain 1 | head -1; }
same() { [ "$(tip "$1")" = "$(tip "$2")" ]; }
height() { tip "$1" | cut -d' ' -f1; }
waiting() { "$q" "$1" chain 1 | grep -q "waiting $2\$"; }
funds() { "$q" "$1" balance | grep -q "spendable $2,"; }

# Runs beside the rest: limits per address. Other addresses than 127.x need a network of our own; without that, only the unit tests cover this.
cat > crowd.sh <<'SH'
set -eu
ip link set lo up; ip addr add 10.1.0.1/32 dev lo; ip addr add 10.1.0.2/32 dev lo
"$1" crowd serve 10.1.0.1:7000 > crowd.log 2>&1 & node=$!
trap 'kill $node; wait $node || true' EXIT
for _ in $(seq 100); do grep -q '^listening' crowd.log && break; sleep 0.1; done
python3 -I - <<'PY'
import socket, time
def call(source):
    s = socket.create_connection(("10.1.0.1", 7000), source_address=(source, 0))
    s.settimeout(0.4)
    return s
def is_open(s):
    try: return s.recv(1) != b""
    except TimeoutError: return True
    except ConnectionError: return False
calls = [call("10.1.0.2") for _ in range(7)]
time.sleep(0.5)
assert [is_open(s) for s in calls].count(True) == 4, "seven calls from one address"
assert is_open(call("10.1.0.1")), "another address still gets in"
for s in calls: s.close()
time.sleep(0.5)
rude = call("10.1.0.2")
rude.sendall(b"GET / HTTP/1.1\r\n\r\n")
assert not is_open(rude), "garbage"
time.sleep(0.5)
assert not is_open(call("10.1.0.2")), "banned after garbage"
assert is_open(call("10.1.0.1")), "a ban hits one address"
PY
SH
crowd=
if unshare -Urn true 2>/dev/null; then unshare -Urn bash crowd.sh "$q" 2> crowd.err & crowd=$!; fi

"$q" alice init > /dev/null
bob=$("$q" bob init)
"$q" alice mine 5 > /dev/null
start hub 0; hub=$port; hub_pid=$pid
start alice 0 --fixed "$hub"
start bob 0 --fixed "$hub"; bob_pid=$pid

until_true "bob gets alice's chain through the hub" same alice bob
[ "$(height bob)" = 5 ] || fail "bob is at height $(height bob)"

"$q" alice send "$bob" 12.5 > /dev/null
until_true "the payment reaches bob while his node runs" waiting bob 1
"$q" bob mine 1 > /dev/null
until_true "bob's block reaches alice" same alice bob
until_true "bob has the money" funds bob 12.50000000
waiting alice 0 || fail "alice still has the mined payment waiting"
echo "ok: blocks and payments travel through a node in the middle"

printf 'GET / HTTP/1.1\r\n\r\n' > "/dev/tcp/127.0.0.1/$hub"
head -c 300000 /dev/urandom > "/dev/tcp/127.0.0.1/$hub" 2>/dev/null || true
until_true "the hub notices garbage" grep -q "doesn't speak qbtc" hub.log
kill -0 "$hub_pid" || fail "garbage killed the hub"
echo "ok: garbage only costs the sender its connection"

# The hub dies without warning; alice and bob mine apart and must agree once it's back.
kill -9 "$hub_pid"; wait "$hub_pid" 2>/dev/null || true
"$q" alice mine 2 > /dev/null
"$q" bob mine 4 > /dev/null
same alice bob && fail "alice and bob should have split"
start hub "$hub"; hub_pid=$pid
until_true "both sides reconnect and settle" same alice bob
[ "$(height alice)" = 10 ] || fail "the longer branch lost: height $(height alice)"
grep -q REORG alice.log || fail "alice never reorganized"
echo "ok: a split heals after kill -9 and a reconnect"

kill -TERM "$bob_pid"; wait "$bob_pid" || fail "bob's node exited with $?"
grep -q '^stopped at height 10' bob.log || fail "bob didn't stop cleanly"

# Two miners at once, on the difficulty the network sets.
start miner1 0 "$hub" 2>/dev/null; kill -TERM "$pid"; wait "$pid"
"$q" miner1 init > /dev/null; "$q" miner2 init > /dev/null
start miner1 0 --mine "$hub"; m1=$pid
start miner2 0 --mine "$hub"; m2=$pid
until_true "both miners find blocks" sh -c "grep -q mined miner1.log && grep -q mined miner2.log"
"$q" alice send "$bob" 1 > /dev/null
until_true "a miner picks up alice's payment" sh -c "grep -hE 'mined .* 2 tx' miner1.log miner2.log"
kill -TERM $m1 $m2; wait $m1 || fail "miner1 failed"; wait $m2 || fail "miner2 failed"
until_true "everyone agrees" sh -c "[ \"\$('$q' alice chain 1 | head -1)\" = \"\$('$q' hub chain 1 | head -1)\" ]"
echo "ok: two miners compete and the network agrees at height $(height hub)"

# Someone on the line between two nodes records everything.
cat > tap.py <<'PY'
import socket, sys, threading
listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
near = listener.accept()[0]
far = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
log = open("tap.bin", "ab", buffering=0)
def pump(a, b):
    while data := a.recv(65536):
        log.write(data)
        b.sendall(data)
threading.Thread(target=pump, args=(near, far), daemon=True).start()
pump(far, near)
PY
python3 -I tap.py "$hub" > tap.port & tap=$!
until_true "the tap listens" test -s tap.port
start carol 0 --fixed "$(cat tap.port)"; carol_pid=$pid
until_true "carol syncs through the tap" same carol hub
"$q" alice send "$bob" 2 > /dev/null
until_true "carol hears of a payment through the tap" waiting carol 1
python3 -I - "$d" <<'PY' || fail "the tap could read the traffic"
import sys
d = sys.argv[1]
tap = open(d + "/tap.bin", "rb").read()
blocks = open(d + "/hub/blocks.dat", "rb").read()
pool = open(d + "/hub/mempool.dat", "rb").read()
assert tap.startswith(b"qbtc-kem1024") and len(tap) > len(blocks), len(tap)
assert b"QBT3" not in tap
# Any 32 bytes of a block or of the payment would do to recognize it.
seen = {tap[i:i + 32] for i in range(len(tap) - 31)}
for data in (blocks, pool):
    assert len(data) > 1000 and not any(data[i:i + 32] in seen for i in range(0, len(data) - 32, 32))
PY
kill -TERM "$carol_pid"; wait "$carol_pid" || fail "carol failed"; kill "$tap" 2>/dev/null || true
echo "ok: a tap on the line records nothing it can read"

# Dave and Erin each know only the hub. They find each other through it, and still do without it.
start dave 0 "$hub"; dave=$port; dave_pid=$pid
until_true "dave meets the hub" grep -q "^peer 127.0.0.1:$hub connected" dave.log
start erin 0 "$hub"; erin_pid=$pid
until_true "erin finds dave" grep -q "^peer 127.0.0.1:$dave connected" erin.log
until_true "erin remembers dave" grep -qx "127.0.0.1:$dave" erin/peers.dat
kill -9 "$hub_pid"; wait "$hub_pid" 2>/dev/null || true
kill -TERM "$erin_pid"; wait "$erin_pid" || fail "erin failed"
: > erin.log
start erin 0; erin_pid=$pid
until_true "erin comes back to dave from memory alone" grep -q "^peer 127.0.0.1:$dave connected" erin.log
"$q" dave init > /dev/null; "$q" dave mine 1 > /dev/null
until_true "dave's block reaches erin without the hub" same dave erin
echo "ok: nodes find each other and remember it"

if [ -z "$crowd" ]; then
    echo "skipped: limits per address (no network namespaces here)"
else
    wait "$crowd" || { cat crowd.err crowd.log >&2; fail "limits per address"; }
    echo "ok: one address gets four connections, and none after sending garbage"
fi
