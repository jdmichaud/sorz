#!/bin/sh
# The games on the network over UDP and WebSockets (DESIGN.md 9, PLAN item 72), with the agent host
# and the user's ROM: two processes on this machine, both started as hosts (`--netplay PORT`, every
# interface). The first's player chooses NETWORK PLAY, START GAME, Axel, and plays round 1 alone, as
# in tools/check_netplay.sh: its session open, it sends its beacon once a second to the local
# network (UDP port 8000, which this machine hears too). The second's player chooses NETWORK PLAY,
# where JOIN A GAME lists the first, and chooses it: the second game becomes the first's client
# (at the beacon's sender's address), keeps the name AAA, chooses JOIN once the first offers a place
# in its round, a character, and joins mid-round. At the session's tick 600 both are in the round
# with two players, in the same state, and played the same sound since the join. Another sorz host
# on this network would be listed too, and may be the one joined: run it where there is none.
set -eu
bin="${1:?usage: check_netplay_found.sh AGENT ROM}"
rom="${2:?usage: check_netplay_found.sh AGENT ROM}"
dir="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$dir"' EXIT
fail() { echo "check_netplay_found: $*" >&2; exit 1; }
field() { printf '%s\n' "$1" | sed -n "s/.*\"$2\":\"\{0,1\}\([^\",}]*\).*/\1/p"; }

ticks=600
front="--key 500:enter:3 --key 560:enter:3"
host_keys="$front --key 620:down:3 --key 640:z:3 --key 800:enter:3 --key 1160:right:3 --key 1180:z:3 --key 1800:right:60 --key 2000:x:3"

for try in 1 2 3; do
  port=$((20000 + ($$ * 7 + try * 131) % 20000))
  "$bin" "$rom" --netplay "$port" --delay 3 --frames 30000 --until-session $ticks $host_keys >"$dir/host.json" 2>"$dir/host.log" &
  host=$!
  sleep 1
  if kill -0 "$host" 2>/dev/null; then break; fi
  wait "$host" || true
  [ "$try" = 3 ] && fail "the host could not listen: $(tail -3 "$dir/host.log")"
done

# The second's keys: NETWORK PLAY; once the first is listed, up from PORT past PLAYERS, JOIN and
# ADDRESS to it, and A; the name entry kept (START); JOIN once the first offers a place in its
# round, a character.
# (`found+`: counted from the update at which the list has it, the host's beacons coming by its
# own clock, which runs at its own speed.)
keys="$front --key 620:down:3 --key 640:z:3 --key found+2:up:1 --key found+4:up:1 --key found+6:up:1 --key found+8:up:1 --key found+10:z:1"
keys="$keys --key found+200:enter:3 --key place+300:z:3 --key place+600:z:3"
# shellcheck disable=SC2086
"$bin" "$rom" --netplay "$((port + 1))" --frames 30000 --until-session $ticks $keys >"$dir/guest.json" 2>"$dir/guest.log" || fail "the second game failed: $(cat "$dir/guest.json") $(tail -3 "$dir/guest.log")"
wait "$host" || fail "the host failed: $(cat "$dir/host.json") $(tail -3 "$dir/host.log")"
h="$(cat "$dir/host.json")"
g="$(cat "$dir/guest.json")"
joined="$(sed -n "s/.*joining \(ws:[^ ]*:$port\) from NETWORK PLAY.*/\1/p" "$dir/guest.log")"
[ -n "$joined" ] || fail "the second game did not join the first from its list: $(tail -5 "$dir/guest.log")"
[ "$(field "$h" state_hash)" = "$(field "$g" state_hash)" ] || fail "the two processes' states differ: $h $g"
[ "$(field "$h" sound_frames)" -gt 0 ] && [ "$(field "$h" sound_frames)" = "$(field "$g" sound_frames)" ] && [ "$(field "$h" sound_hash)" = "$(field "$g" sound_hash)" ] || fail "the two processes' sounds differ since the join: $h $g"
for line in "$h" "$g"; do
  [ "$(field "$line" session_tick)" = $ticks ] || fail "a game did not reach the session's tick $ticks: $line"
  [ "$(field "$line" scene)" = round ] || fail "a game is not in the round: $line"
  [ "$(field "$line" players)" = two ] || fail "a game has not two players: $line"
  [ "$(field "$line" phase)" = playing ] || fail "a session is not in play: $line"
  [ "$(field "$line" verdict)" = ok ] || fail "a game's verdict is not ok: $line"
done
echo "check_netplay_found: the second game found the first on the network and joined it at $joined: the same state at the session's tick $ticks: $(field "$h" state_hash); the same sound since the join: $(field "$h" sound_frames) frames"
