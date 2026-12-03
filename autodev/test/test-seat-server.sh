#!/usr/bin/env bash
# A seat (factory-machine/bin/seat) runs its sessions in a NAMED herdr server,
# which has its own socket and its own pane ids: its first pane is w1:p1, the
# same id as the first pane of the default server. herdr tells a pane's CLI its
# server through HERDR_SOCKET_PATH. The binding must carry that socket, or the
# handoff timer (no HERDR_SOCKET_PATH of its own) talks to the default server:
# it finds no pane for the seat session, or types into another session's w1:p1.
#
# The REAL mux-lib.sh, Stop hook, watcher and sweep run against a fake herdr
# that serves two servers, chosen by HERDR_SOCKET_PATH, and logs every
# keystroke with the server it reached.
. "$(dirname "$0")/lib.sh"

HUB=aaaaaaaa-1111-2222-3333-444444444444
SEAT=bbbbbbbb-1111-2222-3333-444444444444
ORIG_PATH=$PATH
export AUTODEV_SETTLE=0 AUTODEV_POLL=0.01 AUTODEV_PRECHECK=0
export AUTODEV_WAIT_IDLE=1 AUTODEV_WAIT_COMPACT=1 AUTODEV_NO_WATCHERS=1

setup() {
  sandbox_new
  export HOME="$SB/home"
  unset XDG_CONFIG_HOME
  DEFAULT_SOCK="$HOME/.config/herdr/herdr.sock"
  SEAT_SOCK="$SB/herdr-sessions/seat-a/herdr.sock"
  mkdir -p "$SB/fakebin" "$SB/srv/default" "$SB/srv/seat"
  export PATH="$SB/fakebin:$ORIG_PATH" MUX_HERDR="$SB/fakebin/herdr" SEAT_SOCK
  : > "$SB/typed"
  cp "$SKILL_DIR/test/fixtures/panes/idle-prompt.txt" "$SB/screen"
  # srv/<server>/panes: "pane_id session" rows. Unset or any other socket is
  # the default server, as with the real herdr.
  cat > "$MUX_HERDR" <<'FAKE'
#!/usr/bin/env bash
srv=default; [ "${HERDR_SOCKET_PATH:-}" = "$SEAT_SOCK" ] && srv=seat
P="$SB/srv/$srv/panes"; touch "$P"
case "$1 $2" in
  'pane list')
    awk 'BEGIN{printf "{\"result\":{\"panes\":["} NF{printf "%s{\"pane_id\":\"%s\",\"agent_session\":{\"value\":\"%s\"},\"agent_status\":\"idle\"}", (n++?",":""), $1, $2} END{print "]}}"}' "$P" ;;
  'pane get')
    grep -q "^$3 " "$P" || exit 1
    printf '{"result":{"pane":{"pane_id":"%s","agent_status":"idle","agent_session":{"value":"%s"},"scroll":{"offset_from_bottom":0}}}}\n' \
      "$3" "$(awk -v p="$3" '$1==p{print $2}' "$P")" ;;
  'pane read') cat "$SB/screen" ;;
  'pane run'|'pane send-keys'|'pane send-text') printf '%s %s %s\n' "$srv" "$3" "$4" >> "$SB/typed" ;;
  *) exit 1 ;;
esac
FAKE
  chmod +x "$MUX_HERDR"
  printf 'w1:p1 %s\n' "$HUB" > "$SB/srv/default/panes"
  printf 'w1:p1 %s\n' "$SEAT" > "$SB/srv/seat/panes"
  printf 'pct=40 ts=%s\n' "$(date +%s)" > "$STATE/$HUB.ctx"
  printf 'pct=40 ts=%s\n' "$(date +%s)" > "$STATE/$SEAT.ctx"
  arm
}
# Registration runs in the pane's own environment, as the status line does.
register() ( # $1 sid, $2 socket ("" = none exported)
  export HERDR_ENV=1 HERDR_PANE_ID=w1:p1
  if [ -n "$2" ]; then export HERDR_SOCKET_PATH="$2"; else unset HERDR_SOCKET_PATH; fi
  . "$BIN/mux-lib.sh"; mux_register "$1"
)
owner() ( . "$BIN/mux-lib.sh"; mux_init "$1"; mux_pane_owner; )
request() { bash "$BIN/request-handoff.sh" "$1" --reason seat-server >/dev/null 2>&1; }
watch() { # $1 sid; the timer's environment: no herdr socket of its own
  env -u HERDR_SOCKET_PATH bash "$BIN/auto-handoff-watch.sh" "$1" > "$SB/watch.out" 2>&1
}

echo '== registration records a named server, and only a named server =='
setup
register "$SEAT" "$SEAT_SOCK"
register "$HUB" "$DEFAULT_SOCK"
assert_eq 'a seat pane records its socket with its binding' "$(cat "$STATE/$SEAT.herdr-socket" 2>/dev/null)" "$SEAT_SOCK"
assert_no_file 'a default-server pane records no socket' "$STATE/$HUB.herdr-socket"
register "$HUB" ""
assert_no_file 'a pane with no socket in its env records none' "$STATE/$HUB.herdr-socket"
printf '%s\n' "$SEAT_SOCK" > "$STATE/$HUB.herdr-socket"
register "$HUB" "$DEFAULT_SOCK"
assert_no_file 'a session back on the default server drops its old socket' "$STATE/$HUB.herdr-socket"
sandbox_rm

echo '== two servers, one pane id: each session owns its own w1:p1 =='
setup
register "$HUB" "$DEFAULT_SOCK"
register "$SEAT" "$SEAT_SOCK"
assert_eq 'the hub session owns the default w1:p1' "$(owner "$HUB")" "$HUB"
assert_eq 'the seat session owns the seat w1:p1' "$(owner "$SEAT")" "$SEAT"
assert_no_file 'the hub session is reachable' "$STATE/$HUB.unreachable"
assert_no_file 'the seat session is reachable' "$STATE/$SEAT.unreachable"
register "$HUB" "$DEFAULT_SOCK"
assert_eq 'a later hub registration does not take the seat pane' "$(owner "$SEAT")" "$SEAT"
sandbox_rm

echo '== the timer reaches the seat session in its own server =='
setup
register "$HUB" "$DEFAULT_SOCK"
register "$SEAT" "$SEAT_SOCK"
request "$SEAT"
watch "$SEAT"
assert_contains 'the handoff is typed into the seat server' "$(cat "$SB/typed")" 'seat w1:p1 /handoff'
assert_not_contains 'nothing is typed into the default server' "$(cat "$SB/typed")" 'default '
sandbox_rm

echo '== a watcher started from a seat pane still reaches a hub session =='
setup
register "$HUB" "$DEFAULT_SOCK"
register "$SEAT" "$SEAT_SOCK"
request "$HUB"
HERDR_SOCKET_PATH="$SEAT_SOCK" bash "$BIN/auto-handoff-watch.sh" "$HUB" > "$SB/watch.out" 2>&1
assert_contains 'the handoff is typed into the default server' "$(cat "$SB/typed")" 'default w1:p1 /handoff'
assert_not_contains 'nothing is typed into the seat server' "$(cat "$SB/typed")" 'seat '
sandbox_rm

# A handoff request from inside a pane, with no sid argument: the helper reads
# the pane's reverse owner file, which a named server keys by its own tag.
pane_request() { # $1 env sid ("" = none), $2 socket ("" = none exported)
  env -u CLAUDE_CODE_SESSION_ID -u CODEX_SESSION_ID -u CODEX_THREAD_ID -u TMUX_PANE \
    -u HERDR_SOCKET_PATH HERDR_ENV=1 HERDR_PANE_ID=w1:p1 \
    ${1:+"CLAUDE_CODE_SESSION_ID=$1"} ${2:+"HERDR_SOCKET_PATH=$2"} \
    bash "$BIN/request-handoff.sh" --reason seat-server > "$SB/req.out" 2>&1
}
owner_file() ( . "$BIN/mux-lib.sh"; mux_init "$1"; mux_owner_file herdr "$PANE"; )

echo '== a seat request with no sid finds the seat owner file =='
setup
register "$HUB" "$DEFAULT_SOCK"
register "$SEAT" "$SEAT_SOCK"
pane_request "" "$SEAT_SOCK"
assert_file 'the pane owner of the seat w1:p1 is the seat session' "$STATE/$SEAT.handoff-request"
assert_no_file 'the hub session, owner of the default w1:p1, gets no request' "$STATE/$HUB.handoff-request"
sandbox_rm

echo '== a seat request is not refused by the default server owner =='
setup
register "$HUB" "$DEFAULT_SOCK"
register "$SEAT" "$SEAT_SOCK"
pane_request "$SEAT" "$SEAT_SOCK"; rc=$?
assert_eq 'the seat request exits 0' "$rc" 0
assert_not_contains 'no disagreement is reported' "$(cat "$SB/req.out")" 'refusing to guess'
assert_file 'the seat session gets its request' "$STATE/$SEAT.handoff-request"
# The ownership check still runs on the seat server: an owner file there that
# names another session refuses, as on the default server.
printf 'cccccccc-1111-2222-3333-444444444444\n' > "$(owner_file "$SEAT")"
rm -f "$STATE/$SEAT.handoff-request"
pane_request "$SEAT" "$SEAT_SOCK"; rc=$?
assert_eq 'a seat owner file naming another session refuses' "$rc" 2
assert_no_file 'and files no request' "$STATE/$SEAT.handoff-request"
sandbox_rm

echo '== a default-server request is unchanged =='
setup
register "$HUB" "$DEFAULT_SOCK"
register "$SEAT" "$SEAT_SOCK"
pane_request "" "$DEFAULT_SOCK"
assert_file 'the default socket resolves the hub owner' "$STATE/$HUB.handoff-request"
rm -f "$STATE/$HUB.handoff-request"
pane_request "" ""
assert_file 'no socket in the env resolves the hub owner' "$STATE/$HUB.handoff-request"
assert_no_file 'the seat session gets no request' "$STATE/$SEAT.handoff-request"
pane_request "$SEAT" ""; rc=$?
assert_eq 'a default pane owned by another session still refuses' "$rc" 2
assert_no_file 'and files no request' "$STATE/$SEAT.handoff-request"
sandbox_rm

echo '== prune-stale-panes judges a seat pane on its own server =='
setup
register "$HUB" "$DEFAULT_SOCK"
register "$SEAT" "$SEAT_SOCK"
: > "$SB/srv/default/panes"
out=$(env -u HERDR_SOCKET_PATH bash "$BIN/prune-stale-panes.sh" 2>&1)
assert_contains 'the hub pane, gone from the default server, would be pruned' "$out" "PRUNE (pane gone)  $HUB.herdr-pane"
assert_not_contains 'the live seat pane is kept' "$out" "$SEAT.herdr-pane"
sandbox_rm

echo '== the sweep judges a seat session against its own server =='
# Below the threshold, so no re-arm writes a fresh heartbeat; every file 30 h
# old, so only session_live stands between the session and the reaper.
setup
printf 'pct=10 ts=1\n' > "$STATE/$SEAT.ctx"
register "$SEAT" "$SEAT_SOCK"
: > "$SB/srv/default/panes"
printf 'registered pane w1:p1 is not live; no unique session match\n' > "$STATE/$SEAT.unreachable"
for k in unreachable herdr-pane herdr-socket ctx heartbeat; do touch -c -d '30 hours ago' "$STATE/$SEAT.$k"; done
rm -f "$STATE/$SEAT".herdr-register-check
timeout 60 env -u HERDR_SOCKET_PATH bash "$BIN/auto-handoff-sweep.sh" </dev/null > "$SB/sweep.out" 2>&1
assert_file 'a live seat session is not reaped' "$STATE/$SEAT.herdr-pane"
: > "$SB/srv/seat/panes"
printf 'registered pane w1:p1 is not live; no unique session match\n' > "$STATE/$SEAT.unreachable"
for k in unreachable herdr-pane herdr-socket ctx heartbeat; do touch -c -d '30 hours ago' "$STATE/$SEAT.$k"; done
timeout 60 env -u HERDR_SOCKET_PATH bash "$BIN/auto-handoff-sweep.sh" </dev/null > "$SB/sweep.out" 2>&1
assert_no_file 'a dead seat session is reaped' "$STATE/$SEAT.herdr-pane"
assert_no_file 'its socket goes with its binding' "$STATE/$SEAT.herdr-socket"
sandbox_rm

finish
