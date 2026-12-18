#!/usr/bin/env bash
# pm-nudge-compose.py loads its API key from its own file when the environment
# has none (I-1116). Launchers strip secret-named variables before a worker
# starts, so the composer must not depend on inheriting ANTHROPIC_API_KEY.
#
# NOTHING here reads a real key file or reaches the network. HOME points into
# the sandbox, every key file is a fake under $SB holding `sk-test-fake`, and
# `anthropic` is a fake package placed first on PYTHONPATH
# (fixtures/fake-anthropic): its client records only WHERE the key came from (a
# label), never the key.

. "$(dirname "$0")/lib.sh"

FAKE=sk-test-fake

setup_key() {
  sandbox_new
  mkdir -p "$SB/home/.config/anthropic" "$SB/fakesdk/anthropic"
  # The fake SDK is shared with test-pm-nudge.sh; see its docstring.
  cp "$SKILL_DIR/test/fixtures/fake-anthropic/anthropic/__init__.py" "$SB/fakesdk/anthropic/"
  : > "$SB/sdk.log"
  ALL_OUT=""
}

# Run the real composer. Extra env assignments go first ($@), e.g.
# PM_NUDGE_KEY_FILE=... or ANTHROPIC_API_KEY=sk-test-env.
compose() {
  OUT=$(printf '{"baseline":"anchor"}' | env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN \
          -u PM_NUDGE_KEY_FILE HOME="$SB/home" PYTHONPATH="$SB/fakesdk" "$@" \
          python3 -s "$BIN/pm-nudge-compose.py" 2>"$SB/err"); RC=$?
  ERR=$(cat "$SB/err")
  ALL_OUT="$ALL_OUT$OUT$ERR"
}

keyfile() { # $1 = path, $2 = mode, $3.. = lines
  local p=$1 m=$2; shift 2
  printf '%s\n' "$@" > "$p"; chmod "$m" "$p"
}

sdk_log() { cat "$SB/sdk.log"; }

# =============================================================================
echo "== the environment key wins over any key file =="
setup_key
keyfile "$SB/key" 600 "export ANTHROPIC_API_KEY=$FAKE"
compose ANTHROPIC_API_KEY=sk-test-env PM_NUDGE_KEY_FILE="$SB/key"
assert_eq "exit 0" "$RC" 0
assert_eq "the client used the env key" "$(sdk_log)" "key_source=env"
: > "$SB/sdk.log"
keyfile "$SB/key" 644 "export ANTHROPIC_API_KEY=$FAKE"
compose ANTHROPIC_API_KEY=sk-test-env PM_NUDGE_KEY_FILE="$SB/key"
assert_eq "an env key means the file is never checked (a 644 file is no error)" "$RC" 0
assert_eq "and the env key is used" "$(sdk_log)" "key_source=env"
: > "$SB/sdk.log"
compose ANTHROPIC_AUTH_TOKEN=sk-test-env PM_NUDGE_KEY_FILE="$SB/key"
assert_eq "ANTHROPIC_AUTH_TOKEN alone still counts as an env key" "$RC" 0
assert_eq "and the SDK takes it from the env" "$(sdk_log)" "key_source=env-auth-token"
assert_not_contains "no key value on stdout or stderr" "$ALL_OUT" "$FAKE"
sandbox_rm

# =============================================================================
echo "== no env key: the default file ~/.config/anthropic/env is used =="
setup_key
keyfile "$SB/home/.config/anthropic/env" 600 \
  "# a comment" "export OTHER_API_KEY=sk-test-other" "export ANTHROPIC_API_KEY=$FAKE"
compose
assert_eq "exit 0" "$RC" 0
assert_eq "the client got the file key" "$(sdk_log)" "key_source=file"
assert_contains "the nudge is printed" "$OUT" "fleet is done"
assert_not_contains "no key value on stdout or stderr" "$ALL_OUT" "$FAKE"
sandbox_rm

echo "== quoted and unexported forms parse; the last assignment wins =="
setup_key
for line in "ANTHROPIC_API_KEY=$FAKE" "export ANTHROPIC_API_KEY=\"$FAKE\"" \
            "  export ANTHROPIC_API_KEY='$FAKE'  "; do
  : > "$SB/sdk.log"
  keyfile "$SB/home/.config/anthropic/env" 600 "$line"
  compose
  assert_eq "parsed: $(printf '%s' "$line" | sed "s/$FAKE/<fake>/")" "$(sdk_log)" "key_source=file"
done
: > "$SB/sdk.log"
keyfile "$SB/home/.config/anthropic/env" 600 "ANTHROPIC_API_KEY=sk-test-old" "ANTHROPIC_API_KEY=$FAKE"
compose
assert_eq "the last assignment wins, as in a shell" "$(sdk_log)" "key_source=file"
assert_not_contains "no key value on stdout or stderr" "$ALL_OUT" "$FAKE"
sandbox_rm

echo "== the file is parsed, never executed =="
setup_key
keyfile "$SB/home/.config/anthropic/env" 600 "touch $SB/executed" "ANTHROPIC_API_KEY=\$(touch $SB/executed2)"
compose
assert_no_file "a command line in the file never runs" "$SB/executed"
assert_no_file "a command substitution in the value never runs" "$SB/executed2"
sandbox_rm

# =============================================================================
echo "== PM_NUDGE_KEY_FILE is honoured over the default file =="
setup_key
keyfile "$SB/home/.config/anthropic/env" 600 "export ANTHROPIC_API_KEY=sk-test-home"
keyfile "$SB/elsewhere" 600 "ANTHROPIC_API_KEY=$FAKE"
compose PM_NUDGE_KEY_FILE="$SB/elsewhere"
assert_eq "exit 0" "$RC" 0
assert_eq "the client got the PM_NUDGE_KEY_FILE key" "$(sdk_log)" "key_source=file"
: > "$SB/sdk.log"
compose PM_NUDGE_KEY_FILE="$SB/missing"
assert_eq "a named file that is missing is refused, not replaced by the default" "$RC" 1
assert_contains "and the refusal names it" "$ERR" "$SB/missing"
assert_eq "no client was built" "$(sdk_log)" ""
assert_not_contains "no key value on stdout or stderr" "$ALL_OUT" "$FAKE"
sandbox_rm

# =============================================================================
echo "== a key file others can read is refused =="
setup_key
keyfile "$SB/home/.config/anthropic/env" 644 "export ANTHROPIC_API_KEY=$FAKE"
compose
assert_eq "mode 644: exit 1" "$RC" 1
assert_contains "the refusal names the file" "$ERR" "$SB/home/.config/anthropic/env"
assert_contains "and says why" "$ERR" "readable by group or others"
assert_not_contains "without a traceback" "$ERR" "Traceback"
assert_eq "no client was built" "$(sdk_log)" ""
keyfile "$SB/home/.config/anthropic/env" 640 "export ANTHROPIC_API_KEY=$FAKE"
compose
assert_eq "mode 640 is refused too" "$RC" 1
assert_not_contains "no key value on stdout or stderr" "$ALL_OUT" "$FAKE"
sandbox_rm

echo "== a key file with a group or other execute bit is refused =="
# Any group or other permission bit refuses the file (mode & 0o077), so the
# execute bits alone must refuse it too: 0601 and 0610 carry no read or write bit.
setup_key
for m in 601 610; do
  : > "$SB/sdk.log"
  keyfile "$SB/home/.config/anthropic/env" "$m" "export ANTHROPIC_API_KEY=$FAKE"
  compose
  assert_eq "mode $m: exit 1" "$RC" 1
  assert_contains "mode $m: the refusal names the file, the mode and the fix" "$ERR" \
    "key file $SB/home/.config/anthropic/env has mode $m, executable by group or others; chmod 600 it"
  assert_not_contains "mode $m: without a traceback" "$ERR" "Traceback"
  assert_eq "mode $m: one line on stderr" "$(printf '%s\n' "$ERR" | wc -l)" 1
  assert_eq "mode $m: no client was built" "$(sdk_log)" ""
done
assert_not_contains "no key value on stdout or stderr" "$ALL_OUT" "$FAKE"
sandbox_rm

echo "== a key file the user does not own is refused =="
# The owner check runs on the open descriptor before any byte is read. The
# fixture is a file another uid owns: as root, a sandbox file chowned away;
# otherwise a system file (no chown without root). Where no such file exists
# (root that cannot chown, or a system file this uid owns) the case is skipped,
# never passed. NUDGE_TEST_OTHER_OWNED_FILE overrides the fixture (a seam: point
# it at a file this uid owns to see the skip).
other_owned_file() {
  if [ -n "${NUDGE_TEST_OTHER_OWNED_FILE:-}" ]; then
    printf '%s' "$NUDGE_TEST_OTHER_OWNED_FILE"; return
  fi
  if [ "$(id -ru)" = 0 ]; then
    keyfile "$SB/other-owned" 600 "export ANTHROPIC_API_KEY=$FAKE"
    if chown 65534 "$SB/other-owned" 2>/dev/null; then
      printf '%s' "$SB/other-owned"; return
    fi
  fi
  printf '%s' /etc/passwd
}
setup_key
fixture=$(other_owned_file)
owner=$(stat -c %u "$fixture" 2>/dev/null)
if [ -z "$owner" ] || [ "$owner" = "$(id -ru)" ]; then
  _skip "another uid's key file is refused" \
    "no file owned by another uid here (fixture $fixture, owner ${owner:-unknown}, uid $(id -ru))"
else
  compose PM_NUDGE_KEY_FILE="$fixture"
  assert_eq "another uid's file: exit 1" "$RC" 1
  assert_contains "and the refusal says why" "$ERR" "is not owned by uid $(id -ru)"
  assert_eq "no client was built" "$(sdk_log)" ""
fi
sandbox_rm

echo "== a key-file path that is a folder or a FIFO is refused in one line =="
# os.open succeeds on a folder (and, with O_NONBLOCK, on a FIFO); the
# regular-file check must run on the raw descriptor, before any wrap that
# could raise first.
setup_key
mkdir "$SB/keydir"
compose PM_NUDGE_KEY_FILE="$SB/keydir"
assert_eq "a folder: exit 1" "$RC" 1
assert_contains "the refusal names the folder and says why" "$ERR" \
  "key file $SB/keydir is not a regular file"
assert_not_contains "without a traceback" "$ERR" "Traceback"
assert_eq "one line on stderr" "$(printf '%s\n' "$ERR" | wc -l)" 1
assert_eq "no client was built" "$(sdk_log)" ""
mkfifo "$SB/keyfifo"
compose PM_NUDGE_KEY_FILE="$SB/keyfifo"
assert_eq "a FIFO: exit 1" "$RC" 1
assert_contains "the refusal names the FIFO and says why" "$ERR" \
  "key file $SB/keyfifo is not a regular file"
assert_not_contains "without a traceback" "$ERR" "Traceback"
assert_eq "one line on stderr" "$(printf '%s\n' "$ERR" | wc -l)" 1
assert_eq "no client was built" "$(sdk_log)" ""
sandbox_rm

echo "== no env key and no file: refused, naming every place it looked =="
setup_key
compose
assert_eq "exit 1, as before" "$RC" 1
assert_contains "names ANTHROPIC_API_KEY" "$ERR" "ANTHROPIC_API_KEY"
assert_contains "names ANTHROPIC_AUTH_TOKEN" "$ERR" "ANTHROPIC_AUTH_TOKEN"
assert_contains "names the default key file" "$ERR" "$SB/home/.config/anthropic/env"
assert_contains "names the override variable" "$ERR" "PM_NUDGE_KEY_FILE"
assert_eq "no client was built" "$(sdk_log)" ""
keyfile "$SB/home/.config/anthropic/env" 600 "export OTHER=1" "ANTHROPIC_API_KEY="
compose
assert_eq "a file with no usable ANTHROPIC_API_KEY line: exit 1" "$RC" 1
assert_contains "and the refusal names the file" "$ERR" "$SB/home/.config/anthropic/env"
printf 'ANTHROPIC_API_KEY=%s\n\377\376\n' "$FAKE" > "$SB/home/.config/anthropic/env"
chmod 600 "$SB/home/.config/anthropic/env"
compose
assert_eq "a file that is not UTF-8: exit 1" "$RC" 1
assert_not_contains "without a traceback" "$ERR" "Traceback"
assert_not_contains "no key value on stdout or stderr" "$ALL_OUT" "$FAKE"
sandbox_rm

# =============================================================================
echo "== V1: with the file fallback removed, the file test fails =="
setup_key
keyfile "$SB/home/.config/anthropic/env" 600 "export ANTHROPIC_API_KEY=$FAKE"
grep -qx ' *api_key = load_key_file(path)' "$BIN/pm-nudge-compose.py" \
  || _fail "V1: the fallback line to remove is missing" ""
sed -i 's/^\( *\)api_key = load_key_file(path)$/\1api_key = None/' "$BIN/pm-nudge-compose.py"
if grep -q 'api_key = load_key_file(path)' "$BIN/pm-nudge-compose.py"; then
  _fail "V1: the patch did not apply" ""
fi
compose
assert_eq "V1: without the fallback the composer refuses" "$RC" 1
assert_eq "V1: no client was built" "$(sdk_log)" ""
sandbox_rm

finish
