#!/bin/bash
# Exercises bin/fix-screen-sharing against a pretend route table.
# Every command that reads or changes the network is a stand-in on PATH, so
# this never touches the real network. All addresses here are made up.
set -uo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/bin/fix-screen-sharing"
work="$(mktemp -d -t fix-screen-sharing-test)"
trap 'rm -rf "$work"' EXIT
fake="$work/fake"; mkdir "$fake"
export STATE="$work/state"; mkdir "$STATE"

cat > "$fake/tailscale" <<'F'
#!/bin/bash
[ -s "$STATE/address" ] || exit 1
cat "$STATE/address"
F
cat > "$fake/ifconfig" <<'F'
#!/bin/bash
cat "$STATE/interfaces"
F
cat > "$fake/netstat" <<'F'
#!/bin/bash
cat "$STATE/routes"
F
cat > "$fake/sudo" <<'F'
#!/bin/bash
echo "$*" >> "$STATE/sudo-calls"
[ -e "$STATE/wrong-password" ] && exit 1
want="-k /sbin/route -n add -net 100.64.0.0/10 -interface"
args="$*"
[ "${args% *}" = "$want" ] || { echo "unexpected sudo: $*" >&2; exit 99; }
echo "100.64/10 link#20 USc ${args##* }" >> "$STATE/routes"
F
chmod +x "$fake"/*
export PATH="$fake:/usr/bin:/bin"

for c in tailscale ifconfig netstat sudo; do
  [ "$(command -v $c)" = "$fake/$c" ] || { echo "FAIL $c is not the stand-in"; exit 1; }
done

failures=0
reset() {
  rm -f "$STATE"/*
  echo "100.101.102.103" > "$STATE/address"
  printf 'en0: flags=1\n\tinet 192.168.7.5 netmask 0xffffff00\nutun4: flags=2\n\tinet 100.101.102.103 --> 100.101.102.103 netmask 0xffffffff\n' > "$STATE/interfaces"
  printf 'default 192.168.7.1 UGScg en0\n100.101.102.103 100.101.102.103 UH utun4\n' > "$STATE/routes"
}
healthy() { echo "100.64/10 link#20 USc utun4" >> "$STATE/routes"; }
# check <name> <exit code> <sudo calls> <expected text>
check() {
  local before after out code calls
  before="$(cat "$STATE/routes")"
  out="$("$script" 2>&1)"; code=$?
  after="$(cat "$STATE/routes")"
  calls=0; [ -e "$STATE/sudo-calls" ] && calls="$(wc -l < "$STATE/sudo-calls" | tr -d ' ')"
  if [ "$code" != "$2" ] || [ "$calls" != "$3" ] || [[ "$out" != *"$4"* ]]; then
    echo "FAIL $1 (exit $code, sudo calls $calls)"; echo "$out" | sed 's/^/     /'; failures=$((failures + 1)); return
  fi
  if [ "$3" = 0 ] && [ "$before" != "$after" ]; then
    echo "FAIL $1 (routes changed)"; failures=$((failures + 1)); return
  fi
  echo "ok   $1"
}

reset;                                  check "missing route is put back on Tailscale's interface" 0 1 "Fixed: the Tailscale route is back on utun4."
                                        check "running it again changes nothing" 0 1 "already in place on utun4. Nothing was changed."
reset; healthy;                         check "healthy route is left alone, no password asked" 0 0 "already in place on utun4. Nothing was changed."
reset; : > "$STATE/address";            check "Tailscale not answering" 2 0 "Tailscale is not answering"
reset; printf 'en0: flags=1\n\tinet 192.168.7.5 netmask 0xffffff00\n' > "$STATE/interfaces"
                                        check "Tailscale off" 2 0 "Tailscale is off"
reset; printf 'en7: flags=1\n\tinet 100.70.1.2 netmask 0xffff0000\n' >> "$STATE/interfaces"
                                        check "another network uses 100.x addresses" 2 0 "Another network (en7)"
reset; printf 'en7: flags=1\n\tinet 100.20.1.2 netmask 0xffff0000\n' >> "$STATE/interfaces"
                                        check "100.x outside Tailscale's range does not block the fix" 0 1 "Fixed:"
reset; echo "100.64/10 192.168.7.1 UGSc en0" >> "$STATE/routes"
                                        check "route owned by something else" 2 0 "points at en0"
reset; touch "$STATE/wrong-password";   check "wrong password" 1 1 "Not fixed: the route is still missing."
reset; healthy; sed -i '' 's/^default.*/default link#31 UCSg utun9/' "$STATE/routes"
                                        check "VPN on is mentioned" 0 0 "A VPN such as NordVPN looks to be on."

[ "$failures" = 0 ] && echo "All passed." || { echo "$failures failed."; exit 1; }
