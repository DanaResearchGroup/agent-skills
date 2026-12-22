#!/usr/bin/env bash
# I-1201: a compaction that ends after the watcher's wait still gets its reload
# line, and that line is the first one typed after it. The wait leaves
# <sid>.reload-owed; while it is valid and nothing compacted, the seat gets no
# /handoff and no /compact; once <sid>.compacted is newer than its line 1 it
# turns into reload-pending, which the watcher serves; at its limit it goes, is
# counted as an abort, and the requests wait for the sweep's gates.

. "$(dirname "$0")/lib.sh"

SID=56565656-5656-5656-5656-565656565656
OTHER=78787878-7878-7878-7878-787878787878
export SID
ORIG_PATH="$PATH"

setup() { # [$1 = pct, default 15]
  sandbox_new
  stub_mux
  arm
  session_new "$SID" "${1:-15}" "w1:p1"
  handoff_pointer "$SID"
  touch -d '2 hours ago' "$AUTODEV_HOME/handoffs/.latest.$SID" \
    "$(cat "$AUTODEV_HOME/handoffs/.latest.$SID")"
  export MUX_LIVE_PANES="w1:p1" MUX_BUSY=0
  export AUTODEV_SETTLE=0 AUTODEV_POLL=0.05 AUTODEV_PRECHECK=1 AUTODEV_WAIT_IDLE=2 \
         AUTODEV_WAIT_COMPACT=2 AUTODEV_COMPACT_POLL=0.05
  mkdir -p "$SB/fakebin"
  export PATH="$SB/fakebin:$ORIG_PATH"
}

watch() { bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1; }
sweep() { bash "$BIN/auto-handoff-sweep.sh" >"$SB/sweep.out" 2>&1; }
LOG() { cat "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null; }
wait_log() { # $1 = needle
  local end=$(( $(date +%s) + 10 ))
  until LOG | grep -Fq "$1"; do
    [ "$(date +%s)" -lt "$end" ] || { _fail "wait for log [$1]" "not seen in 10 s"; return 1; }
    sleep 0.05
  done
}
OWED() { printf '%s' "$STATE/$SID.reload-owed"; }
reload_line() {
  printf 'Read the handoff at "%s" and continue execution from where it leaves off.' \
    "$(cat "$AUTODEV_HOME/handoffs/.latest.$SID")"
}
owe() { # $1 = line 1; [$2 = line 2, default this session's reload line]
  printf '%s\n%s\n' "$1" "${2-$(reload_line)}" > "$(OWED)"
}
compacted_at() { printf '%s\n' "$1" > "$STATE/$SID.compacted"; }
sent() { cat "$SB/sent.log"; }
# The line typed right after the last /compact, or nothing.
after_compact() { awk 'f { print; exit } $0 == "/compact" { f = 1 }' "$SB/sent.log"; }
# Run the real watcher under a wrapper that records each run's end, so a
# sweep's detached watcher can be awaited.
real_watcher_awaited() {
  mv "$BIN/auto-handoff-watch.sh" "$BIN/auto-handoff-watch-real.sh"
  cat > "$BIN/auto-handoff-watch.sh" <<'STUB'
#!/usr/bin/env bash
bash "$(dirname "$0")/auto-handoff-watch-real.sh" "$@"
printf 'done\n' >> "$SB/watch-done.log"
STUB
  chmod +x "$BIN/auto-handoff-watch.sh"
}
sweep_awaited() { # a sweep, then the end of every watcher it woke
  local end
  sweep
  end=$(( $(date +%s) + 20 ))
  until [ "$(LOG | grep -c 'SWEEP re-arming watcher')" -le "$(cat "$SB/watch-done.log" 2>/dev/null | wc -l)" ]; do
    [ "$(date +%s)" -lt "$end" ] || { _fail "await the sweep's watcher" "not done in 20 s"; return 1; }
    sleep 0.1
  done
}

echo "== a compaction that ends after the wait gets its reload, first =="
setup 50
: > "$STATE/$SID.compact-request"
watch
assert_eq "the /compact was sent" "$(sent)" "/compact"
assert_file "the wait leaves reload-owed" "$(OWED)"
line1=$(sed -n 1p "$(OWED)")
assert_contains "line 1 is the send time in whole seconds" "$(case "$line1" in ''|*[!0-9]*) echo bad;; *) echo ok;; esac)" ok
assert_eq "line 1 is not in the future" "$([ "$line1" -le "$(date +%s)" ] && echo yes)" yes
assert_eq "line 2 is the reload line" "$(sed -n 2p "$(OWED)")" "$(reload_line)"
assert_eq "it has two lines" "$(wc -l < "$(OWED)")" 2
assert_no_file "it is not reload-pending: the sweep would type that at once" "$STATE/$SID.reload-pending"
assert_no_file "the timeout is not counted as an abort" "$STATE/$SID.abort-count"
assert_contains "the timeout is logged" "$(LOG)" "reload-owed saved"
assert_eq "no temp file is left" "$(ls "$STATE" | grep -c '[.]tmp[.]')" 0
# The compaction ends late. The seat is past its line and the cooldown the
# timeout stamped still holds; the sweep wakes the watcher for the reload.
compacted_at $(( line1 + 400 ))
sweep
wait_log "RELOAD retry sent"
assert_eq "the reload is the first line typed after /compact" "$(after_compact)" "$(reload_line)"
assert_eq "and nothing else was typed" "$(grep -vxF /compact "$SB/sent.log")" "$(reload_line)"
assert_no_file "reload-owed is gone" "$(OWED)"
assert_no_file "reload-pending is gone" "$STATE/$SID.reload-pending"
assert_contains "the promotion is logged" "$(LOG)" "RELOAD-OWED promoted to reload-pending"
sandbox_rm

echo "== a valid owed reload with no compaction: no /handoff, no /compact =="
setup 50
owe $(( $(date +%s) - 60 ))
touch -d '1 minute ago' "$(OWED)"
compacted_at $(( $(date +%s) - 7200 ))
touch -d '2 hours ago' "$STATE/$SID.compacted"
: > "$STATE/$SID.handoff-request"; touch -d '5 minutes ago' "$STATE/$SID.handoff-request"
: > "$STATE/$SID.compact-request"; touch -d '5 minutes ago' "$STATE/$SID.compact-request"
watch
assert_eq "the watcher types nothing (threshold, handoff and compact requests all wait)" "$(sent)" ""
assert_file "the marker stays" "$(OWED)"
assert_file "the handoff request stays" "$STATE/$SID.handoff-request"
assert_contains "the wait is logged" "$(LOG)" "SKIP reload-owed"
printf '5\n' > "$STATE/$SID.abort-count"
sweep
sleep 1
assert_eq "the sweep does not drive the seat either" "$(sent)" ""
assert_not_contains "the sweep does not even wake the watcher" "$(LOG)" "SWEEP re-arming watcher"
assert_no_file "the abort count does not make it stuck" "$STATE/$SID.stuck"
sandbox_rm

echo "== the check is repeated under the cycle lock =="
# The marker appears after the trigger gate, while this watcher takes the lock.
setup 50
cat > "$SB/fakebin/ln" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "$STATE/$SID.cycle.lock" ] && [ -f "$SB/owe-at-lock" ]; then
    rm -f "$SB/owe-at-lock"
    printf '%s\n%s\n' "$(( $(date +%s) - 5 ))" "x" > "$STATE/$SID.reload-owed"
  fi
done
exec /bin/ln "$@"
STUB
chmod +x "$SB/fakebin/ln"
: > "$SB/owe-at-lock"
watch
assert_no_file "the injection ran" "$SB/owe-at-lock"
assert_eq "no /handoff once the marker is seen under the lock" "$(sent)" ""
assert_contains "the watcher says why" "$(LOG)" "SKIP reload-owed"
sandbox_rm

echo "== a compaction that never ends: the marker goes, nothing else is sent =="
setup
owe $(( $(date +%s) - 3700 ))
touch -d '62 minutes ago' "$(OWED)"
printf '%s\n' $(( $(date +%s) - 3700 )) > "$STATE/$SID.cooldown"
: > "$STATE/$SID.compact-request"; touch -d '61 minutes ago' "$STATE/$SID.compact-request"
watch
assert_contains "the expired marker is removed and logged" "$(LOG)" "DROP reload-owed: no compaction within 3600s"
assert_no_file "it is gone" "$(OWED)"
assert_eq "the expiry is the counted abort" "$(cat "$STATE/$SID.abort-count" 2>/dev/null)" 1
assert_eq "the run that counts it types nothing" "$(sent)" ""
assert_file "the compact-request waits for the next run" "$STATE/$SID.compact-request"
watch
assert_eq "the next run serves the pending compact-request" "$(head -n 1 "$SB/sent.log")" "/compact"
sandbox_rm
# Through the sweep: an expired marker opens no gate. A fresh cooldown holds it.
setup
owe $(( $(date +%s) - 3700 ))
touch -d '62 minutes ago' "$(OWED)"
: > "$STATE/$SID.compact-request"; touch -d '61 minutes ago' "$STATE/$SID.compact-request"
printf '%s\n' "$(date +%s)" > "$STATE/$SID.cooldown"
stub_watcher
sweep
assert_not_launched "the cooldown holds a seat whose marker expired" "$SID"
assert_file "the marker waits for the watcher" "$(OWED)"
sandbox_rm
# At the abort limit, an expired marker does not keep the seat driven.
setup
owe $(( $(date +%s) - 3700 ))
touch -d '62 minutes ago' "$(OWED)"
printf '5\n' > "$STATE/$SID.abort-count"
stub_watcher
sweep
assert_not_launched "the abort limit holds a seat whose marker expired" "$SID"
assert_file "and the seat is flagged stuck" "$STATE/$SID.stuck"
sandbox_rm

echo "== a compaction that never ends, sweep after sweep: the abort limit bites =="
# Each sweep's watcher is the real one, awaited. Between sweeps the clock is
# moved on by ageing the marker and the cooldown past their limits.
setup 50
real_watcher_awaited
age_out() {
  if [ -f "$(OWED)" ]; then
    { printf '%s\n' $(( $(date +%s) - 3700 )); sed -n 2p "$(OWED)"; } > "$SB/owed.new"
    mv -f "$SB/owed.new" "$(OWED)"
    touch -d '62 minutes ago' "$(OWED)"
  fi
  if [ -f "$STATE/$SID.cooldown" ]; then
    printf '%s\n' $(( $(date +%s) - 3700 )) > "$STATE/$SID.cooldown"
    touch -d '62 minutes ago' "$STATE/$SID.cooldown"
  fi
  [ -f "$STATE/$SID.compact-request" ] || : > "$STATE/$SID.compact-request"
}
age_out
for _ in $(seq 1 14); do
  [ -f "$STATE/$SID.stuck" ] && break
  sweep_awaited
  age_out
done
compacts=$(grep -cxF /compact "$SB/sent.log" 2>/dev/null)
assert_eq "/compact is sent MAX_ABORTS times, no more" "${compacts:-0}" 5
assert_file "and the seat is flagged stuck" "$STATE/$SID.stuck"
sweep_awaited
assert_eq "a stuck seat gets nothing more" "$(grep -cxF /compact "$SB/sent.log")" "${compacts:-0}"
sandbox_rm

echo "== another watcher serves the marker before this one has the lock =="
# The marker let this run past the cooldown gate; it is gone by the lock.
setup 50
owe $(( $(date +%s) - 60 ))
touch -d '1 minute ago' "$(OWED)"
printf '%s\n' "$(date +%s)" > "$STATE/$SID.cooldown"
: > "$STATE/$SID.handoff-request"
cat > "$SB/fakebin/ln" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  [ "$a" = "$STATE/$SID.cycle.lock" ] && rm -f "$STATE/$SID.reload-owed"
done
exec /bin/ln "$@"
STUB
chmod +x "$SB/fakebin/ln"
watch
assert_no_file "the injection ran" "$(OWED)"
assert_eq "no /handoff while the cooldown holds" "$(sent)" ""
assert_contains "the cooldown is checked under the lock" "$(LOG)" "SKIP cooldown active"
assert_file "the request waits for the cooldown" "$STATE/$SID.handoff-request"
sandbox_rm
# The other watcher promoted it and its send was refused: the reload it
# became is pending, and it goes in before any request.
setup 50
owe $(( $(date +%s) - 120 ))
touch -d '2 minutes ago' "$(OWED)"
: > "$STATE/$SID.handoff-request"
touch -d '3 minutes ago' "$STATE/$SID.handoff-request"
cat > "$SB/fakebin/ln" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "$STATE/$SID.cycle.lock" ] && [ -f "$STATE/$SID.reload-owed" ]; then
    sed -n 2p "$STATE/$SID.reload-owed" > "$STATE/$SID.reload-pending"
    rm -f "$STATE/$SID.reload-owed"
  fi
done
exec /bin/ln "$@"
STUB
chmod +x "$SB/fakebin/ln"
watch
assert_no_file "the injection ran" "$(OWED)"
assert_eq "no /handoff ahead of the pending reload" "$(sent)" ""
assert_file "the pending reload waits for the next run" "$STATE/$SID.reload-pending"
assert_file "the request too" "$STATE/$SID.handoff-request"
sandbox_rm

echo "== a compaction that ends between the last look and the write =="
setup
: > "$STATE/$SID.compact-request"
cat > "$SB/fakebin/mv" <<'STUB'
#!/usr/bin/env bash
case "${*: -1}" in
  "$STATE/$SID.reload-owed") printf '%s\n' "$(date +%s)" > "$STATE/$SID.compacted" ;;
esac
exec /bin/mv "$@"
STUB
chmod +x "$SB/fakebin/mv"
watch
assert_eq "the reload follows /compact in the same cycle" "$(after_compact)" "$(reload_line)"
assert_no_file "no owed reload is left" "$(OWED)"
assert_no_file "no pending reload is left" "$STATE/$SID.reload-pending"
assert_contains "the cycle completes" "$(LOG)" "CYCLE COMPLETE"
sandbox_rm

echo "== a malformed marker =="
setup
owe garbage
watch
assert_eq "line 1 not a number, fresh mtime: still valid, nothing typed" "$(sent)" ""
assert_file "and kept" "$(OWED)"
touch -d '2 hours ago' "$(OWED)"
watch
assert_no_file "line 1 not a number: the limit counts from the mtime" "$(OWED)"
sandbox_rm
setup
owe $(( $(date +%s) + 5000 ))
touch -d '2 hours ago' "$(OWED)"
watch
assert_no_file "line 1 in the future, an expired mtime: it goes" "$(OWED)"
sandbox_rm
setup
owe $(( $(date +%s) - 120 )) "not a reload line"
compacted_at $(( $(date +%s) - 30 ))
watch
assert_eq "a bad line 2 promotes this session's own reload line" "$(sent)" "$(reload_line)"
assert_no_file "and the marker is gone" "$(OWED)"
sandbox_rm

echo "== the limit counts from the smallest of line 1, mtime and ctime =="
# A test cannot set a ctime. These cases read the real one and pass the clock
# instead: the status function takes the time to judge at as an argument.
STATUS() { # $1 = the time to judge at
  ( . "$SKILL_DIR/bin/request-lib.sh"
    reload_owed_status "$STATE" "$AUTODEV_HOME/handoffs" "$SID" "$1" )
}
owe_at() { # $1 = line 1, $2 = mtime; sets C, the marker's ctime
  owe "$1"
  touch -d "@$2" "$(OWED)"
  C=$(PATH="$ORIG_PATH" stat -c %Z "$(OWED)")
}
limit_from() { # $1 = name, $2 = the time the limit must count from
  assert_eq "$1: valid in the last second" "$(STATUS $(( $2 + 3599 )))" waiting
  assert_eq "$1: expired at 3600 s" "$(STATUS $(( $2 + 3600 )))" expired
}
setup
T=$(date +%s)
owe_at $(( T - 100 )) $(( T - 50 ))
limit_from "line 1 smallest" $(( T - 100 ))
owe_at $(( T - 100 )) $(( T - 200 ))
limit_from "mtime smallest" $(( T - 200 ))
owe_at garbage $(( T - 200 ))
limit_from "line 1 not a number, mtime smallest" $(( T - 200 ))
owe_at $(( T + 9000 )) $(( T + 9000 ))
limit_from "line 1 and mtime in the future, ctime smallest" "$C"
owe_at garbage $(( T + 9000 ))
limit_from "line 1 not a number, mtime in the future, ctime smallest" "$C"
owe_at 1000000000000 $(( T + 9000 ))
limit_from "line 1 of 13 digits, mtime in the future, ctime smallest" "$C"
owe_at $(( T + 9000 )) $(( T + 9000 ))
assert_eq "all three in the future: expired" "$(STATUS $(( C - 10 )))" expired
# Line 1 in the future and an expired mtime: it does not come back.
L=$(( T + 5000 ))
owe_at "$L" $(( T - 4000 ))
assert_eq "future line 1, expired mtime: expired before the second of line 1" "$(STATUS "$T")" expired
assert_eq "and after it" "$(STATUS $(( L + 1 )))" expired
sandbox_rm

echo "== a compaction is compared with the send time, not with the limit's start =="
setup
T=$(date +%s)
owe_at $(( T - 100 )) $(( T - 200 ))
compacted_at $(( T - 150 ))
assert_eq "a compaction before line 1 and after an older mtime does not promote" "$(STATUS "$T")" waiting
compacted_at $(( T - 50 ))
assert_eq "one after line 1 does" "$(STATUS "$T")" compacted
owe_at $(( T + 9000 )) $(( T + 9000 ))
compacted_at $(( C + 100 ))
assert_eq "line 1 after the ctime is no send time: a compaction after the ctime promotes" \
  "$(STATUS $(( C + 200 )))" compacted
compacted_at $(( C - 100 ))
assert_eq "one before the ctime does not" "$(STATUS $(( C + 200 )))" waiting
sandbox_rm

echo "== a stat that knows only the BSD form =="
setup
cat > "$SB/fakebin/stat" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -f ] && [ "$2" = '%m %c' ] || exit 1
PATH=${PATH#*:} exec stat -c '%Y %Z' "$3"
STUB
chmod +x "$SB/fakebin/stat"
T=$(date +%s)
owe_at $(( T - 100 )) $(( T - 200 ))
limit_from "BSD stat, mtime smallest" $(( T - 200 ))
owe_at $(( T + 9000 )) $(( T + 9000 ))
limit_from "BSD stat, ctime smallest" "$C"
sandbox_rm

echo "== the file times cannot be read =="
setup
printf '#!/usr/bin/env bash\nexit 1\n' > "$SB/fakebin/stat"
chmod +x "$SB/fakebin/stat"
T=$(date +%s)
owe $(( T - 100 ))
limit_from "line 1 alone" $(( T - 100 ))
owe $(( T + 100 ))
assert_eq "line 1 alone, in the future: expired" "$(STATUS "$T")" expired
owe garbage
assert_eq "no time at all: expired" "$(STATUS "$T")" expired
sandbox_rm

echo "== a marker with line 1 and mtime in the future, one hour later =="
# The clock runs ahead for every process of the sandbox; file times do not.
setup
real_watcher_awaited
owe $(( $(date +%s) + 86400 ))
touch -d '1 day' "$(OWED)"
cat > "$SB/fakebin/date" <<'STUB'
#!/usr/bin/env bash
[ "$*" = +%s ] && { echo $(( $(/bin/date +%s) + 3700 )); exit; }
exec /bin/date "$@"
STUB
chmod +x "$SB/fakebin/date"
sweep_awaited
assert_contains "the sweep wakes the watcher" "$(LOG)" "SWEEP re-arming watcher"
assert_no_file "which removes the marker" "$(OWED)"
assert_contains "and logs it" "$(LOG)" "DROP reload-owed: no compaction within 3600s"
assert_eq "the run sends nothing" "$(sent)" ""
: > "$STATE/$SID.handoff-request"
sweep_awaited
assert_eq "the seat's next handoff request is served" "$(head -n 1 "$SB/sent.log")" "/handoff"
sandbox_rm

echo "== the pane now belongs to another session =="
setup
owe $(( $(date +%s) - 60 ))
printf '%s\n' "$OTHER" > "$STATE/.paneowner-herdr-w1_p1"
watch
assert_no_file "the watcher drops the owed reload" "$(OWED)"
assert_contains "and says why" "$(LOG)" "DROP reload-owed: pane is now owned by session $OTHER"
assert_eq "nothing is typed" "$(sent)" ""
sandbox_rm
setup
owe $(( $(date +%s) - 60 ))
printf '%s\n' "$OTHER" > "$STATE/.paneowner-herdr-w1_p1"
stub_watcher
sweep
assert_no_file "the sweep drops it too" "$(OWED)"
assert_not_launched "and wakes no watcher" "$SID"
sandbox_rm

echo "== retired by a newer handoff request or handoff =="
setup
owe $(( $(date +%s) - 60 ))
touch -d '1 minute ago' "$(OWED)"
: > "$STATE/$SID.handoff-request"
watch
assert_no_file "a newer handoff request retires it" "$(OWED)"
assert_contains "logged" "$(LOG)" "DROP reload-owed: superseded by new-handoff-request"
sandbox_rm
setup
owe $(( $(date +%s) - 60 ))
touch -d '1 minute ago' "$(OWED)"
touch "$AUTODEV_HOME/handoffs/.latest.$SID"
watch
assert_no_file "a newer handoff retires it" "$(OWED)"
assert_eq "nothing is typed" "$(sent)" ""
sandbox_rm

echo "== the watcher dies between the two promotion steps =="
setup
owe $(( $(date +%s) - 120 ))
printf '%s\n' "$(reload_line)" > "$STATE/$SID.reload-pending"
touch -r "$(OWED)" "$STATE/$SID.reload-pending"
compacted_at $(( $(date +%s) - 30 ))
watch
assert_eq "the reload is typed once" "$(sent)" "$(reload_line)"
assert_no_file "the owed marker is gone" "$(OWED)"
assert_no_file "the pending marker is gone" "$STATE/$SID.reload-pending"
watch
assert_eq "a second run types nothing more" "$(sent)" "$(reload_line)"
sandbox_rm

echo "== a compacted owed reload overrides the abort limit =="
setup
owe $(( $(date +%s) - 120 ))
compacted_at $(( $(date +%s) - 30 ))
printf '5\n' > "$STATE/$SID.abort-count"
real_watcher_awaited
sweep_awaited
assert_eq "the reload is typed, and nothing else" "$(sent)" "$(reload_line)"
assert_no_file "no stuck flag is raised" "$STATE/$SID.stuck"
assert_no_file "the owed marker is gone" "$(OWED)"
sweep_awaited
assert_eq "it is typed once" "$(sent)" "$(reload_line)"
sandbox_rm

finish
