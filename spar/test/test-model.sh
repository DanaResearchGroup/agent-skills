#!/usr/bin/env bash
# Exercise the real launcher with isolated resolver and Codex stubs.
# The checks for Bash 3.2 (macOS) read the text of the launcher; they do not run the old shell.
set -euo pipefail
SKILL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home/.claude/skills/model-ladder/bin" "$WORK/bin"
export HOME="$WORK/home" PATH="$WORK/bin:$PATH"
unset SPAR_TIER
LADDER="$HOME/.claude/skills/model-ladder/bin/ladder.py"
cat > "$WORK/bin/codex" <<'STUB'
#!/usr/bin/env python3
import json, os, sys
with open(os.environ['CODEX_ARGV'], 'w') as f:
    json.dump(sys.argv[1:], f)
STUB
chmod +x "$WORK/bin/codex"
export CODEX_ARGV="$WORK/argv.json"
cat > "$LADDER" <<'STUB'
#!/usr/bin/env bash
[ "$1" = resolve ] || exit 2
case "$2" in
  review) printf 'review\tcodex\treview-model\tmedium\n' ;;
  hard) printf 'hard\tcodex\thard-model\txhigh\n' ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$LADDER"

check() {
  local label=$1 model=$2 effort=$3 mode
  for mode in fresh resume; do
    local args=()
    [ "$mode" = fresh ] || args+=(resume 'session id')
    args+=($'prompt with spaces\nand a newline' --skip-git-repo-check --json)
    bash "$SKILL_DIR/bin/spar-codex.sh" "${args[@]}"
    python3 - "$CODEX_ARGV" "$model" "$effort" "${args[@]}" <<'PY'
import json, sys
path, model, effort, *args = sys.argv[1:]
prefix = ['exec', '-s', 'read-only']
if args[0] == 'resume':
    prefix.append(args.pop(0))
if model:
    prefix += ['-m', model]
prefix += ['-c', f'model_reasoning_effort="{effort}"', '-c', 'approval_policy="never"']
expected = prefix + args
actual = json.load(open(path))
assert actual == expected, f'expected {expected!r}, got {actual!r}'
PY
    printf 'PASS: %s (%s)\n' "$label" "$mode"
  done
}
check 'default review' review-model medium
export SPAR_TIER=hard
check 'tier override hard' hard-model xhigh
unset SPAR_TIER
mv "$LADDER" "$LADDER.saved"
check 'resolver absent' '' high
mv "$LADDER.saved" "$LADDER"
cat > "$LADDER" <<'STUB'
#!/usr/bin/env bash
printf 'review\tcodex\tignored-model\tlow\n'
exit 1
STUB
check 'resolver failure' '' high

# Bash 3.2 does not know a negative substring length: "${value:1:-1}" stops the launcher there.
negative_length='\$\{[^:}]+:((\$\{[^}]*\}|[^:{}=?+-])(\$\{[^}]*\}|[^:{}])*)?:[[:space:]]*-'
# shellcheck disable=SC2016  # the text of an expansion, not its value
{
  for sample in '${value:1:-1}' '${value: 1 : -1}' '${value::-1}' '${value:${#cut}:-1}' \
    '${words[0]:1:-1}'; do
    grep -qE "$negative_length" <<< "$sample" ||
      { printf 'FAIL: the check misses %s\n' "$sample"; exit 1; }
  done
  for sample in '${1:-}' '${TIER:-a:-b}' '${value:1:2}' '${value: -1}' '${value#?}' \
    '${value:${cut:-1}}'; do
    ! grep -qE "$negative_length" <<< "$sample" ||
      { printf 'FAIL: the check wrongly finds %s\n' "$sample"; exit 1; }
  done
}
if found=$(grep -nE "$negative_length" "$SKILL_DIR/bin/spar-codex.sh"); then
  printf 'FAIL: negative substring length in spar-codex.sh: %s\n' "$found"
  exit 1
fi
printf 'PASS: no negative substring length\n'

# Before 4.4, Bash calls an empty array unbound under `set -u`. Only command_args always holds a
# word; each line that expands another array checks its length first.
# shellcheck disable=SC2016  # the text of an expansion, not its value
if found=$(grep -nE '\$\{[a-z_]+\[@\]\}' "$SKILL_DIR/bin/spar-codex.sh" |
  sed 's/"${command_args\[@\]}"//g' |
  grep -E '\$\{[a-z_]+\[@\]\}' |
  grep -vE '\[ \$\{#([a-z_]+)\[@\]\} -eq 0 \] \|\| command_args\+=\("\$\{\1\[@\]\}"\)$'); then
  printf 'FAIL: array expanded without a length check in spar-codex.sh: %s\n' "$found"
  exit 1
fi
printf 'PASS: no array expanded without a length check\n'

# The two pins, and the short list of options that a caller may pass.

# launch <args...> -- run the launcher; sets RC and ERRTXT, and leaves CODEX_ARGV only if codex ran
launch() {
  rm -f "$CODEX_ARGV"
  RC=0
  bash "$SKILL_DIR/bin/spar-codex.sh" "$@" 2> "$WORK/err" || RC=$?
  ERRTXT=$(cat "$WORK/err")
}

# passes <label> <expected caller args as JSON> <args...> -- codex gets the pins, then these args
passes() {
  local label=$1 expected=$2
  shift 2
  launch "$@"
  [ "$RC" = 0 ] || { printf 'FAIL: %s: exit %s: %s\n' "$label" "$RC" "$ERRTXT"; exit 1; }
  python3 - "$CODEX_ARGV" "$expected" <<'PY' || { printf 'FAIL: %s\n' "$label"; exit 1; }
import json, sys
actual, expected = json.load(open(sys.argv[1])), json.loads(sys.argv[2])
prefix = ['exec', '-s', 'read-only']
if expected[:1] == ['resume']:
    prefix.append(expected.pop(0))
prefix += ['-c', 'model_reasoning_effort="high"', '-c', 'approval_policy="never"']
assert actual == prefix + expected, f'expected {prefix + expected!r}, got {actual!r}'
PY
  printf 'PASS: %s\n' "$label"
}

# as_json <args...> -- the args as one JSON list
as_json() { python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@"; }

# unchanged <label> <args...> -- codex gets the caller's args as typed; fresh and resumed
unchanged() {
  local label=$1
  shift
  passes "$label (fresh)" "$(as_json "$@")" "$@"
  passes "$label (resume)" "$(as_json resume id "$@")" resume id "$@"
}

# refused_as_is <args...> -- exit 2 with the launcher's own single line, and codex never starts
refused_as_is() {
  launch "$@"
  if [ "$RC" != 2 ] || [ "$(wc -l < "$WORK/err")" != 1 ] || [ -e "$CODEX_ARGV" ] ||
     [[ $ERRTXT != 'spar-codex.sh: refused '* ]]; then
    printf 'FAIL: not refused: %q; exit %s: %s\n' "$*" "$RC" "$ERRTXT"
    exit 1
  fi
  printf 'PASS: refused: %q\n' "$*"
}

# refused <args...> -- the same, for a fresh call and for a resumed one
refused() {
  refused_as_is "$@"
  refused_as_is resume 'session id' "$@"
}

# The calls in the reference files, taken from their text, reach codex in the order typed.
# caller_line <file> <text in the line> -- sets CALL to the arguments of that spar-codex.sh call
caller_line() {
  local line
  line=$(grep -F 'bin/spar-codex.sh ' "$SKILL_DIR/references/$1" | grep -F -- "$2") || true
  [ -n "$line" ] && [ "$(wc -l <<< "$line")" = 1 ] ||
    { printf 'FAIL: %s: not one call with %s\n' "$1" "$2"; exit 1; }
  line=${line#*bin/spar-codex.sh }
  eval "CALL=(${line%% < /dev/null*})"
}
# shellcheck disable=SC2034  # the lines from the reference files use these
PROMPT=$'Find every "fault".\n--trust is not an option here' HANDOFF_PROMPT=$'You are\nreplaced' \
  REPO_ROOT="$WORK/a repo" SESSION_ID=11-22 OLD_SID=33-44
# shellcheck disable=SC2016  # the text of the reference file, not its value
{
  caller_line invoke.md '-C "$REPO_ROOT"'
  passes 'caller: first round' "$(as_json "$PROMPT" -C "$WORK/a repo" --skip-git-repo-check \
    --enable web_search_cached --json)" "${CALL[@]}"
  caller_line invoke.md 'resume "$SESSION_ID"'
  passes 'caller: later round' "$(as_json resume 11-22 "$PROMPT" --skip-git-repo-check \
    --enable web_search_cached --json)" "${CALL[@]}"
  caller_line auto-handoff.md 'resume "$OLD_SID"'
  passes 'caller: handoff' "$(as_json resume 33-44 "$HANDOFF_PROMPT" --skip-git-repo-check \
    --json)" "${CALL[@]}"
}

nbsp=$'\xc2\xa0' em=$'\xe2\x80\x83'
for locale in C C.UTF-8; do
  export LC_ALL=$locale
  printf 'locale %s\n' "$locale"

  # Options that let something run outside the sandbox, or that no caller uses.
  for option in --trust --dangerously-bypass-hook-trust --cloud --oss --worktree --last \
    --ignore-rules --yolo --dangerously-bypass-approvals-and-sandbox --full-auto --approve-for-me \
    --not-yet-known -h; do
    refused prompt "$option"
    refused "$option" prompt
  done
  for option in --remote --disable --add-dir --config-file --profile --model --image \
    --output-last-message -m -i -o -p; do
    refused prompt "$option" x
    refused prompt "$option=x"
  done
  refused prompt -px
  refused prompt -mx

  # One feature only, and a value where the option needs one.
  refused prompt --enable other
  refused prompt --enable=other
  refused prompt --enable web_search_cached,other
  refused prompt --enable
  refused prompt -C
  refused prompt -C --trust
  # Each option passes in one spelling only.
  refused prompt -Cx
  refused prompt -C=x
  refused prompt --cd x
  refused prompt --enable=web_search_cached
  refused prompt --json=true
  refused prompt --skip-git

  # Another sandbox mode or approval policy, and a pin in a spelling that is not listed.
  for flag in -s --sandbox; do
    for value in workspace-write danger-full-access READ-ONLY 'read-only ' ''; do
      refused prompt "$flag" "$value"
      refused prompt "$flag=$value"
    done
    refused prompt "$flag"
  done
  for flag in -a --ask-for-approval; do
    refused prompt "$flag" on-request
    refused prompt "$flag=on-request"
    refused prompt "$flag" NEVER
    refused prompt "$flag"
  done
  refused prompt -sdanger-full-access
  refused prompt -aon-request
  refused prompt -sread-only
  refused prompt --sandbox read-only
  refused prompt --ask-for-approval=never
  refused prompt -s read-only -s danger-full-access

  # Every setting but the pins and the effort, in each spelling that Codex takes.
  for setting in 'notify=["x"]' notify=x 'mcp_servers.x.command="x"' 'mcp_servers={x={command="x"}}' \
    'projects."/x".trust_level="trusted"' 'profile="x"' 'profiles.x.sandbox_mode="read-only"' \
    'default_permissions=":workspace"' 'model="x"' 'hooks.x=1' \
    'sandbox_mode="workspace-write"' sandbox_mode=danger-full-access 'sandbox_mode="READ-ONLY"' \
    'sandbox_mode = "workspace-write"' sandbox_mode 'sandbox_mode="read-only' \
    'approval_policy="on-request"' approval_policy=untrusted 'approval_policy.granular.rules=true' \
    "${nbsp}notify=x" "notify$em=x" "${nbsp}sandbox_mode=read-only" "sandbox_mode$em=read-only" \
    "sandbox_mode=${nbsp}read-only" "${em}model_reasoning_effort=high" ' sandbox_mode=read-only' \
    model_reasoning_effort model_reasoning_effort= model_reasoning_effort.x=high \
    'model_reasoning_effort=["high"]' $'model_reasoning_effort="high"\nnotify=["x"]' \
    $'sandbox_mode=read-only\nnotify=["x"]' ''; do
    refused prompt -c "$setting"
    refused prompt "-c$setting"
    refused prompt "-c=$setting"
    refused prompt --config "$setting"
    refused prompt "--config=$setting"
  done
  refused prompt -c
  refused prompt -c -s read-only approval_policy=on-request

  # An option stands where the prompt stands, or a word too many follows the prompt.
  refused '-explain this'
  refused $'--- a/file\n+++ b/file'
  refused prompt second

  # A lone word that codex exec takes as its own command, before or after the prompt.
  for word in resume fork review help; do
    refused_as_is --json "$word"
    refused_as_is -C "$WORK" "$word" --json
    refused_as_is prompt "$word"
    unchanged "command word after --: $word" --json -- "$word"
  done
  for word in fork review help; do refused_as_is "$word"; done
  passes 'command word as the resumed prompt' '["resume", "id", "review"]' resume id review

  # A pin repeated with its value: a flag is dropped, since codex takes `-s` once.
  for flag in '-s read-only' '-a never'; do
    read -ra words <<< "$flag"
    passes "repeated pin $flag (fresh)" '["prompt", "--json"]' prompt "${words[@]}" --json
    passes "repeated pin $flag (resume)" '["resume", "id", "prompt", "--json"]' \
      resume id prompt "${words[@]}" --json
  done
  for setting in sandbox_mode=read-only 'sandbox_mode="read-only"' "sandbox_mode='read-only'" \
    'approval_policy="never"' "approval_policy='never'" approval_policy=never \
    model_reasoning_effort=low \
    'model_reasoning_effort="xhigh"' "model_reasoning_effort='low'"; do
    unchanged "setting $setting" prompt -c "$setting"
  done

  # Prompt text is not judged: a positional prompt, one after --, or one on stdin.
  unchanged 'text after --' --json -- --trust -c notify=x -m x --enable other "${nbsp}profile=x" -C
  unchanged 'prompt that names options' 'use --yolo and -c sandbox_mode=danger-full-access'
  unchanged 'prompt that is a setting' approval_policy=on-request
  unchanged 'prompt with line breaks and quotes' $'a "b" \'c\'\n--trust\n\n$(d) `e`\n'
  unchanged 'empty prompt' '' --json
  unchanged 'prompt that starts with a command word' 'review this change'
  unchanged 'prompt on stdin' -
done
unset LC_ALL
passes 'no arguments' '[]'

# A path is passed on as typed; the launcher neither resolves nor expands it.
mkdir -p "$WORK/real" "$WORK/a \"b\" 'c'" "$WORK/closed/inside"
ln -s "$WORK/nowhere" "$WORK/dangling"
ln -s "$WORK/loop-b" "$WORK/loop-a"; ln -s "$WORK/loop-a" "$WORK/loop-b"
ln -s "$WORK/real" "$WORK/dir-link"
chmod 000 "$WORK/closed"
trap 'chmod 700 "$WORK/closed"; rm -rf "$WORK"' EXIT
# shellcheck disable=SC2088  # the unexpanded ~ is the case under test
for path in "$WORK/dangling" "$WORK/loop-a" "$WORK/dir-link" '~/project' ../relative/dir \
  "$WORK/a \"b\" 'c'" "$WORK/closed/inside" "$WORK/none-*"; do
  unchanged "path as typed: ${path#"$WORK/"}" prompt -C "$path"
done
