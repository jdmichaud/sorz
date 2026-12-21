#!/bin/sh
# Joining from NETWORK PLAY over WebSockets (DESIGN.md 9, PLAN item 71), with the agent host and the
# user's ROM: two processes, both started as hosts (`--netplay`). The first's player chooses NETWORK
# PLAY, START GAME, Axel, and plays round 1 alone, as in tools/check_netplay.sh. The second's player
# chooses NETWORK PLAY, edits JOIN A GAME's ADDRESS a digit at a time from its default
# (192.168.1.1:8000) to the first's (127.0.0.1 and its port), and joins: the second game becomes the
# first's client, keeps the name AAA, chooses JOIN once the first offers a place in its round, a
# character, and joins mid-round. At the session's tick 600 both are in the round with two players,
# in the same state, and played the same sound since the join.
set -eu
bin="${1:?usage: check_netplay_join.sh AGENT ROM}"
rom="${2:?usage: check_netplay_join.sh AGENT ROM}"
dir="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$dir"' EXIT
fail() { echo "check_netplay_join: $*" >&2; exit 1; }
field() { printf '%s\n' "$1" | sed -n "s/.*\"$2\":\"\{0,1\}\([^\",}]*\).*/\1/p"; }

ticks=600
front="--key 500:enter:3 --key 560:enter:3"
host_keys="$front --key 620:down:3 --key 640:z:3 --key 800:enter:3 --key 1160:right:3 --key 1180:z:3 --key 1800:right:60 --key 2000:x:3"

# A port of their own (another try on another port if it is taken).
for try in 1 2 3; do
  port=$((20000 + ($$ * 7 + try * 131) % 20000))
  "$bin" "$rom" --netplay "127.0.0.1:$port" --delay 3 --frames 30000 --until-session $ticks $host_keys >"$dir/host.json" 2>"$dir/host.log" &
  host=$!
  sleep 1
  if kill -0 "$host" 2>/dev/null; then break; fi
  wait "$host" || true
  [ "$try" = 3 ] && fail "the host could not listen: $(tail -3 "$dir/host.log")"
done

# The second's keys: NETWORK PLAY, up from PORT to ADDRESS, A on it, its digits edited, each change
# a press four frames after the last.
frame=800
keys="$front --key 620:down:3 --key 640:z:3"
press() { keys="$keys --key $frame:$1:2"; frame=$((frame + 4)); }
repeat() { n=$1; shift; while [ "$n" -gt 0 ]; do press "$1"; n=$((n - 1)); done; }
repeat 3 up
press z
# 192.168.001.001 to 127.000.000.001: digit by digit, right between them.
press right; repeat 3 up; press right; repeat 5 up
press right; press down; press right; repeat 4 up; press right; repeat 2 up
press right; press right; press right; press down
press right; press right; press right
# The port's five digits, from 08000.
from=08000
to=$(printf '%05d' "$port")
for i in 1 2 3 4 5; do
  press right
  d=$(printf '%s' "$from" | cut -c"$i")
  t=$(printf '%s' "$to" | cut -c"$i")
  repeat $(((t - d + 10) % 10)) up
done
# Kept (START), then A on JOIN; the name entry that the client's menu opens at once kept (START);
# JOIN once the first offers a place in its round, a character.
press enter
press down
frame=$((frame + 20))
press z
keys="$keys --key $((frame + 200)):enter:3 --key place+300:z:3 --key place+600:z:3"

other=$((port + 1))
# shellcheck disable=SC2086
"$bin" "$rom" --netplay "127.0.0.1:$other" --frames 30000 --until-session $ticks $keys >"$dir/guest.json" 2>"$dir/guest.log" || fail "the second game failed: $(cat "$dir/guest.json") $(tail -3 "$dir/guest.log")"
wait "$host" || fail "the host failed: $(cat "$dir/host.json") $(tail -3 "$dir/host.log")"
h="$(cat "$dir/host.json")"
g="$(cat "$dir/guest.json")"
grep -q "joining ws://127.0.0.1:$port from NETWORK PLAY" "$dir/guest.log" || fail "the second game did not join from NETWORK PLAY: $(tail -5 "$dir/guest.log")"
[ "$(field "$h" state_hash)" = "$(field "$g" state_hash)" ] || fail "the two processes' states differ: $h $g"
[ "$(field "$h" sound_frames)" -gt 0 ] && [ "$(field "$h" sound_frames)" = "$(field "$g" sound_frames)" ] && [ "$(field "$h" sound_hash)" = "$(field "$g" sound_hash)" ] || fail "the two processes' sounds differ since the join: $h $g"
for line in "$h" "$g"; do
  [ "$(field "$line" session_tick)" = $ticks ] || fail "a game did not reach the session's tick $ticks: $line"
  [ "$(field "$line" scene)" = round ] || fail "a game is not in the round: $line"
  [ "$(field "$line" players)" = two ] || fail "a game has not two players: $line"
  [ "$(field "$line" phase)" = playing ] || fail "a session is not in play: $line"
  [ "$(field "$line" verdict)" = ok ] || fail "a game's verdict is not ok: $line"
done
echo "check_netplay_join: the second game joined the first from NETWORK PLAY at 127.0.0.1:$port and played its round: the same state at the session's tick $ticks: $(field "$h" state_hash); the same sound since the join: $(field "$h" sound_frames) frames"
