#!/usr/bin/env bash
input=$(cat)

# Detect python interpreter.
# Existence is not enough: Windows app execution aliases install python.exe and
# python3.exe stubs that resolve on PATH but exit non-zero with a Store prompt.
# Each candidate must actually run code before it is accepted.
PYTHON_EXE=""
PYTHON_PRE=""

try_python() {
  candidate_exe="$1"
  candidate_pre="$2"
  if [ -n "$candidate_pre" ]; then
    "$candidate_exe" "$candidate_pre" -c "pass" >/dev/null 2>&1 || return 1
  else
    "$candidate_exe" -c "pass" >/dev/null 2>&1 || return 1
  fi
  PYTHON_EXE="$candidate_exe"
  PYTHON_PRE="$candidate_pre"
  return 0
}

if ! try_python python3 "" && ! try_python python "" && ! try_python py "-3"; then
  # Per-user python.org installs that never made it onto PATH; newest wins.
  for candidate in "$HOME"/AppData/Local/Programs/Python/Python3*/python.exe; do
    [ -x "$candidate" ] && try_python "$candidate" ""
  done
fi

run_py() {
  if [ -z "$PYTHON_EXE" ]; then
    cat >/dev/null
    return 1
  fi
  if [ -n "$PYTHON_PRE" ]; then
    "$PYTHON_EXE" "$PYTHON_PRE" "$@" 2>/dev/null
  else
    "$PYTHON_EXE" "$@" 2>/dev/null
  fi
}

# --- Extract fields (separate calls — avoids quoting/eval bugs) ---

cwd=$(echo "$input" | run_py -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('workspace', {}).get('current_dir') or d.get('cwd', ''))
")

model=$(echo "$input" | run_py -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('model', {}).get('display_name', ''))
")

used=$(echo "$input" | run_py -c "
import sys, json
d = json.load(sys.stdin)
ctx = d.get('context_window', {}) or {}
v = ctx.get('used_percentage')
if v is None:
    tin  = ctx.get('total_input_tokens') or 0
    tout = ctx.get('total_output_tokens') or 0
    size = ctx.get('context_window_size') or 0
    if size > 0:
        v = (tin + tout) / size * 100
print('' if v is None else v)
")

session_name=$(echo "$input" | run_py -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('session_name', '') or '')
")

cost_usd=$(echo "$input" | run_py -c "
import sys, json
d = json.load(sys.stdin)
cost = d.get('cost', {}) or {}
v = cost.get('total_cost_usd')
print('' if v is None else v)
")

five_h_pct=$(echo "$input" | run_py -c "
import sys, json
d = json.load(sys.stdin)
rl  = d.get('rate_limits', {}) or {}
obj = rl.get('five_hour') or {}
if not isinstance(obj, dict): obj = {}
for key in ('percentage','used_percentage','percent_used','percentUsed'):
    v = obj.get(key)
    if v is not None: print(float(v)); exit()
for uk in ('tokens_used','inputTokens','input_tokens','used'):
    for lk in ('tokens_limit','tokens_max','limit','max'):
        u, m = obj.get(uk), obj.get(lk)
        if u is not None and m and float(m) > 0:
            print(float(u)/float(m)*100); exit()
print('')
")

seven_d_pct=$(echo "$input" | run_py -c "
import sys, json, os
d = json.load(sys.stdin)
rl  = d.get('rate_limits', {}) or {}
obj = rl.get('seven_day') or {}
if not isinstance(obj, dict): obj = {}
# debug: dump full rate_limits when any field has data
if rl.get('five_hour') or rl.get('seven_day'):
    _p = os.path.join(os.path.expanduser('~'), '.claude', 'statusline-rl-debug.json')
    with open(_p, 'w') as _f:
        json.dump(rl, _f, indent=2)
for key in ('percentage','used_percentage','percent_used','percentUsed'):
    v = obj.get(key)
    if v is not None: print(float(v)); exit()
for uk in ('tokens_used','inputTokens','input_tokens','used'):
    for lk in ('tokens_limit','tokens_max','limit','max'):
        u, m = obj.get(uk), obj.get(lk)
        if u is not None and m and float(m) > 0:
            print(float(u)/float(m)*100); exit()
print('')
")

five_h_reset=$(echo "$input" | run_py -c "
import sys, json
from datetime import datetime, timezone
d = json.load(sys.stdin)
rl  = d.get('rate_limits', {}) or {}
obj = rl.get('five_hour') or {}
if not isinstance(obj, dict): obj = {}
v = obj.get('resets_at') or obj.get('reset_at')
if v:
    try:
        dt   = datetime.fromtimestamp(float(v), tz=timezone.utc) if isinstance(v, (int,float)) else datetime.fromisoformat(str(v).replace('Z','+00:00'))
        secs = int((dt - datetime.now(timezone.utc)).total_seconds())
        if secs <= 0: print('now')
        else:
            h = secs // 3600; m = (secs % 3600) // 60
            print(f'{h}h{m:02d}m' if h > 0 else f'{m}m')
    except: print('')
else: print('')
")

seven_d_reset=$(echo "$input" | run_py -c "
import sys, json
from datetime import datetime, timezone
d = json.load(sys.stdin)
rl  = d.get('rate_limits', {}) or {}
obj = rl.get('seven_day') or {}
if not isinstance(obj, dict): obj = {}
v = obj.get('resets_at') or obj.get('reset_at')
if v:
    try:
        dt   = datetime.fromtimestamp(float(v), tz=timezone.utc) if isinstance(v, (int,float)) else datetime.fromisoformat(str(v).replace('Z','+00:00'))
        secs = int((dt - datetime.now(timezone.utc)).total_seconds())
        if secs <= 0: print('now')
        else:
            h = secs // 3600; m = (secs % 3600) // 60
            print(f'{h}h{m:02d}m' if h > 0 else f'{m}m')
    except: print('')
else: print('')
")

# --- Git branch + dirty state ---
branch=""
git_staged=0
git_modified=0
if [ -n "$cwd" ] && git -C "$cwd" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  branch=$(git -C "$cwd" --no-optional-locks symbolic-ref --short HEAD 2>/dev/null \
    || git -C "$cwd" --no-optional-locks rev-parse --short HEAD 2>/dev/null)
  # Parse porcelain: X = index (staged), Y = worktree (unstaged). "??" = untracked.
  while IFS= read -r _line; do
    [ -z "$_line" ] && continue
    _x=${_line:0:1}
    _y=${_line:1:1}
    case "$_x" in [MADRC]) git_staged=$((git_staged + 1)) ;; esac
    if [ "$_x$_y" = "??" ]; then
      git_modified=$((git_modified + 1))
    else
      case "$_y" in [MD]) git_modified=$((git_modified + 1)) ;; esac
    fi
  done < <(git -C "$cwd" --no-optional-locks status --porcelain 2>/dev/null)
fi

# --- Colors ---
RESET=$'\033[0m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
MAGENTA=$'\033[35m'
BLUE=$'\033[34m'
RED=$'\033[31m'
WHITE=$'\033[37m'
CYAN=$'\033[36m'

pct_color() {
  local int
  int=$(printf "%.0f" "$1" 2>/dev/null) || int=0
  if   [ "$int" -ge 80 ]; then printf '%s' "$RED"
  elif [ "$int" -ge 50 ]; then printf '%s' "$YELLOW"
  else                         printf '%s' "$GREEN"
  fi
}

# Repeat a character N times (safe when N=0 → prints nothing).
repeat_char() {
  local ch="$1" n="$2" out="" i=0
  while [ "$i" -lt "$n" ]; do out="$out$ch"; i=$((i + 1)); done
  printf '%s' "$out"
}

# Render a progress bar for a percentage: filled cells colored, rest dimmed.
# Usage: make_bar <percentage> <width>
make_bar() {
  local pct="$1" width="$2" int filled empty col
  int=$(printf "%.0f" "$pct" 2>/dev/null) || int=0
  col=$(pct_color "$int")
  filled=$(( (int * width + 50) / 100 ))
  [ "$filled" -lt 0 ] && filled=0
  [ "$filled" -gt "$width" ] && filled=$width
  empty=$(( width - filled ))
  printf "${col}%s${DIM}%s${RESET}" \
    "$(repeat_char "█" "$filled")" "$(repeat_char "░" "$empty")"
}

# --- Segments ---

# 1. CWD
display_cwd=$(echo "$cwd" | run_py -c "
import sys, re
p = sys.stdin.read().strip()
parts = [x for x in re.split(r'[\\\\/]', p) if x]
low = [x.lower() for x in parts]
if len(low) >= 3 and low[0] in ('c:','d:') and low[1] == 'users':
    parts = ['~'] + parts[3:]
elif len(low) >= 2 and low[0] == 'users':
    parts = ['~'] + parts[2:]
if len(parts) > 2:
    tail = parts[-2:]
    sep = '\\\\\\\\' if '\\\\\\\\' in p else '/'
    print('...' + sep + sep.join(tail))
else:
    sep = '\\\\\\\\' if '\\\\\\\\' in p else '/'
    print(sep.join(parts))
")
seg_cwd=$(printf "${BOLD}${BLUE}%s${RESET}" "$display_cwd")

# Make the path clickable (OSC 8 hyperlink to file:///...). Terminals without
# OSC 8 support just ignore the escape and show the plain text.
cwd_url=$(echo "$cwd" | run_py -c "
import sys, urllib.parse
p = sys.stdin.read().strip().replace('\\\\', '/')
if p:
    if not p.startswith('/'):
        p = '/' + p
    print('file://' + urllib.parse.quote(p, safe='/:'))
")
if [ -n "$cwd_url" ]; then
  seg_cwd=$(printf '\033]8;;%s\033\\%s\033]8;;\033\\' "$cwd_url" "$seg_cwd")
fi

# 2. Git branch + dirty markers (✚ staged / ● modified, shown only when > 0)
if [ -n "$branch" ]; then
  seg_git=$(printf "${GREEN} %s${RESET}" "$branch")
  [ "$git_staged" -gt 0 ]   && seg_git="$seg_git$(printf " ${GREEN}✚%s${RESET}" "$git_staged")"
  [ "$git_modified" -gt 0 ] && seg_git="$seg_git$(printf " ${YELLOW}●%s${RESET}" "$git_modified")"
else
  seg_git=""
fi

# 3. Model
if [ -n "$model" ]; then
  seg_model=$(printf "${MAGENTA}%s${RESET}" "$model")
else
  seg_model=""
fi

# 4. Context window (percentage)
# Bar width shared by the rate-limit segments below.
RL_BAR_WIDTH=6
if [ -n "$used" ] && [ "$used" != "None" ]; then
  col=$(pct_color "$used")
  used_int=$(printf "%.0f" "$used")
  seg_ctx=$(printf "${DIM}ctx${RESET} ${col}%s%%${RESET}" "$used_int")
else
  seg_ctx=$(printf "${DIM}ctx --${RESET}")
fi

# 5. Session cost
if [ -n "$cost_usd" ] && [ "$cost_usd" != "None" ]; then
  cost_fmt=$(printf "%.3f" "$cost_usd" 2>/dev/null || echo "$cost_usd")
  seg_cost=$(printf "${CYAN}\$%s${RESET}" "$cost_fmt")
else
  seg_cost=""
fi

# 6. 5-hour rate limit
seg_5h=""
if [ -n "$five_h_pct" ] && [ "$five_h_pct" != "None" ]; then
  col=$(pct_color "$five_h_pct")
  fh_int=$(printf "%.0f" "$five_h_pct")
  fh_bar=$(make_bar "$five_h_pct" "$RL_BAR_WIDTH")
  if [ -n "$five_h_reset" ] && [ "$five_h_reset" != "None" ]; then
    seg_5h=$(printf "${DIM}5h${RESET} %s ${col}%s%%${RESET} ${DIM}(%s)${RESET}" "$fh_bar" "$fh_int" "$five_h_reset")
  else
    seg_5h=$(printf "${DIM}5h${RESET} %s ${col}%s%%${RESET}" "$fh_bar" "$fh_int")
  fi
fi

# 7. 7-day rate limit
seg_7d=""
if [ -n "$seven_d_pct" ] && [ "$seven_d_pct" != "None" ]; then
  col=$(pct_color "$seven_d_pct")
  sd_int=$(printf "%.0f" "$seven_d_pct")
  sd_bar=$(make_bar "$seven_d_pct" "$RL_BAR_WIDTH")
  if [ -n "$seven_d_reset" ] && [ "$seven_d_reset" != "None" ]; then
    seg_7d=$(printf "${DIM}7d${RESET} %s ${col}%s%%${RESET} ${DIM}(%s)${RESET}" "$sd_bar" "$sd_int" "$seven_d_reset")
  else
    seg_7d=$(printf "${DIM}7d${RESET} %s ${col}%s%%${RESET}" "$sd_bar" "$sd_int")
  fi
fi

# 8. Session name
if [ -n "$session_name" ]; then
  seg_session=$(printf "${DIM}${WHITE}\"%s\"${RESET}" "$session_name")
else
  seg_session=""
fi

# --- Assemble (adaptive: wraps onto extra lines when the terminal is narrow) ---
# Claude Code captures stdout, so tput/COLUMNS-from-tty do not work. It instead
# exports COLUMNS with the real terminal width (v2.1.153+). If unset, we fall
# back to a single line (no wrapping) — same as the old behavior.
avail=0
if [ -n "$COLUMNS" ] && [ "$COLUMNS" -gt 2 ] 2>/dev/null; then
  avail=$(( COLUMNS - 1 ))
fi

segs=()
[ -n "$seg_cwd" ]     && segs+=("$seg_cwd")
[ -n "$seg_git" ]     && segs+=("$seg_git")
[ -n "$seg_model" ]   && segs+=("$seg_model")
[ -n "$seg_ctx" ]     && segs+=("$seg_ctx")
[ -n "$seg_5h" ]      && segs+=("$seg_5h")
[ -n "$seg_7d" ]      && segs+=("$seg_7d")
[ -n "$seg_session" ] && segs+=("$seg_session")
[ -n "$seg_cost" ]    && segs+=("$seg_cost")

if [ -n "$PYTHON_EXE" ] && [ "${#segs[@]}" -gt 0 ]; then
  # Greedy line-wrap by VISIBLE width (ANSI color codes are stripped when
  # measuring). Segments are fed NUL-separated so their contents stay intact.
  printf '%s\0' "${segs[@]}" | run_py -c "
import sys, re
try:
    cols = int(sys.argv[1])
except (IndexError, ValueError):
    cols = 0
data = sys.stdin.buffer.read().decode('utf-8', 'replace')
segs = [s for s in data.split('\0') if s != '']
DIM = '\033[2m'; RESET = '\033[0m'
sep = DIM + ' | ' + RESET
sep_w = len(' | ')
ansi = re.compile(r'\033\[[0-9;]*m|\033\]8;[^\033]*\033\\\\')
def vw(s):
    return len(ansi.sub('', s))
if cols <= 0:
    cols = 10 ** 9
lines = []
cur = ''; cur_w = 0
for s in segs:
    w = vw(s)
    if not cur:
        cur, cur_w = s, w
    elif cur_w + sep_w + w <= cols:
        cur += sep + s; cur_w += sep_w + w
    else:
        lines.append(cur); cur, cur_w = s, w
if cur:
    lines.append(cur)
out = '\n'.join(lines) + '\n'
sys.stdout.buffer.write(out.encode('utf-8'))
" "$avail"
else
  # Fallback (no python): single line.
  SEP=$(printf "${DIM} | ${RESET}")
  line=""
  for s in "${segs[@]}"; do
    if [ -z "$line" ]; then line="$s"; else line="$line${SEP}$s"; fi
  done
  printf '%s\n' "$line"
fi
