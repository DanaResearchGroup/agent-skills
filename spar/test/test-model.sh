#!/usr/bin/env bash
# Exercise the real launcher with isolated resolver and Codex stubs.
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

# The two pins: the read-only sandbox, and no approval request.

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

# refused <args...> -- exit 2 with one line, and codex never starts; fresh and resumed
refused() {
  local mode args
  for mode in fresh resume; do
    args=("$@")
    [ "$mode" = fresh ] || args=(resume 'session id' "$@")
    launch "${args[@]}"
    if [ "$RC" != 2 ] || [ "$(wc -l < "$WORK/err")" != 1 ] || [ -e "$CODEX_ARGV" ]; then
      printf 'FAIL: not refused (%s): %q; exit %s: %s\n' "$mode" "$*" "$RC" "$ERRTXT"
      exit 1
    fi
  done
  printf 'PASS: refused: %q\n' "$*"
}

# Another sandbox mode or approval policy, in each spelling that Codex takes.
for flag in -s --sandbox; do
  for value in workspace-write danger-full-access READ-ONLY 'read-only ' ''; do
    refused prompt "$flag" "$value"
    refused prompt "$flag=$value"
  done
  refused prompt "$flag"
done
refused prompt -sdanger-full-access
for flag in -a --ask-for-approval; do
  refused prompt "$flag" on-request
  refused prompt "$flag=on-request"
  refused prompt "$flag" NEVER
done
refused prompt -aon-request

# The flags that skip or replace both, and a config profile.
for flag in --yolo --dangerously-bypass-approvals-and-sandbox --full-auto --approve-for-me; do
  refused prompt "$flag"
  refused "$flag" prompt
done
refused prompt -p loose
refused prompt -ploose
refused prompt -p=loose
refused prompt --profile loose
refused prompt --profile=loose

# A second -c for one of the two keys, or for a key that sets them another way.
for setting in \
  'sandbox_mode="workspace-write"' 'sandbox_mode=danger-full-access' 'sandbox_mode="READ-ONLY"' \
  'sandbox_mode = "workspace-write"' $'\tsandbox_mode\t=danger-full-access' \
  $'\xc2\xa0sandbox_mode=danger-full-access' 'sandbox_mode' \
  'approval_policy="on-request"' 'approval_policy=untrusted' 'approval_policy = "Never"' \
  'approval_policy.granular.rules=true' \
  'default_permissions=":danger-full-access"' 'default_permissions = ":workspace"' \
  'profile="loose"' ' profile = "loose"' 'profiles.loose.sandbox_mode="danger-full-access"'; do
  refused prompt -c "$setting"
  refused prompt "-c$setting"
  refused prompt "-c=$setting"
  refused prompt --config "$setting"
  refused prompt "--config=$setting"
done

# Codex trims Unicode spaces from a key. None of them hides a profile, in any locale of the caller.
nbsp=$'\xc2\xa0' em=$'\xe2\x80\x83' ideographic=$'\xe3\x80\x80'
for locale in C C.UTF-8; do
  (
    export LC_ALL=$locale
    for name in profile profiles profiles.loose.model; do
      for key in "$nbsp$name" "$em$name" "$ideographic$name" "$name$nbsp" "$name$em" \
        "$name$ideographic" "$nbsp$ideographic$name" "$name$em$nbsp" "$em$nbsp$name$ideographic"; do
        refused prompt -c "$key=\"loose\""
        refused prompt "-c$key=\"loose\""
        refused prompt --config "$key=\"loose\""
        refused prompt "--config=$key=\"loose\""
      done
    done
    refused prompt -c "profiles$nbsp.loose.model=x"
    # A right pin inside a profile is still a profile.
    refused prompt -c 'profiles.loose.sandbox_mode="read-only"'
    refused prompt -c 'profiles.loose.approval_policy="never"'
    # Such a space around the value of a pin never lets a loose value through.
    for space in "$nbsp" "$em" "$ideographic"; do
      refused prompt -c "sandbox_mode=$space\"danger-full-access\"$space"
      refused prompt -c "approval_policy=$space\"on-request\"$space"
    done

    # A key that only holds the word is no profile, and prompt text after -- is not judged.
    for setting in model_profile=x my.profile_name=x "${nbsp}model_profile=x"; do
      for start in '' 'resume id '; do
        read -ra args <<< "${start}prompt"
        for form in -c --config; do
          json=$(python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' \
            "${args[@]}" "$form" "$setting" "$form=$setting")
          passes "$locale: ${start}$form $setting" "$json" "${args[@]}" "$form" "$setting" "$form=$setting"
        done
        json=$(python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "${args[@]}" "-c$setting")
        passes "$locale: ${start}-c$setting" "$json" "${args[@]}" "-c$setting"
      done
    done
    json=$(python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' -- -c "${nbsp}profile=loose")
    passes "$locale: profile after --" "$json" -- -c "${nbsp}profile=loose"
    json=$(python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' \
      resume id -- -c "${nbsp}profile=loose")
    passes "$locale: profile after -- (resume)" "$json" resume id -- -c "${nbsp}profile=loose"
  )
done

# A loose value after a right one, and a -c whose value shows only once the repeated pin is dropped.
refused prompt -s read-only -s danger-full-access
refused prompt -c 'sandbox_mode="read-only"' -c 'sandbox_mode="workspace-write"'
refused prompt -c -s read-only approval_policy=on-request
refused prompt --config --sandbox=read-only approval_policy=on-request

# The refusal stays one line when the argument holds a newline.
refused prompt -c $'sandbox_mode=\n"workspace-write"'

# The right value repeated by the caller passes. A repeated -s is dropped: codex refuses two.
for spelling in '-s read-only' '--sandbox read-only' -sread-only -s=read-only --sandbox=read-only \
  '-a never' --ask-for-approval=never; do
  read -ra words <<< "$spelling"
  passes "repeated pin $spelling (fresh)" '["prompt", "--json"]' prompt "${words[@]}" --json
  passes "repeated pin $spelling (resume)" '["resume", "id", "prompt", "--json"]' \
    resume id prompt "${words[@]}" --json
done
for setting in sandbox_mode=read-only 'sandbox_mode="read-only"' "sandbox_mode = 'read-only' " \
  'approval_policy="never"' 'approval_policy = never'; do
  json=$(python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' resume id prompt -c "$setting")
  passes "repeated setting $setting" "$json" resume id prompt -c "$setting"
done

# Prompt text is not judged: a positional prompt, one after --, or one on stdin.
passes 'prompt that names the flags' '["use --yolo and -c sandbox_mode=danger-full-access"]' \
  'use --yolo and -c sandbox_mode=danger-full-access'
passes 'prompt that is a setting' '["approval_policy=on-request"]' approval_policy=on-request
passes 'flag after --' '["--json", "--", "--yolo"]' --json -- --yolo
passes 'sandbox flag after --' '["resume", "id", "--", "-s danger-full-access"]' \
  resume id -- '-s danger-full-access'
passes 'prompt on stdin' '["-"]' - <<< '--yolo -s danger-full-access'
passes 'no arguments' '[]'

# Other options and their values reach codex as they are.
passes 'other settings' '["-m", "other", "-c", "model_verbosity=\"low\"", "--enable", "web_search_cached", "p"]' \
  -m other -c 'model_verbosity="low"' --enable web_search_cached p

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
  json=$(python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' prompt -C "$path" -o "$path")
  passes "path as typed: ${path#"$WORK/"}" "$json" prompt -C "$path" -o "$path"
done
