#!/usr/bin/env bash
# Launch Codex with an optional model-ladder choice. Each call runs in the read-only sandbox and
# never asks for an approval. Only the options listed here pass, each in this spelling:
#   -C <folder>  --skip-git-repo-check  --enable web_search_cached  --json
#   -c model_reasoning_effort=<value>
#   the pins with the pinned value: -s read-only, -a never, -c sandbox_mode=read-only,
#   -c approval_policy=never (the value of a -c may stand in quotes)
# The prompt passes too, and after `resume` the session id and the prompt. Any other argument is
# refused with exit 2, and Codex does not start. Text after `--` is prompt text and is not judged.
# The tests prove which arguments Codex gets, fresh and resumed. They do not prove that Codex obeys
# them: only a real call that tries to write shows that. What the user's own Codex settings start
# (a notify command, MCP servers, hooks) is not visible here.
set -euo pipefail

refuse() {
  printf 'spar-codex.sh: refused %s: only the options listed in this script pass; put prompt text after --\n' \
    "${1//$'\n'/ }" >&2
  exit 2
}

# setting_passes <key=value> -- a pin with its own value, or the reasoning effort as one plain word;
# the value may stand in quotes
setting_passes() {
  [[ $1 = *=* ]] || return 1
  local key=${1%%=*} value=${1#*=}
  case "$value" in \"*\"|\'*\') value=${value#?}; value=${value%?} ;; esac
  case "$key" in
    sandbox_mode) [ "$value" = read-only ] ;;
    approval_policy) [ "$value" = never ] ;;
    model_reasoning_effort) [[ $value =~ ^[A-Za-z0-9_-]+$ ]] ;;
    *) return 1 ;;
  esac
}

# `-s` stands before `resume`, which does not take it. It also wins over a sandbox that the user's
# config or a resumed session carries.
command_args=(codex exec -s read-only)
mode=fresh
words_left=1  # the prompt
if [ "${1:-}" = resume ]; then
  command_args+=(resume)
  mode=resume
  words_left=2  # the session id and the prompt
  shift
fi

caller_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --)  # only prompt text follows
      caller_args+=("$@")
      break
      ;;
    --skip-git-repo-check|--json) caller_args+=("$1") ;;
    -C|--enable|-c|-s|-a)  # these take the next word as their value
      [ $# -gt 1 ] || refuse "$1"
      case "$1 $2" in
        '-C -'*) refuse "$1 $2" ;;
        '-C '*|'--enable web_search_cached') caller_args+=("$1" "$2") ;;
        '-c '*) setting_passes "$2" || refuse "$1 $2"; caller_args+=("$1" "$2") ;;
        # Dropped: Codex takes `-s` once, and `exec` has no `-a`.
        '-s read-only'|'-a never') ;;
        *) refuse "$1 $2" ;;
      esac
      shift
      ;;
    -?*) refuse "$1" ;;
    *)
      [ "$words_left" -gt 0 ] || refuse "$1"
      # `codex exec` starts its own command of this name: the list in its --help, which a later Codex
      # may extend. `resume` has none.
      case "$mode $1" in
        'fresh resume'|'fresh fork'|'fresh review'|'fresh help') refuse "$1" ;;
      esac
      words_left=$((words_left - 1))
      caller_args+=("$1")
      ;;
  esac
  shift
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
# Bash before 4.4 (macOS has 3.2) calls an empty array unbound under `set -u`: join it only when it
# holds a word.
[ ${#model_args[@]} -eq 0 ] || command_args+=("${model_args[@]}")
command_args+=(-c "model_reasoning_effort=\"$effort\"" -c 'approval_policy="never"')
[ ${#caller_args[@]} -eq 0 ] || command_args+=("${caller_args[@]}")
exec "${command_args[@]}"
