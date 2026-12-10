#!/usr/bin/env bash
#
# clean-disk.sh: reclaim disk space on macOS.
#
# Sections (run in this order):
#   trash      Empty the Trash (~/.Trash and your trash on mounted volumes)
#   worktrees  Remove old linked git worktrees of the repos under $SOURCES_DIR
#   go         go clean -cache -testcache -modcache, plus the golangci-lint cache
#   docker     Prune stopped containers and unused images, volumes, networks, build cache
#   brew       brew cleanup -s --prune=all
#   pkg        npm, pnpm, yarn, pip and uv caches
#   xcode      Xcode DerivedData and unavailable simulators
#   caches     ~/Library/Caches/* (skips com.apple.* and caches owned by other sections)
#
# Old worktree = the main checkout is a direct child of $SOURCES_DIR, the worktree path
# is inside $SOURCES_DIR, and at least one of these holds:
#   - its branch's upstream is gone (PR merged and remote branch deleted)
#   - its HEAD is merged into the default branch (origin/HEAD, else main/master)
#   - nothing happened in it (commit, checkout, reset) for --days days
# These worktrees are never removed: the main worktree, locked ones, ones with
# uncommitted or untracked changes, ones holding untracked secret-like files (.env*,
# .envrc, *.local, *.pem, *.key, *secret*, *credential*; ignored ones included),
# ones that are some process's working directory,
# merged/gone ones active in the last --grace-days days, and detached HEADs whose
# commits are on no ref. Removing a worktree keeps its branch. Missing worktree
# directories are pruned with `git worktree prune`.
#
# Each section shows what it found and asks before it changes anything.
#
# Usage: clean-disk.sh [options]
#   -n, --dry-run         Show what would be removed and change nothing
#   -y, --yes             Don't ask before each section
#       --only LIST       Run only these sections (comma-separated)
#       --skip LIST       Skip these sections (comma-separated)
#       --sources DIR     Directory holding the git repos (default: ~/sources)
#       --days N          Days without activity before a worktree is stale (default: 30)
#       --grace-days N    Days merged/gone worktrees must be idle before removal (default: 1)
#       --no-fetch        Don't run `git fetch --prune` before checking merged/gone branches
#                         (dry runs never fetch; they use each repo's last fetch)
#   -h, --help            Show this help
#
# Compatible with the stock macOS bash 3.2.

set -uo pipefail

ALL_SECTIONS="trash worktrees go docker brew pkg xcode caches"
SOURCES_DIR="${HOME}/sources"
STALE_DAYS=30
GRACE_DAYS=1
DRY_RUN=false
ASSUME_YES=false
DO_FETCH=true
ONLY=""
SKIP=""

# Never let our own git calls rewrite a worktree's index (keeps dry runs side-effect free).
export GIT_OPTIONAL_LOCKS=0
export GIT_TERMINAL_PROMPT=0
export HOMEBREW_NO_AUTO_UPDATE=1

if [ -t 1 ]; then
  BOLD=$'\033[1m' DIM=$'\033[2m' YEL=$'\033[33m' RED=$'\033[31m' GRN=$'\033[32m' RST=$'\033[0m'
else
  BOLD="" DIM="" YEL="" RED="" GRN="" RST=""
fi

header() { printf '\n%s== %s ==%s\n' "$BOLD" "$1" "$RST"; }
info()   { printf '  %s\n' "$*"; }
warn()   { printf '  %swarn:%s %s\n' "$YEL" "$RST" "$*" >&2; }
die()    { printf '%serror:%s %s\n' "$RED" "$RST" "$*" >&2; exit 1; }
have()   { command -v "$1" >/dev/null 2>&1; }

usage() { sed -n '3,/^# Compatible/{s/^# \{0,1\}//;p;}' "$0"; }

# with_timeout SECONDS CMD...: run CMD, killing it with SIGALRM after SECONDS.
with_timeout() {
  local secs=$1; shift
  if have perl; then
    perl -e 'alarm shift; exec @ARGV or die "exec $ARGV[0]: $!\n"' "$secs" "$@"
  else
    "$@"
  fi
}

human_kb() {
  awk -v k="${1:-0}" 'BEGIN { split("KB MB GB TB", u, " "); i = 1
    while (k >= 1024 && i < 4) { k /= 1024; i++ } printf "%.1f %s", k, u[i] }'
}

# size_kb PATH...: total size of the paths that exist, in KB.
size_kb() {
  local total=0 p s
  for p in "$@"; do
    [ -e "$p" ] || continue
    s=$(du -sk "$p" 2>/dev/null | awk '{ print $1 }')
    total=$((total + ${s:-0}))
  done
  echo "$total"
}

free_kb() { df -k "$HOME" | awk 'NR == 2 { print $4 }'; }

mtime() { stat -f %m "$1" 2>/dev/null || echo 0; }

# confirm PROMPT: true when the section should run.
confirm() {
  if $DRY_RUN; then
    info "${DIM}(dry run: nothing changed)${RST}"
    return 1
  fi
  $ASSUME_YES && return 0
  local ans=""
  printf '  %s [y/N] ' "$1" >/dev/tty
  read -r ans </dev/tty || return 1
  case "$ans" in
    y | Y | yes | YES) return 0 ;;
  esac
  info "skipped"
  return 1
}

# run CMD...: echo and run CMD, warning on failure.
run() {
  info "${DIM}\$ $*${RST}"
  "$@"
  local rc=$?
  [ "$rc" -eq 0 ] || warn "exit $rc: $*"
  return "$rc"
}

# remove_children DIR [NAME_TO_KEEP...]: delete everything inside DIR except the named entries.
remove_children() {
  local dir=$1 real home; shift
  [ -e "$dir" ] || [ -L "$dir" ] || return 0
  if [ -L "$dir" ]; then
    warn "refusing to delete inside $dir (it is a symlink)"
    return 1
  fi
  real=$(cd "$dir" 2>/dev/null && pwd -P) || { warn "can't resolve $dir"; return 1; }
  home=$(cd "$HOME" && pwd -P)
  case "$real" in
    "$home"/?*) ;;
    *) warn "refusing to delete inside $dir (resolves to $real, outside \$HOME)"; return 1 ;;
  esac
  local entry name keep k rc=0
  for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name=${entry##*/}
    keep=false
    for k in "$@"; do
      # shellcheck disable=SC2254  # $k is a glob pattern on purpose
      case "$name" in $k) keep=true; break ;; esac
    done
    $keep && continue
    rm -rf -- "$entry" 2>/dev/null || rc=1
  done
  return "$rc"
}

# ---------------------------------------------------------------- trash

section_trash() {
  header "Trash"
  local trash="$HOME/.Trash" vol_trashes="" t kb
  for t in /Volumes/*/.Trashes/"$(id -u)"; do
    [ -d "$t" ] && [ ! -L "$t" ] && vol_trashes="$vol_trashes$t"$'\n'
  done

  if ! ls -A "$trash" >/dev/null 2>&1; then
    warn "can't read $trash; grant your terminal Full Disk Access, or allow it to control Finder"
    confirm "Ask Finder to empty the Trash?" || return 0
    run osascript -e 'tell application "Finder" to empty trash'
    return 0
  fi

  kb=$(size_kb "$trash")
  while IFS= read -r t; do
    [ -n "$t" ] && kb=$((kb + $(size_kb "$t")))
  done <<<"$vol_trashes"
  info "$(find "$trash" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ') items in ~/.Trash, $(human_kb "$kb") in total (including mounted volumes)"
  [ "$kb" -gt 0 ] || return 0

  confirm "Empty the Trash?" || return 0
  local failed=false
  remove_children "$trash" || failed=true
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    find "$t" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || failed=true
  done <<<"$vol_trashes"
  if $failed; then
    warn "some items could not be deleted directly; asking Finder to empty the Trash"
    run osascript -e 'tell application "Finder" to empty trash'
  fi
}

# ---------------------------------------------------------------- worktrees

WT_CANDIDATES=""   # file: repo<TAB>worktree<TAB>reason<TAB>kb<TAB>ignored files (first few)
WT_PRUNE=""        # file: repos with prunable worktree entries
WT_CWDS=""         # file: working directories of running processes
WT_NOW=0

# default_ref REPO: the ref merged work lands on, or nothing.
default_ref() {
  local repo=$1 ref
  ref=$(git -C "$repo" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)
  if [ -n "$ref" ]; then echo "$ref"; return; fi
  for ref in origin/main origin/master main master; do
    if git -C "$repo" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1; then
      echo "$ref"; return
    fi
  done
}

# in_use DIR: true when DIR or a directory below it is a running process's cwd.
in_use() {
  local dir=$1 c
  while IFS= read -r c; do
    case "$c" in "$dir" | "$dir"/*) return 0 ;; esac
  done <"$WT_CWDS"
  return 1
}

# evaluate_worktree REPO BASE WT HEAD BRANCH LOCKED DETACHED: record WT if it is old.
evaluate_worktree() {
  local repo=$1 base=$2 wt=$3 head=$4 branch=$5 locked=$6 detached=$7
  local label="${wt#"$SOURCES_DIR"/}" real gitdir last t age reason="" track kb

  case "$wt" in "$SOURCES_DIR"/*) ;; *) return ;; esac
  [ -d "$wt" ] || return

  if $locked; then
    info "${DIM}keep  $label (locked; \`git worktree unlock\` to allow removal)${RST}"
    return
  fi
  real=$(cd "$wt" 2>/dev/null && pwd -P) || real=$wt
  if in_use "$real"; then
    info "${DIM}keep  $label (a running process is using it)${RST}"
    return
  fi

  # Last activity: newest of the HEAD commit time and the worktree's HEAD/reflog mtimes.
  gitdir=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || return
  last=$(git -C "$wt" log -1 --format=%ct HEAD 2>/dev/null) || last=0
  for t in "$(mtime "$gitdir/HEAD")" "$(mtime "$gitdir/logs/HEAD")"; do
    [ "${t:-0}" -gt "${last:-0}" ] && last=$t
  done
  age=$(((WT_NOW - ${last:-0}) / 86400))

  if [ -n "$branch" ]; then
    track=$(git -C "$repo" for-each-ref --format='%(upstream:track)' "refs/heads/$branch" 2>/dev/null)
    [ "$track" = "[gone]" ] && reason="upstream branch gone"
  fi
  if [ -z "$reason" ] && [ -n "$base" ] && git -C "$repo" merge-base --is-ancestor "$head" "$base" 2>/dev/null; then
    reason="merged into $base"
  fi
  if [ -n "$reason" ] && [ "$age" -lt "$GRACE_DAYS" ]; then
    info "${DIM}keep  $label ($reason, but active ${age}d ago)${RST}"
    return
  fi
  [ -z "$reason" ] && [ "$age" -ge "$STALE_DAYS" ] && reason="no activity for ${age}d"
  [ -n "$reason" ] || return

  if [ -n "$(git -C "$wt" status --porcelain --untracked-files=normal 2>/dev/null || echo '?')" ]; then
    info "${YEL}keep${RST}  $label ($reason, but has uncommitted or untracked changes)"
    return
  fi
  local secrets
  secrets=$(untracked_secrets "$wt")
  if [ -n "$secrets" ]; then
    info "${YEL}keep${RST}  $label ($reason, but holds untracked secret-like files: $secrets)"
    return
  fi
  if $detached && [ -z "$(git -C "$repo" for-each-ref --contains "$head" --count=1 --format=x 2>/dev/null)" ]; then
    info "${YEL}keep${RST}  $label ($reason, but its detached HEAD is on no branch or tag)"
    return
  fi

  local ignored
  ignored=$(git -C "$wt" status --porcelain --ignored=matching --untracked-files=normal 2>/dev/null |
    sed -n 's/^!! //p' | head -n 6 | tr '\n' ' ')
  kb=$(size_kb "$wt")
  printf '%s\t%s\t%s\t%s\t%s\n' "$repo" "$wt" "$reason" "$kb" "${ignored% }" >>"$WT_CANDIDATES"
}

# untracked_secrets WT: space-separated untracked (incl. ignored) files that look like
# local config or credentials. Tracked matches (e.g. a committed .env.example) are fine.
untracked_secrets() {
  local wt=$1 f rel out=""
  while IFS= read -r f; do
    rel=${f#"$wt"/}
    git -C "$wt" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1 || out="$out$rel "
  done < <(find "$wt" \( -name .git -o -name node_modules \) -prune -o \
    \( -type f -o -type l \) \( -name '.env*' -o -name .envrc -o -name '*.local' \
    -o -name '*.pem' -o -name '*.key' -o -iname '*secret*' -o -iname '*credential*' \) \
    -print 2>/dev/null)
  echo "${out% }"
}

scan_repo() {
  local repo=$1 base line wt="" head="" branch="" locked=false detached=false idx=0

  if $DO_FETCH && ! $DRY_RUN && [ -n "$(git -C "$repo" remote 2>/dev/null)" ]; then
    with_timeout 60 git -C "$repo" fetch --all --prune --quiet </dev/null >/dev/null 2>&1 ||
      warn "fetch failed in ${repo##*/}; merged/gone detection uses the last fetch"
  fi
  if [ -n "$(git -C "$repo" worktree prune --dry-run 2>/dev/null)" ]; then
    echo "$repo" >>"$WT_PRUNE"
  fi
  base=$(default_ref "$repo")

  while IFS= read -r line <&3; do
    case "$line" in
      "worktree "*) wt=${line#worktree } head="" branch="" locked=false detached=false ;;
      "HEAD "*) head=${line#HEAD } ;;
      "branch "*) branch=${line#branch refs/heads/} ;;
      detached) detached=true ;;
      locked | "locked "*) locked=true ;;
      "")
        # Record 0 is the main worktree; prunable entries are left to `git worktree prune`.
        if [ -n "$wt" ] && [ "$idx" -gt 0 ] && [ -n "$head" ]; then
          evaluate_worktree "$repo" "$base" "$wt" "$head" "$branch" "$locked" "$detached" </dev/null
        fi
        [ -n "$wt" ] && idx=$((idx + 1))
        wt=""
        ;;
    esac
  done 3< <(git -C "$repo" worktree list --porcelain 2>/dev/null; echo)
}

section_worktrees() {
  header "Git worktrees under $SOURCES_DIR"
  if [ ! -d "$SOURCES_DIR" ]; then
    warn "$SOURCES_DIR doesn't exist"
    return 0
  fi
  if ! have git; then
    warn "git not found"
    return 0
  fi

  WT_CANDIDATES="$WORK_DIR/wt-candidates" WT_PRUNE="$WORK_DIR/wt-prune" WT_CWDS="$WORK_DIR/cwds"
  : >"$WT_CANDIDATES"; : >"$WT_PRUNE"
  lsof -a -u "$(id -u)" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | sort -u >"$WT_CWDS"
  WT_NOW=$(date +%s)
  if $DRY_RUN && $DO_FETCH; then
    info "${DIM}dry run: not fetching; merged/gone status uses each repo's last fetch${RST}"
  fi

  local repo
  for repo in "$SOURCES_DIR"/*/; do
    repo=${repo%/}
    [ -d "$repo/.git" ] || continue   # main checkouts only; linked worktrees have a .git file
    scan_repo "$repo"
  done

  local total=0 wt reason kb ignored
  if [ -s "$WT_CANDIDATES" ]; then
    printf '\n'
    while IFS=$'\t' read -r repo wt reason kb ignored; do
      info "${RED}remove${RST} ${wt#"$SOURCES_DIR"/}  [$reason, $(human_kb "$kb")]"
      [ -n "$ignored" ] && info "         ${DIM}ignored files deleted with it: $ignored${RST}"
      total=$((total + kb))
    done <"$WT_CANDIDATES"
  fi
  while IFS= read -r repo; do
    info "${RED}prune${RST}  stale worktree entries of ${repo##*/}"
  done <"$WT_PRUNE"

  if [ ! -s "$WT_CANDIDATES" ] && [ ! -s "$WT_PRUNE" ]; then
    info "no old worktrees"
    return 0
  fi
  info "$(wc -l <"$WT_CANDIDATES" | tr -d ' ') worktrees, $(human_kb "$total"); their branches are kept"

  confirm "Remove these worktrees?" || return 0
  local parent
  while IFS=$'\t' read -r repo wt reason kb ignored; do
    run git -C "$repo" worktree remove "$wt" </dev/null || continue
    # Drop parent directories left empty (stops at the first non-empty one).
    parent=${wt%/*}
    while [ "$parent" != "$SOURCES_DIR" ] && [ "${parent#"$SOURCES_DIR"/}" != "$parent" ] &&
      rmdir "$parent" 2>/dev/null; do
      parent=${parent%/*}
    done
  done <"$WT_CANDIDATES"
  while IFS= read -r repo; do
    run git -C "$repo" worktree prune --verbose </dev/null
  done <"$WT_PRUNE"
}

# ---------------------------------------------------------------- go

section_go() {
  header "Go caches"
  if ! have go; then
    info "go not found"
    return 0
  fi
  local gocache gomodcache lintcache="$HOME/Library/Caches/golangci-lint"
  gocache=$(go env GOCACHE) gomodcache=$(go env GOMODCACHE)
  info "build/test cache  $gocache  $(human_kb "$(size_kb "$gocache")")"
  info "module cache      $gomodcache  $(human_kb "$(size_kb "$gomodcache")")"
  have golangci-lint && info "golangci-lint     $lintcache  $(human_kb "$(size_kb "$lintcache")")"

  confirm "Clean the Go build, test and module caches?" || return 0
  run go clean -cache -testcache -modcache
  have golangci-lint && run golangci-lint cache clean
}

# ---------------------------------------------------------------- docker

section_docker() {
  header "Docker"
  if ! have docker; then
    info "docker not found"
    return 0
  fi
  if ! with_timeout 20 docker info >/dev/null 2>&1; then
    warn "Docker daemon isn't running; start Docker Desktop to clean it"
    return 0
  fi
  with_timeout 60 docker system df 2>&1 | sed 's/^/  /'

  confirm "Prune stopped containers and unused images, volumes, networks and build cache?" || return 0
  run docker container prune -f
  run docker image prune -a -f
  # -a also prunes unused named volumes (Docker 23+); older daemons only know anonymous ones.
  run docker volume prune -a -f || run docker volume prune -f
  run docker network prune -f
  run docker builder prune -a -f
}

# ---------------------------------------------------------------- brew

section_brew() {
  header "Homebrew"
  if ! have brew; then
    info "brew not found"
    return 0
  fi
  local preview
  preview=$(brew cleanup -n -s --prune=all 2>&1 | tail -n 1)
  info "${preview:-nothing to clean}"

  confirm "Run brew cleanup -s --prune=all?" || return 0
  run brew cleanup -s --prune=all
}

# ---------------------------------------------------------------- pkg

section_pkg() {
  header "Package manager caches"
  local found=false dir pipcmd
  # Each line: tool<TAB>cache dir
  local list="$WORK_DIR/pkg"
  : >"$list"
  if have npm; then
    dir=$(npm config get cache 2>/dev/null) && printf 'npm\t%s\n' "$dir" >>"$list"
  fi
  if have pnpm; then
    dir=$(pnpm store path 2>/dev/null) && printf 'pnpm\t%s\n' "$dir" >>"$list"
  fi
  if have yarn; then
    dir=$(yarn cache dir 2>/dev/null) && printf 'yarn\t%s\n' "$dir" >>"$list"
  fi
  for pipcmd in pip3 pip; do
    have "$pipcmd" || continue
    dir=$("$pipcmd" cache dir 2>/dev/null) || continue
    # pip and pip3 usually share one cache; list it once.
    cut -f2 "$list" | grep -qxF "$dir" || printf '%s\t%s\n' "$pipcmd" "$dir" >>"$list"
  done
  if have uv; then
    dir=$(uv cache dir 2>/dev/null) && printf 'uv\t%s\n' "$dir" >>"$list"
  fi

  local tool total=0 kb
  while IFS=$'\t' read -r tool dir; do
    found=true
    kb=$(size_kb "$dir")
    total=$((total + kb))
    info "$(printf '%-5s %s  %s' "$tool" "$dir" "$(human_kb "$kb")")"
  done <"$list"
  if ! $found; then
    info "no npm, pnpm, yarn, pip or uv found"
    return 0
  fi
  info "total $(human_kb "$total")"

  confirm "Clean these caches?" || return 0
  while IFS=$'\t' read -r tool dir; do
    case "$tool" in
      npm) run npm cache clean --force </dev/null ;;
      pnpm) run pnpm store prune </dev/null ;;
      yarn) run yarn cache clean </dev/null ;;
      pip | pip3) run "$tool" cache purge </dev/null ;;
      # uv waits for other uv processes to release the cache lock; don't hang on it.
      uv) run with_timeout 120 uv cache clean </dev/null ;;
    esac
  done <"$list"
}

# ---------------------------------------------------------------- xcode

section_xcode() {
  header "Xcode"
  local dd="$HOME/Library/Developer/Xcode/DerivedData" has_simctl=false kb
  xcrun --find simctl >/dev/null 2>&1 && has_simctl=true
  kb=$(size_kb "$dd")
  if [ ! -d "$dd" ] && ! $has_simctl; then
    info "Xcode not installed"
    return 0
  fi
  info "DerivedData  $dd  $(human_kb "$kb")"
  $has_simctl && info "unavailable simulators: $(xcrun simctl list devices unavailable 2>/dev/null | grep -c '(')"

  confirm "Delete DerivedData and unavailable simulators?" || return 0
  info "${DIM}\$ rm -rf $dd/*${RST}"
  remove_children "$dd" || warn "some DerivedData entries couldn't be deleted (is Xcode building?)"
  $has_simctl && run xcrun simctl delete unavailable
}

# ---------------------------------------------------------------- caches

# Caches other sections own (so --skip on them is honoured) or that macOS protects.
CACHE_KEEP="com.apple.* go-build golangci-lint Homebrew pip pnpm Yarn node-gyp"

section_caches() {
  header "User caches (~/Library/Caches)"
  local dir="$HOME/Library/Caches" kb=0 entry name k skip
  for entry in "$dir"/* "$dir"/.[!.]*; do
    [ -e "$entry" ] || continue
    name=${entry##*/}
    skip=false
    for k in $CACHE_KEEP; do
      # shellcheck disable=SC2254
      case "$name" in $k) skip=true; break ;; esac
    done
    $skip || kb=$((kb + $(size_kb "$entry")))
  done
  info "$(human_kb "$kb") reclaimable (keeping: $CACHE_KEEP)"
  [ "$kb" -gt 0 ] || return 0
  info "${YEL}quit browsers, IDEs and chat apps first; they rebuild their caches on next launch${RST}"

  confirm "Delete these caches?" || return 0
  info "${DIM}\$ rm -rf ~/Library/Caches/* (except kept entries)${RST}"
  local f
  set -f   # keep the patterns in CACHE_KEEP unexpanded while splitting it
  # shellcheck disable=SC2086
  remove_children "$dir" $CACHE_KEEP || f=1
  set +f
  [ -z "${f:-}" ] || warn "some caches are in use or protected and were left in place"
}

# ---------------------------------------------------------------- main

valid_list() {
  local s
  for s in $(echo "$1" | tr ',' ' '); do
    case " $ALL_SECTIONS " in *" $s "*) ;; *) die "unknown section '$s' (valid: $ALL_SECTIONS)" ;; esac
  done
}

need_value() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }
need_number() { case "$2" in '' | *[!0-9]*) die "$1 needs a whole number, got '$2'" ;; esac; }

while [ $# -gt 0 ]; do
  case "$1" in
    -n | --dry-run) DRY_RUN=true ;;
    -y | --yes) ASSUME_YES=true ;;
    --only) need_value "$@"; valid_list "$2"; ONLY=$2; shift ;;
    --skip) need_value "$@"; valid_list "$2"; SKIP=$2; shift ;;
    --sources) need_value "$@"; SOURCES_DIR=${2%/}; shift ;;
    --days) need_value "$@"; need_number "$1" "$2"; STALE_DAYS=$2; shift ;;
    --grace-days) need_value "$@"; need_number "$1" "$2"; GRACE_DAYS=$2; shift ;;
    --no-fetch) DO_FETCH=false ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
  shift
done

[ "$(uname -s)" = Darwin ] || die "this script is for macOS"
[ "$(id -u)" -ne 0 ] || die "don't run this as root; it cleans your own home directory"
[ -n "${HOME:-}" ] && [ "$HOME" != / ] && [ -d "$HOME" ] || die "HOME is not set to a home directory"
if ! $DRY_RUN && ! $ASSUME_YES && ! { : </dev/tty; } 2>/dev/null; then
  die "no terminal to ask for confirmation; use --yes or --dry-run"
fi
if [ -d "$SOURCES_DIR" ]; then
  SOURCES_DIR=$(cd "$SOURCES_DIR" && pwd -P)
fi

WORK_DIR=$(mktemp -d -t clean-disk) || die "mktemp failed"
trap 'rm -rf "$WORK_DIR"' EXIT
trap 'exit 130' INT TERM

selected() {
  if [ -n "$ONLY" ]; then
    case ",$ONLY," in *",$1,"*) ;; *) return 1 ;; esac
  fi
  case ",$SKIP," in *",$1,"*) return 1 ;; esac
  return 0
}

before=$(free_kb)
$DRY_RUN && printf '%sDry run: nothing will be changed.%s\n' "$BOLD" "$RST"
for s in $ALL_SECTIONS; do
  selected "$s" && "section_$s"
done
after=$(free_kb)

header "Summary"
info "free space before: $(human_kb "$before")"
info "free space after:  $(human_kb "$after")"
if [ "$after" -gt "$before" ]; then
  info "${GRN}reclaimed:         $(human_kb $((after - before)))${RST}"
fi
$DRY_RUN || info "${DIM}APFS can take a minute to report freed space.${RST}"
