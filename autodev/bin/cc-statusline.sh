#!/usr/bin/env bash
# Claude Code status line + context-signal writer for the auto-handoff watcher.
# Reads the statusline JSON on stdin, writes the live context % and tmux pane to
# ~/agents/state/<session>.{ctx,tmux-pane}, then prints the user's status line
# with a stable session tag for send-boundary screen verification.
input=$(cat)
: "${AUTODEV_HOME:=$HOME/agents}"; export AUTODEV_HOME
STATE="$AUTODEV_HOME/state"
mkdir -p "$STATE" 2>/dev/null

# Multiplexer abstraction (herdr | tmux) for pane registration.
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_MUXLIB="$_HERE/mux-lib.sh"
# shellcheck source=mux-lib.sh
[ -f "$_MUXLIB" ] && . "$_MUXLIB"
# shellcheck source=limit-lib.sh
[ -f "$_HERE/limit-lib.sh" ] && . "$_HERE/limit-lib.sh"
command -v autodev_limit_wait_active >/dev/null 2>&1 ||
  autodev_limit_wait_active(){ [ -f "$1/$2.limit-wait" ]; }

sid=$(printf '%s' "$input" | jq -r '.session_id // empty')
tpath=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
[ -z "$sid" ] && [ -n "$tpath" ] && sid=$(basename "$tpath" .jsonl)
# Two things from one call: the first line is the weekly usage reading, "<percentage>
# <reset time>", or empty when there is no credible one; the rest is the context %.
# `+ 0` turns a literal such as 9e1 into a plain number; a tiny one becomes 0.
pct=$(printf '%s' "$input" | jq -r '
  ((.rate_limits.seven_day
    | (.used_percentage | numbers | . + 0 | select(. >= 0 and . <= 100) | if . < 0.001 then 0 else . end) as $p
    | (.resets_at | numbers | . + 0 | select(. == floor and . > 0 and . < 1e12)) as $r
    | "\($p) \($r)")? // ""),
  (.context_window.used_percentage // empty)')
week=${pct%%$'\n'*}
case "$pct" in *$'\n'*) pct=${pct#*$'\n'} ;; *) pct="" ;; esac

# ---- the weekly usage reading: $STATE/usage-week.<folder>.<reset time>, "pct=<number> ts=<seconds>" ----
# The limit belongs to the account, not to a session, so the file is named by the
# reset time: two accounts, or a new week, never mix. The config folder's short name
# stands before it, as each folder has its own account. usage-table.py reads these
# files. Every step fails silently, and all but the lock and the move are builtins,
# as this runs at each update.

# Set _uw_dir to the config folder's short name: its last part without a dot at the
# start, or "other" when that holds anything but letters, digits, _ and -, or more than
# 40 signs. The letters are written out, as a range takes in more in some locales.
_uw_folder() {
  _uw_dir=${CLAUDE_CONFIG_DIR:-.claude}
  while case "$_uw_dir" in */) ;; *) false ;; esac; do _uw_dir=${_uw_dir%/}; done
  _uw_dir=${_uw_dir##*/}; _uw_dir=${_uw_dir#.}
  case "$_uw_dir" in
    ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-]*) _uw_dir=other ;;
  esac
  [ "${#_uw_dir}" -le 40 ] || _uw_dir=other
}

# Set _uw to a percentage in units of 1e-15 percent; 1 when $1 is not one.
_uw_units() {
  case "$1" in ''|*[!0-9.]*|.*|*.|*.*.*) return 1 ;; esac
  local int=${1%%.*} frac=""
  [ "${#int}" -le 3 ] || return 1
  case "$1" in *.*) frac=${1#*.} ;; esac
  frac="${frac}000000000000000"
  _uw=$(( 10#$int * 1000000000000000 + 10#${frac:0:15} ))
  (( _uw <= 100000000000000000 ))
}

# Is the reading to be written over what the file holds now? A lower figure never
# is: a session that slept shows an old one. A file that cannot be read as a
# reading is replaced; anything that is not a file is left alone.
_uw_wanted() { # $1 = file, $2 = percentage, $3 = now
  local old="" old_pct old_ts new age
  [ -e "$1" ] || return 0
  [ -f "$1" ] || return 1
  { IFS= read -r -n 128 old < "$1"; } 2>/dev/null
  case "$old" in pct=*' ts='*) ;; *) return 0 ;; esac
  old_pct=${old#pct=}; old_pct=${old_pct%% ts=*}; old_ts=${old#* ts=}
  case "$old_ts" in ''|*[!0-9]*|?????????????*) return 0 ;; esac
  _uw_units "$2" || return 1
  new=$_uw
  _uw_units "$old_pct" || return 0
  (( new == _uw )) || { (( new > _uw )); return; }
  age=$(( $3 - 10#$old_ts ))
  (( age < 0 || age >= 300 ))
}

_uw_note() { # $1 = "<percentage> <reset time>"
  local pct=${1% *} reset=${1#* } now=${AUTODEV_USAGE_NOW:-${EPOCHSECONDS:-}} f tmp
  case "$now" in ''|0*|*[!0-9]*|?????????????*) return 0 ;; esac
  (( reset >= now &&reset <= now + 8 * 86400 )) || return 0
  _uw_folder
  f="$STATE/usage-week.$_uw_dir.$reset"; tmp="$f.tmp.$$"
  _uw_wanted "$f" "$pct" "$now" || return 0
  [ -w "$STATE" ] || return 0
  # The lock is on the state folder itself, so it leaves no file. Who does not get
  # it at once goes on: the next update brings the figure again. What the file holds
  # is looked at again under the lock, else a lower figure could land on a higher.
  # No flock, no reading. It is looked for first, as an exported handler for missing
  # commands could print to stdout, or return 0 as if the lock were taken.
  {
    command -v flock >/dev/null || return 0
    flock -n 9 || return 0
    _uw_wanted "$f" "$pct" "$now" || return 0
    printf 'pct=%s ts=%s\n' "$pct" "$now" > "$tmp" && mv -fT "$tmp" "$f" && return 0
    if [ -e "$tmp" ] || [ -L "$tmp" ]; then rm -f "$tmp"; fi
  } 2>/dev/null 9< "$STATE"
}
[ -n "$week" ] && _uw_note "$week"

if [ -n "$sid" ]; then
  printf 'claude\n' > "$STATE/$sid.runtime.tmp" 2>/dev/null \
    && mv "$STATE/$sid.runtime.tmp" "$STATE/$sid.runtime" 2>/dev/null
  if [ -n "$pct" ]; then
    # Live context tokens and window size for a token line (threshold-lib.sh).
    # total_input_tokens is the session's cumulative input, not the context, so
    # the count is the documented current_usage sum, else used_percentage x size
    # (the same reading cc-context-bar.sh uses). `pct=` stays first and `ts=`
    # last: fleet-digest.sh and others parse both ends of this line.
    tokwin=$(printf '%s' "$input" | jq -r '
      .context_window as $c
      | ( if ($c.current_usage // null) != null
            then (($c.current_usage.input_tokens // 0) + ($c.current_usage.cache_creation_input_tokens // 0)
                  + ($c.current_usage.cache_read_input_tokens // 0))
          elif ($c.used_percentage // null) != null and ($c.context_window_size // null) != null
            then (($c.used_percentage * $c.context_window_size / 100) | round)
          else null end ) as $u
      | if ($u | type) == "number" and ($c.context_window_size | type) == "number" and $c.context_window_size > 0
        then " tok=\($u | floor) win=\($c.context_window_size | floor)" else "" end' 2>/dev/null)
    case "$tokwin" in ' tok='[0-9]*' win='[0-9]*) ;; *) tokwin="" ;; esac
    printf 'pct=%s%s ts=%s\n' "$pct" "$tokwin" "$(date +%s)" > "$STATE/$sid.ctx.tmp" 2>/dev/null \
      && mv "$STATE/$sid.ctx.tmp" "$STATE/$sid.ctx" 2>/dev/null
  fi
  # The session's working folder, so the watchers can tell a Persona seat
  # (threshold-lib.sh). project_dir is where the session started; the live
  # current_dir can wander with the session.
  workdir=$(printf '%s' "$input" | jq -r '.workspace.project_dir // .workspace.current_dir // .cwd // empty')
  if [ -n "$workdir" ] && [ "$(cat "$STATE/$sid.workdir" 2>/dev/null)" != "$workdir" ]; then
    printf '%s\n' "$workdir" > "$STATE/$sid.workdir.tmp" 2>/dev/null \
      && mv "$STATE/$sid.workdir.tmp" "$STATE/$sid.workdir" 2>/dev/null
  fi
  # Register the backend pane (herdr and/or tmux) for the watchers.
  if command -v mux_register >/dev/null 2>&1; then
    mux_register "$sid"
  elif [ -n "${TMUX_PANE:-}" ]; then
    # Fallback if mux-lib.sh is missing: preserve the original tmux behavior.
    printf '%s\n' "$TMUX_PANE" > "$STATE/$sid.tmux-pane.tmp" 2>/dev/null \
      && mv "$STATE/$sid.tmux-pane.tmp" "$STATE/$sid.tmux-pane" 2>/dev/null
  fi
  # Drop a stale cache badge off the tab label. This script runs ONLY on a
  # conversation update, so the fact that it is running at all proves an API call
  # just refreshed the cache and any badge cache-warm-watch.sh left on the tab is
  # now wrong. The watcher polls lazily once cold (there is no inotify here and
  # there can be dozens of idle sessions), so without this the badge would linger
  # into the new turn. One stat(2) on the common path; the subprocess only ever
  # runs when there is genuinely a badge to strip.
  if [ -f "$STATE/$sid.cachewarm-badge" ] && [ -x "$_HERE/cache-warm-watch.sh" ]; then
    setsid "$_HERE/cache-warm-watch.sh" --clear "$sid" </dev/null >/dev/null 2>&1 &
  fi
fi

# ---- auto-handoff state badge (very visible; kill switch beats armed) ----
# Phoenix (session-limit auto-resume) takes over the badge while it is waiting to
# resume; a stale limit-wait (limit-lib.sh) shows nothing. Read-only here: the
# watchers remove stale files.
lw="$STATE/$sid.limit-wait"
if [ -n "$sid" ] && autodev_limit_wait_active "$STATE" "$sid" --no-reap; then
  # human= is "7:30am_Asia/Jerusalem" (or "Nov16_8:00am_..."): the badge shows the time.
  lw_h=$(sed -n 's/.*human=\([^ ]*\).*/\1/p' "$lw" 2>/dev/null | sed -E 's/_[A-Za-z]+\/[A-Za-z0-9_+\/-]+$//; s/_/ /g')
  badge="\033[1;5;97;45m ⏳ AUTO-RESUME @ ${lw_h:-reset} \033[0m"  # bold + blink, white on magenta
elif [ -f "$STATE/disable-auto-compact" ]; then
  badge="\033[1;97;100m ⛔ AUTO-HANDOFF: OFF \033[0m"        # bold white on grey
elif [ -n "$sid" ] && [ -f "$STATE/$sid.unreachable" ] &&
     grep -Eq '^(no pane registered|registered pane .* is not live)' "$STATE/$sid.unreachable" 2>/dev/null; then
  # The flag names a pane that is gone (a closed worker pane), not a covered
  # screen. This session is rendering, so it is alive: it just has no pane the
  # watcher can type into. Not UNREACHABLE, which means a live pane refused.
  badge="\033[1;30;47m ⚪ AUTO-HANDOFF: NO PANE \033[0m"  # bold black on white
elif [ -n "$sid" ] && [ -f "$STATE/$sid.unreachable" ]; then
  badge="\033[1;5;97;101m ⚠ AUTO-HANDOFF: UNREACHABLE \033[0m"
elif [ -n "$sid" ] && [ -f "$STATE/$sid.stuck" ]; then
  # auto-handoff-sweep.sh gave up after repeated aborted cycles. Without this the
  # pane keeps showing a healthy ARMED badge while nothing will ever hand off
  # again — the exact "looks fine, is dead" state this harness exists to prevent.
  badge="\033[1;5;97;101m ⚠ AUTO-HANDOFF STUCK — /compact yourself \033[0m"  # bold + blink, white on bright red
elif [ -f "$STATE/auto-handoff.armed" ]; then
  badge="\033[1;5;97;41m 🔴 AUTO-HANDOFF: ARMED \033[0m"     # bold + blink, white on red
else
  badge="\033[1;30;43m 🟡 AUTO-HANDOFF: DRY-RUN \033[0m"     # bold black on yellow
fi

# ---- original status line rendering (preserved verbatim in behavior) ----
model=$(printf '%s' "$input" | jq -r '.model.display_name // "Claude"' | sed -E 's/ *\([^)]*\) *$//')
tok_fmt=$(printf '%s' "$input" | jq -r 'if (.context_window.total_input_tokens // 0) >= 1000 then ((.context_window.total_input_tokens / 1000) | tostring | split(".") | if .[1] then .[0] + "." + (.[1] | .[0:1]) else .[0] end) + "k" else (.context_window.total_input_tokens // 0 | tostring) end')
# Location segment (repo / branch / worktree / dirty) + context colour via the
# shared lib, so this stays identical to the group bin/cc-statusline.sh.
# Degrades to the original 2-colour, no-location behaviour if the lib is absent.
_ccsl_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../bin/lib" 2>/dev/null && pwd)/cc-statusline-lib.sh"
loc=""
if [ -f "$_ccsl_lib" ]; then
  # shellcheck source=/dev/null
  . "$_ccsl_lib"
  billing_class=$(cc_billing_class "$input")
  cc_billing_write "$sid" "$billing_class"
  dir=$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty')
  loc=$(cc_location "$dir")
fi
# Autodev-run badge: lit only when THIS session is marked as an autodev run.
# autodev/SKILL.md touches "$STATE/$sid.autodev" at run start and clears it at
# the end, so it never bleeds into other concurrent sessions.
ad_badge=""
[ -n "$sid" ] && [ -f "$STATE/$sid.autodev" ] && ad_badge="\033[1;97;44m AUTODEV \033[0m "

# Codex spar context %: shown when a spar round wrote a fresh reading (< 30 min
# old) via autodev/bin/codex-spar-ctx.sh — i.e. the context fill of the Codex
# sparring session you're currently bouncing off. The reading is keyed by project
# slug, so resolve THIS repo's slug from the current dir (same key the writer
# uses) and read only that file — the badge never bleeds across projects.
spar_badge=""
_sp_dir=$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty')
_sp_slug=""
if [ -n "$_sp_dir" ]; then
  # The skills checkout of THIS seat: its config folder, not the default one.
  _GS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/bin/skill-slug"
  [ -x "$_GS" ] && _sp_slug=$( (cd "$_sp_dir" 2>/dev/null && eval "$("$_GS" 2>/dev/null)" 2>/dev/null; printf '%s' "${SLUG:-}") )
  [ -z "$_sp_slug" ] && _sp_slug=$(cd "$_sp_dir" 2>/dev/null && basename "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" | tr -cd 'a-zA-Z0-9._-')
fi
_sp_slug=$(printf '%s' "$_sp_slug" | tr -cd 'a-zA-Z0-9._-')
_scf="$STATE/codex-spar.$_sp_slug.ctx"
if [ -n "$_sp_slug" ] && [ -f "$_scf" ]; then
  _sp_pct=$(sed -n 's/^pct=\([0-9.]*\).*/\1/p' "$_scf")
  _sp_ts=$(sed -n 's/.*ts=\([0-9]*\).*/\1/p' "$_scf")
  if [ -n "$_sp_pct" ] && [ -n "$_sp_ts" ] && [ "$(( $(date +%s) - _sp_ts ))" -lt 1800 ]; then
    spar_badge=" \033[35mspar:${_sp_pct}%\033[0m"
  fi
fi

# ---- PM deferred-user-questions badge ----
# Reads ONLY <pm-root>/.pm/state/user-questions.json (written by bin/user-questions):
# no fold, no python. PM root = $PM_ROOT, else the nearest ancestor of the cwd with
# .pm/config.json. Every failure path yields "" so the rest of the line is untouched.
pq_badge=""
_pq_badge() {
  local dir=$1 root="${PM_ROOT:-}" cache n blocked ev
  if [ -z "$root" ]; then
    root=$dir
    while [ -n "$root" ] && [ ! -f "$root/.pm/config.json" ]; do
      case "$root" in /|.|"") return 0;; esac
      root=$(dirname "$root")
    done
  fi
  [ -n "$root" ] && [ -f "$root/.pm/config.json" ] || return 0
  cache="$root/.pm/state/user-questions.json"
  local row n blocked stale=0 sgr='1;33' txt
  ev="$root/.pm/events.log"
  [ -f "$ev" ] && [ -f "$cache" ] && [ "$ev" -nt "$cache" ] && stale=1
  # One read: count and blocked come from the same snapshot; both must be well-typed.
  # Missing, corrupt or zero shows nothing: the badge only ever carries a real count.
  [ -f "$cache" ] || return 0
  row=$(jq -er 'select(.schema=="pm-user-questions/1" and (.count|type=="number" and . >= 0 and . == floor) and (.blocked|type=="boolean")) | "\(.count)\t\(.blocked)"' "$cache" 2>/dev/null) || return 0
  [ -n "$row" ] || return 0
  n=${row%%$'\t'*}; blocked=${row#*$'\t'}
  [ "$n" -gt 0 ] 2>/dev/null || return 0
  if [ "$blocked" = "true" ]; then
    sgr='1;31'; txt="❓ ${n} Qs — WAITING ON YOU"
  else
    txt="❓ ${n} Qs"
  fi
  [ "$stale" = 1 ] && sgr="2;${sgr#1;}"
  printf ' \033[%sm%s\033[0m' "$sgr" "$txt"
}
if [ -n "$_sp_dir" ] || [ -n "${PM_ROOT:-}" ]; then
  pq_badge=$(_pq_badge "$_sp_dir" 2>/dev/null) || pq_badge=""
fi

# ---- prompt-cache badge: when the cache lapses (see cc_cache_seg in the lib) ----
# The live countdown is deliberately NOT here: the status line cannot redraw
# while CC is idle, so cache-warm-watch.sh owns it, in the herdr tab label.
cache_seg=""
if [ -f "$_ccsl_lib" ] && [ "$billing_class" != plan ]; then cache_seg=$(cc_cache_seg "$tpath"); fi

session_tag=""
if [ -n "$sid" ] && command -v mux_session_tag >/dev/null 2>&1; then
  session_tag=" $(mux_session_tag "$sid")"
fi

if [ -n "$pct" ]; then
  pct_fmt=$(printf '%s' "$pct" | awk '{printf "%.1f", $1}')
  if command -v cc_ctx_color >/dev/null 2>&1; then
    color=$(cc_ctx_color "$pct")
  elif awk "BEGIN{exit !($pct < 40)}"; then
    color="\033[32m"
  else
    color="\033[31m"
  fi
  printf "%b%s%b  %s %s %b(%s%%)\033[0m%b%b%b%b" "$badge" "$session_tag" "$ad_badge" "$model" "$tok_fmt" "$color" "$pct_fmt" "$cache_seg" "$loc" "$spar_badge" "$pq_badge"
else
  printf "%b%s%b  %s %s%b%b%b%b" "$badge" "$session_tag" "$ad_badge" "$model" "$tok_fmt" "$cache_seg" "$loc" "$spar_badge" "$pq_badge"
fi

# ---- optional context-window bar (second row) ----
# On only while the flag exists (toggled by the /context-bar skill). Any failure in
# the renderer yields no row; the line above is already printed and stays intact.
if [ -f "$STATE/context-bar.on" ] && [ -x "$_HERE/cc-context-bar.sh" ]; then
  _cb=$(printf '%s' "$input" | "$_HERE/cc-context-bar.sh" "$STATE" "$sid" "$tpath" 2>/dev/null) || _cb=""
  if [ -n "$_cb" ]; then printf '\n%s' "$_cb"; fi
fi
