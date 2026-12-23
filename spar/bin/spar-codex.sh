#!/usr/bin/env bash
# Launch Codex with an optional model-ladder choice. Each call runs in the read-only sandbox and
# never asks for an approval. A caller argument that would loosen either one is refused with exit 2;
# the other arguments reach Codex as they are.
# The tests prove which arguments Codex gets, fresh and resumed. They do not prove that Codex obeys
# them: only a real call that tries to write shows that.
set -euo pipefail

refuse() {
  printf 'spar-codex.sh: refused %s: a review call stays read-only and never asks for an approval\n' \
    "${1//$'\n'/ }" >&2
  exit 2
}

# judge_flag <flag> <value> -- the caller may repeat a pin, not change it
judge_flag() {
  case "$1=$2" in
    -s=read-only|--sandbox=read-only|-a=never|--ask-for-approval=never) ;;
    *) refuse "$1 $2" ;;
  esac
}

# names_profile <key> -- the key is `profile`, `profiles` or `profiles.<anything>`, with any bytes
# around the name that a key cannot hold. In the C locale each byte of a Unicode space is one of
# those; [[:space:]] misses some of these spaces, and which ones depends on the caller's locale.
names_profile() {
  local LC_ALL=C
  [[ $1 =~ ^[^A-Za-z0-9_.-]*profiles?[^A-Za-z0-9_.-]*(\.|$) ]]
}

# judge_setting <key=value> -- the same for the value of a -c. Codex trims the key, also of Unicode
# spaces, so match the name anywhere in it.
judge_setting() {
  local key=${1%%=*} value=${1#*=} pin
  # First, as a profile can hold a right pin: profiles.<name>.sandbox_mode="read-only".
  ! names_profile "$key" || refuse "-c $1"
  case "$key" in
    *sandbox_mode*) pin=read-only ;;
    *approval_policy*) pin=never ;;
    # Codex has more names for a sandbox choice: a permission profile, and a config profile.
    *default_permissions*) refuse "-c $1" ;;
    *) return 0 ;;
  esac
  # A space that [[:space:]] does not know makes the value differ from the pin: refused.
  [[ $value =~ ^[[:space:]]*(\"$pin\"|\'$pin\'|$pin)[[:space:]]*$ ]] || refuse "-c $1"
}

# `-s` stands before `resume`, which does not take it. It also wins over a sandbox that the user's
# config or a resumed session carries.
command_args=(codex exec -s read-only)
if [ "${1:-}" = resume ]; then
  command_args+=(resume)
  shift
fi

caller_args=()
last=
while [ $# -gt 0 ]; do
  arg=$1
  shift
  case "$arg" in
    --)  # only prompt text follows
      caller_args+=(-- "$@")
      break
      ;;
    --yolo|--yolo=*|--dangerously-bypass-approvals-and-sandbox*|--full-auto*|--approve-for-me*)
      refuse "$arg"
      ;;
    -p*|--profile|--profile=*) refuse "$arg" ;;
    # A repeated pin is judged and dropped: Codex takes `-s` once, and `exec` has no `-a`.
    -s|--sandbox|-a|--ask-for-approval)
      judge_flag "$arg" "${1-}"
      shift
      continue
      ;;
    --sandbox=*|--ask-for-approval=*) judge_flag "${arg%%=*}" "${arg#*=}"; continue ;;
    -s*|-a*) value=${arg:2}; judge_flag "${arg:0:2}" "${value#=}"; continue ;;
    --config=*) judge_setting "${arg#*=}" ;;
    -c?*) value=${arg:2}; judge_setting "${value#=}" ;;
    *)
      # Judge what follows a -c in the arguments Codex gets, not in those the caller typed: a
      # dropped pin can stand between them.
      case "$last" in -c|--config) judge_setting "$arg" ;; esac
      ;;
  esac
  caller_args+=("$arg")
  last=$arg
done

model_args=()
effort=high
ladder="$HOME/.claude/skills/model-ladder/bin/ladder.py"
if [ -x "$ladder" ] && resolved=$("$ladder" resolve "${SPAR_TIER:-review}" 2>/dev/null); then
  IFS=$'\t' read -r tier harness model resolved_effort extra <<< "$resolved"
  # A non-Codex or incomplete result cannot supply a Codex model choice.
  if [ "$tier" = "${SPAR_TIER:-review}" ] && [ "$harness" = codex ] &&
     [ -n "$model" ] && [ -z "$extra" ]; then
    case "$resolved_effort" in
      none|minimal|low|medium|high|xhigh)
        model_args=(-m "$model")
        effort=$resolved_effort
        ;;
    esac
  fi
fi
exec "${command_args[@]}" "${model_args[@]}" -c "model_reasoning_effort=\"$effort\"" \
  -c 'approval_policy="never"' "${caller_args[@]}"
