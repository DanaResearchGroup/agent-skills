#!/usr/bin/env bash
# pm-nudge-compose.py loads its API key from its own file when the environment
# has none (I-1116). Launchers strip secret-named variables before a worker
# starts, so the composer must not depend on inheriting ANTHROPIC_API_KEY.
#
# NOTHING here reads a real key file or reaches the network. HOME points into
# the sandbox, every key file is a fake under $SB holding `sk-test-fake`, and
# `anthropic` is a fake package placed first on PYTHONPATH: its client records
# only WHERE the key came from (a label), never the key.

. "$(dirname "$0")/lib.sh"

FAKE=sk-test-fake

setup_key() {
  sandbox_new
  mkdir -p "$SB/home/.config/anthropic" "$SB/fakesdk/anthropic"
  cat > "$SB/fakesdk/anthropic/__init__.py" <<'PY'
import os


class APIError(Exception):
    pass


class APIStatusError(APIError):
    status_code = 0


class AuthenticationError(APIStatusError):
    pass


class PermissionDeniedError(APIStatusError):
    pass


class NotFoundError(APIStatusError):
    pass


class BadRequestError(APIStatusError):
    pass


class RateLimitError(APIStatusError):
    pass


class APIConnectionError(APIError):
    pass


class _Block:
    type = "text"
    text = "Your fleet is done; collect and say what is next."


class _Usage:
    input_tokens = 10
    output_tokens = 5


class _Resp:
    content = [_Block()]
    usage = _Usage()


class _Messages:
    def create(self, **kwargs):
        return _Resp()


class Anthropic:
    def __init__(self, api_key=None, **kwargs):
        # Compare, label, record the label. Never write a key value.
        env = os.environ
        if api_key is not None:
            src = "file" if api_key == "sk-test-fake" else "arg-other"
        elif env.get("ANTHROPIC_API_KEY") == "sk-test-env":
            src = "env"
        elif env.get("ANTHROPIC_AUTH_TOKEN") == "sk-test-env":
            src = "env-auth-token"
        else:
            src = "none"
        with open(os.path.join(env["SB"], "sdk.log"), "a") as fh:
            fh.write("key_source=%s\n" % src)
        self.messages = _Messages()
PY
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

echo "== a key file the user does not own is refused =="
# No chown without root, so point at a system file another uid owns. The owner
# check runs on the open descriptor before any byte is read.
setup_key
if [ "$(stat -c %u /etc/passwd)" != "$(id -u)" ]; then
  compose PM_NUDGE_KEY_FILE=/etc/passwd
  assert_eq "another uid's file: exit 1" "$RC" 1
  assert_contains "and the refusal says why" "$ERR" "is not owned by uid $(id -u)"
  assert_eq "no client was built" "$(sdk_log)" ""
else
  _fail "/etc/passwd is owned by this uid; the owner check is untested here" ""
fi
sandbox_rm

# =============================================================================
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
