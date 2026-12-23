#!/usr/bin/env bash
# Worktree lifecycle for Lead-Worker tasks. Adapts to the repo's layout.
#
# Usage:
#   worktree.sh config                        # effective repo config + resolved layout (JSON)
#   worktree.sh path   <slug>                 # resolve target path (JSON), no side effects
#   worktree.sh create <slug> [--base <ref>]  # add worktree on branch ${SOP_BRANCH_PREFIX:-sop/}<slug>
#   worktree.sh integrate <id> --base <ref> <branch>...
#                                             # stage integration worktree on ${SOP_STAGE_PREFIX:-sop-stage/}<id>:
#                                             # merges each branch (--no-ff) onto base; exit 1 on conflict
#   worktree.sh remove <slug> [--force] [--pr-merged]
#                                             # remove worktree; delete branch only if merged into
#                                             # the source worktree's HEAD (the upstream does not
#                                             # count), or with --pr-merged (its PR is merged, e.g.
#                                             # squashed). A stage branch rebuildable from its
#                                             # task branches is deleted too. A worktree whose
#                                             # directory is gone is cleaned up (its entry only).
#                                             # Exit 2, nothing removed, if it is locked (also
#                                             # when its directory exists), if two entries share
#                                             # its path, or if the directory is there but its
#                                             # .git is missing or broken or it belongs to
#                                             # another worktree
#   worktree.sh remove --stage <id> [--force] [--pr-merged]
#                                             # same, for a stage integration worktree
#   worktree.sh list                          # list task + stage worktrees (JSON lines, "kind")
#   worktree.sh status [--check]              # list + state, base, ahead, change counts (JSON lines);
#                                             # --check exits 1 if any is dirty or missing
#   worktree.sh provision <worktree>          # provision an existing worktree (see below)
#   worktree.sh rundir [--archive]            # persistent run dir <git common dir>/sop-run (JSON);
#                                             # --archive renames it to sop-run.<UTC timestamp>
#   worktree.sh pool [--prune] [--project <p>]... [--compose-dir <dir>]
#                                             # Docker address-pool capacity (JSON, exit 0):
#                                             # total/used/free slots, networks per worktree,
#                                             # orphaned Compose networks; --prune removes the
#                                             # orphans. Read-only without --prune. --project /
#                                             # --compose-dir limit orphans to those projects
#   worktree.sh sync                          # fast-forward the source worktree's branch to its
#                                             # upstream (JSON); exit 1 = skipped, nothing changed
#
# Built-in defaults per layout (no config needed):
#   Bare container (<root>/.bare + <root>/<branch>/ worktrees, e.g. <root>/main):
#     worktree dir = branch name: <root>/sop/<slug>, stages <root>/sop-stage/<id>
#     source worktree = the one on the default branch (bare HEAD, e.g. main/)
#     default base    = origin/<default branch> if it exists, else <default branch>
#   Standard repo (.git inside the main checkout):
#     <parent>/worktrees/<repo>/<slug>, stages .../_stage-<id>; source = main checkout;
#     default base = HEAD
#   Both: every new task/stage worktree is provisioned from the source worktree with its
#     gitignored, untracked `.env` / `.env.*` files (copied, mode kept) and `.venv` dirs
#     (symlinked). Disable with SOP_PROVISION=0. Paths not gitignored in the new
#     worktree are skipped, so they never show up as changes or get committed. A link whose
#     pattern matches directories only (".venv/") is skipped too: ignore ".venv" instead.
#     Configured provision paths must be repo-relative and copyMode an octal or symbolic mode;
#     otherwise exit 2 before any worktree or branch is created.
#
# Optional overrides — .agents/spec-ops-pipeline.json, first readable file wins:
#   SOP_CONFIG env  →  <toplevel>/.agents/spec-ops-pipeline.json  →  (bare layout only)
#   <default-branch worktree>/.agents/spec-ops-pipeline.json  →  <bare repo's parent>/.agents/spec-ops-pipeline.json
# Keys: worktreeRoot (env SOP_WORKTREE_ROOT wins; relative to the layout anchor),
#   pathStyle ("slug" | "branch"), defaultBase, sourceWorktree (relative to the anchor),
#   provision ({"copy": [...], "link": [...], "copyMode": "644"} replaces auto-discovery),
#   maxParallel (Worker cap read by the Lead, an integer >= 1, default 4; anything else is an
#   error, exit 2), workerNotes (extra Worker rules),
#   offerBareLayout (false = never offer migrate_to_bare.sh on a standard repo),
#   autoMergeRisk (risk levels whose PRs the Lead merges once open and APPROVEd, a subset of
#   ["L", "M", "H"], default ["L", "M"]; env SOP_AUTO_MERGE_RISK="L,M" or "none"),
#   mergeMethod ("squash" | "merge" | "rebase", default "squash"; env SOP_MERGE_METHOD).
#   The removed autoMerge / SOP_AUTO_MERGE is an error (exit 2) wherever it would have decided
#   the risk levels, so an old opt-out is never silently turned into auto-merging; it is only
#   a warning where an autoMergeRisk / SOP_AUTO_MERGE_RISK of higher precedence decides.
#   autoCleanup (default true; env SOP_AUTO_CLEANUP=1|0): after a PR is merged the Lead removes
#   its worktrees and branches, fast-forwards the source worktree and archives the run dir.
#
# User config — defaults for every repo, overridden key by key by the repo config:
#   SOP_USER_CONFIG env, else ${XDG_CONFIG_HOME:-~/.config}/spec-ops-pipeline/config.json.
#   Only the repo-independent keys are read from it: maxParallel, workerNotes,
#   offerBareLayout, autoMergeRisk, mergeMethod, autoCleanup.
#
# Target root resolution (first hit wins):
#   1. SOP_WORKTREE_ROOT env, or "worktreeRoot" in the repo config
#   2. Bare layout: $(dirname COMMON_DIR)
#   3. Existing linked worktrees: if all share one root, reuse it ("branch" style strips
#      the branch name from each path, "slug" style takes the parent dir).
#      Tool-managed ones (nested inside the main checkout, e.g. .claude/worktrees,
#      or under a dot-dir in $HOME, e.g. ~/.gemini/...) are ignored.
#   4. Standard layout: $(dirname MAIN_WORKTREE)/worktrees/<repo>
#
# The fork-point commit is saved to <worktree git dir>/sop-base so check_scope.sh
# can diff against it later.
#
# Before removing a worktree, `remove` runs `docker compose down` (volumes kept) for each
# Compose project whose containers were all started from inside it, e.g. the dependency
# services `docker compose run` leaves behind. A project that also has containers started
# elsewhere (a name shared with the main checkout) is left running. Disable with
# SOP_COMPOSE_DOWN=0; without docker or a reachable daemon this step is skipped.
# Where `timeout` exists, each Docker query (`docker ps`; every one in `pool`) is bounded by
# SOP_DOCKER_TIMEOUT (seconds, default 30) and
# each `compose down` by SOP_COMPOSE_DOWN_TIMEOUT (default 120); decimals are allowed, anything
# but a positive number means the default. On timeout `remove` warns and continues.
# It then removes the leftover Compose networks (`docker network rm`) of those projects, of
# the default project name of the worktree directory (`docker compose run --rm` leaves
# `<dir>_default` behind) and of the project the worktree's root compose file resolves to
# (`docker compose config`: a top-level `name:` or COMPOSE_PROJECT_NAME, e.g. in a provisioned
# `.env`), but only for a project with no container in any state, and only networks no
# container in any state is attached to (the same rule as `pool --prune`, which it runs).
#
# `pool` reports how many slots of the Docker address pool (daemon `default-address-pools`, or
# Docker's built-in 172.17-31.0.0/16 + 192.168.0.0/16 split at /20 = 31 slots) are taken by
# existing networks: {"docker":true,"pools_from":"daemon"|"default","total":31,"used":28,
# "free":3,"per_worktree":2,"orphans":[...],"pruned":[...]}. `per_worktree` is how many slots
# one worktree's Compose project takes: the non-external networks (incl. `default`) of the
# source worktree's root compose file per `docker compose config`; 0 without a root compose
# file (a compose file in a subdirectory is one project shared by all worktrees); null when
# `docker compose config` fails. Orphans are Compose networks whose project has no
# container in any state and with no container attached. `free` is an upper bound: Docker
# also skips slots that overlap host routes or VPN interfaces. Without docker or a reachable
# (or responding, SOP_DOCKER_TIMEOUT seconds per Docker query, default 30) daemon:
# {"docker":false,"reason":"..."}, still exit 0. When Docker data cannot be read or
# parsed (network ls/inspect fails or is not a JSON list, no valid default-address-pools entry)
# it prints {"docker":true,"error":"...","pruned":[...]} instead, no counts, still exit 0;
# `pruned` lists networks already removed in this call.
set -euo pipefail

readonly BRANCH_PREFIX=${SOP_BRANCH_PREFIX:-sop/}
readonly STAGE_PREFIX=${SOP_STAGE_PREFIX:-sop-stage/}
readonly CONFIG_REL=.agents/spec-ops-pipeline.json
readonly MIN_GIT_MAJOR=2 MIN_GIT_MINOR=31   # --path-format=absolute

die() { printf 'worktree: %s\n' "$*" >&2; exit 2; }
warn() { printf 'worktree: %s\n' "$*" >&2; }

# positive_or <value> <default>: <value> if it is a positive (decimal) number, else <default>.
positive_or() {
  if [[ $1 =~ ^([0-9]+(\.[0-9]*)?|\.[0-9]+)$ && $1 =~ [1-9] ]]; then printf '%s' "$1"
  else printf '%s' "$2"
  fi
}

# with_timeout <seconds> <command>...: exit 124 (137 if it had to be killed) on timeout;
# unbounded where `timeout` is not installed.
with_timeout() {
  local seconds=$1; shift
  if command -v timeout >/dev/null; then timeout -k 5 "$seconds" "$@"; else "$@"; fi
}

json_escape() {
  local s=$1 i c hex
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/\\r}
  if [[ $s == *[[:cntrl:]]* ]]; then
    for ((i = 1; i < 32; i++)); do
      printf -v hex '%02x' "$i"; printf -v c "\\x$hex"
      s=${s//"$c"/\\u00$hex}
    done
  fi
  printf '%s' "$s"
}

require_git() {
  local version major minor
  version=$(git --version | awk '{print $3}')
  IFS=. read -r major minor _ <<<"$version"
  if ((major < MIN_GIT_MAJOR || (major == MIN_GIT_MAJOR && minor < MIN_GIT_MINOR))); then
    die "git >= ${MIN_GIT_MAJOR}.${MIN_GIT_MINOR} required (found $version)"
  fi
  git rev-parse --git-dir >/dev/null 2>&1 || die "not inside a git repository"
}

validate_slug() {
  [[ ${1:-} =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid slug '${1:-}' (use lowercase kebab-case)"
}

# Resolves a config path value: ~ expansion, relative → anchor.
anchor_path() {
  local p=${1/#\~/$HOME}
  [[ $p == /* ]] || p="$ANCHOR_DIR/$p"
  realpath -m "$p"
}

# Populates: CONFIG_FILE
find_config() {
  local toplevel candidate
  local -a candidates=()
  CONFIG_FILE=""
  if [[ -n ${SOP_CONFIG:-} ]]; then
    [[ -r $SOP_CONFIG ]] || die "SOP_CONFIG is not readable: $SOP_CONFIG"
    CONFIG_FILE=$SOP_CONFIG
    return
  fi
  toplevel=$(git rev-parse --show-toplevel 2>/dev/null || true)
  [[ -n $toplevel ]] && candidates+=("$toplevel/$CONFIG_REL")
  if [[ $LAYOUT == bare ]]; then
    # From the container root there is no toplevel; the repo's own copy lives in the
    # default-branch worktree. Only a bare layout owns its parent dir (a standard repo's
    # parent may hold other repos).
    [[ -n $DEFAULT_BRANCH ]] && toplevel=$(worktree_on_branch "$DEFAULT_BRANCH")
    [[ -n $toplevel ]] && candidates+=("$toplevel/$CONFIG_REL")
    candidates+=("$ANCHOR_DIR/$CONFIG_REL")
  fi
  for candidate in "${candidates[@]}"; do
    if [[ -r $candidate ]]; then CONFIG_FILE=$candidate; return; fi
  done
}

# Prints the user config path if one is readable (see the header).
find_user_config() {
  if [[ -n ${SOP_USER_CONFIG:-} ]]; then
    [[ -r $SOP_USER_CONFIG ]] || die "SOP_USER_CONFIG is not readable: $SOP_USER_CONFIG"
    printf '%s' "$SOP_USER_CONFIG"
    return
  fi
  local path=${XDG_CONFIG_HOME:-$HOME/.config}/spec-ops-pipeline/config.json
  [[ -r $path ]] && printf '%s' "$path"
  return 0
}

# Repo config, loaded once by load_config: ".<dotted.key>" -> the text `cfg` prints.
declare -A CFG=()

# load_config: reads CONFIG_FILE into CFG with one python call. Dies (exit 2, one line) when it
# is not a JSON object, so later reads never fail with a traceback.
load_config() {
  CFG=()
  [[ -n $CONFIG_FILE ]] || return 0
  command -v python3 >/dev/null || die "python3 is required to read $CONFIG_FILE"
  local status="" key value
  # NUL-separated records: "ok" or an error message, then key / value pairs.
  {
    IFS= read -r -d '' status || true
    while IFS= read -r -d '' key && IFS= read -r -d '' value; do
      CFG[$key]=$value
    done
  } < <(python3 - "$CONFIG_FILE" <<'PY'
import json, sys

def text(item):
    return str(item).lower() if isinstance(item, bool) else str(item)

def walk(node, prefix, out):
    for key, value in node.items():
        if "." in key or "\0" in key:   # not reachable as a dotted key
            continue
        path = prefix + "." + key
        items = [] if value is None else value if isinstance(value, list) else [value]
        out += [path, "".join(text(i).replace("\0", "") + "\n" for i in items)]
        if isinstance(value, dict):
            walk(value, path, out)

try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("not a JSON object")
    records = ["ok"]
    walk(data, "", records)
    payload = "".join(r + "\0" for r in records).encode("utf-8", "surrogateescape")
except Exception as e:
    payload = (" ".join(str(e).split()) + "\0").encode("utf-8", "replace")
sys.stdout.buffer.write(payload)
PY
)
  [[ $status == ok ]] || die "cannot read $CONFIG_FILE: ${status:-python3 failed}"
}

# cfg <dotted.key>: prints a scalar, or one line per list item; nothing if unset.
cfg() { printf '%s' "${CFG[".$1"]-}"; }

# cfg_has <key>: succeeds if the repo config sets the top-level key (even to an empty value).
cfg_has() { [[ -n ${CFG[".$1"]+set} ]]; }

# Prints the path of the worktree checked out on branch $1 (bare entry excluded).
worktree_on_branch() {
  git worktree list --porcelain | awk -v b="refs/heads/$1" '
    /^worktree / { path = substr($0, 10); next }
    /^branch /   { if (!found && substr($0, 8) == b) { print path; found = 1 } }'
}

# Populates: COMMON_DIR LAYOUT MAIN_WORKTREE ANCHOR_DIR REPO_NAME DEFAULT_BRANCH
#            CONFIG_FILE PATH_STYLE DEFAULT_BASE SOURCE_WORKTREE
inspect_repo() {
  local source
  COMMON_DIR=$(git rev-parse --path-format=absolute --git-common-dir)
  DEFAULT_BRANCH=""
  if [[ $(git -C "$COMMON_DIR" config --bool core.bare 2>/dev/null || true) == true ]]; then
    LAYOUT=bare
    MAIN_WORKTREE=""
    ANCHOR_DIR=$(dirname "$COMMON_DIR")
    case $(basename "$COMMON_DIR") in
      .bare|.git) REPO_NAME=$(basename "$ANCHOR_DIR") ;;
      *)          REPO_NAME=$(basename "$COMMON_DIR" .git) ;;
    esac
    DEFAULT_BRANCH=$(git -C "$COMMON_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  else
    LAYOUT=standard
    # The first `worktree list` entry is always the main worktree, even when
    # called from inside a linked worktree (where --show-toplevel would lie).
    MAIN_WORKTREE=$(git worktree list --porcelain | awk '!found && /^worktree /{sub(/^worktree /, ""); print; found = 1}')
    ANCHOR_DIR=$(dirname "$MAIN_WORKTREE")
    REPO_NAME=$(basename "$MAIN_WORKTREE")
  fi

  find_config
  load_config
  PATH_STYLE=$(cfg pathStyle)
  if [[ -z $PATH_STYLE ]]; then
    if [[ $LAYOUT == bare ]]; then PATH_STYLE=branch; else PATH_STYLE=slug; fi
  fi
  [[ $PATH_STYLE == slug || $PATH_STYLE == branch ]] ||
    die "pathStyle must be \"slug\" or \"branch\" (got '$PATH_STYLE' in $CONFIG_FILE)"

  DEFAULT_BASE=$(cfg defaultBase)
  if [[ -z $DEFAULT_BASE ]]; then
    if [[ -z $DEFAULT_BRANCH ]]; then DEFAULT_BASE=HEAD
    elif git show-ref --verify --quiet "refs/remotes/origin/$DEFAULT_BRANCH"; then
      DEFAULT_BASE="origin/$DEFAULT_BRANCH"
    else DEFAULT_BASE=$DEFAULT_BRANCH
    fi
  fi

  source=$(cfg sourceWorktree)
  if [[ -n $source ]]; then SOURCE_WORKTREE=$(anchor_path "$source")
  elif [[ $LAYOUT == standard ]]; then SOURCE_WORKTREE=$MAIN_WORKTREE
  else
    SOURCE_WORKTREE=""
    [[ -n $DEFAULT_BRANCH ]] && SOURCE_WORKTREE=$(worktree_on_branch "$DEFAULT_BRANCH")
    if [[ -z $SOURCE_WORKTREE && -n $DEFAULT_BRANCH && -d $ANCHOR_DIR/$DEFAULT_BRANCH ]]; then
      SOURCE_WORKTREE="$ANCHOR_DIR/$DEFAULT_BRANCH"
    fi
  fi
}

# Prints "path<TAB>branch<TAB>prunable(0|1)" for each linked (non-main, non-bare) worktree.
worktree_entries() {
  git worktree list --porcelain | awk '
    function flush() { if (n > 1 && path != "" && !bare) print path "\t" branch "\t" prunable }
    /^worktree / { flush(); n++; path = substr($0, 10); branch = ""; bare = 0; prunable = 0; next }
    /^branch /   { branch = substr($0, 8); sub(/^refs\/heads\//, "", branch); next }
    /^bare$/     { bare = 1; next }
    /^prunable/  { prunable = 1; next }
    END          { flush() }'
}

# Prints "path<TAB>branch" for each linked, non-prunable worktree.
linked_worktrees() {
  worktree_entries | awk -F'\t' '$3 == 0 { print $1 "\t" $2 }'
}

configured_root() {
  local root=${SOP_WORKTREE_ROOT:-}
  [[ -n $root ]] || root=$(cfg worktreeRoot)
  [[ -n $root ]] || return 1
  anchor_path "$root"
}

is_tool_managed() {
  # Nested inside the main checkout (e.g. <repo>/.claude/worktrees) or under a
  # dot-dir in $HOME (e.g. ~/.gemini/antigravity-cli/worktrees).
  [[ -n $MAIN_WORKTREE && $1 == "$MAIN_WORKTREE"/* ]] || [[ $1 =~ ^$HOME/\.[^/]+/ ]]
}

existing_parent() {
  local roots path branch
  roots=$(linked_worktrees | while IFS=$'\t' read -r path branch; do
    is_tool_managed "$path" && continue
    if [[ $PATH_STYLE == branch && -n $branch && $path == */"$branch" ]]; then
      printf '%s\n' "${path%/"$branch"}"
    else
      dirname "$path"
    fi
  done | sort -u)
  [[ -n $roots && $(wc -l <<<"$roots") -eq 1 ]] || return 1
  printf '%s' "$roots"
}

# Populates: ROOT_DIR RESOLVED_BY
resolve_root() {
  local root
  if root=$(configured_root); then
    ROOT_DIR=$root RESOLVED_BY=config
  elif [[ $LAYOUT == bare ]]; then
    ROOT_DIR=$ANCHOR_DIR RESOLVED_BY=bare-layout
  elif root=$(existing_parent); then
    ROOT_DIR=$root RESOLVED_BY=existing-worktrees
  else
    ROOT_DIR="$ANCHOR_DIR/worktrees/$REPO_NAME" RESOLVED_BY=standard-layout
  fi
}

# resolve_path task|stage <name>  →  Populates: WORKTREE_PATH ROOT_DIR RESOLVED_BY
resolve_path() {
  local kind=$1 name=$2 rel
  resolve_root
  if [[ $PATH_STYLE == branch ]]; then
    if [[ $kind == stage ]]; then rel="$STAGE_PREFIX$name"; else rel="$BRANCH_PREFIX$name"; fi
  else
    if [[ $kind == stage ]]; then rel="_stage-$name"; else rel=$name; fi
  fi
  WORKTREE_PATH=$(realpath -m "$ROOT_DIR/$rel")
}

find_task_worktree() {
  # Prints the path of the worktree checked out on the task branch: a live entry if there is
  # one, else a prunable one.
  worktree_entries | awk -F'\t' -v b="$1" '
    $2 != b { next }
    $3 == 0 && live == "" { live = $1 }
    $3 == 1 && stale == "" { stale = $1 }
    END { if (live != "") print live; else if (stale != "") print stale }'
}

# Prints the "locked [reason]" line of the worktree at $1, nothing if it is not locked.
worktree_lock() {
  git worktree list --porcelain | WT="worktree $1" awk '
    /^worktree / { on = ($0 == ENVIRON["WT"]) }
    on && /^locked/ { print }'
}

# Succeeds if more than one worktree entry has the path $1 (e.g. one worktree moved onto
# another's path and repaired): which of them a removal would hit is then not the caller's choice.
worktree_path_shared() {
  (($(git worktree list --porcelain | grep -cxF "worktree $1" || true) > 1))
}

# Succeeds if <dir>/.git and this repository's admin dir for it point at each other. Plain file
# reads: `git -C` on a directory without a valid .git would act on an enclosing repository.
worktree_link_ok() {
  local wt=$1 admin="" back=""
  [[ -f $wt/.git ]] || return 1
  IFS= read -r admin <"$wt/.git" || true
  [[ $admin == "gitdir: "* ]] || return 1
  admin=${admin#gitdir: }
  [[ $admin == /* ]] || admin=$wt/$admin
  [[ $(dirname "$admin") -ef $COMMON_DIR/worktrees && -f $admin/gitdir ]] || return 1
  IFS= read -r back <"$admin/gitdir" || true
  [[ $back == /* ]] || back=$admin/$back
  [[ $back -ef $wt/.git ]]
}

# merge_target_dir <worktree being removed>: the directory whose HEAD decides "merged": the
# source worktree, never the current directory. Without a usable one (or if it is the worktree
# being removed), the common dir, whose HEAD is the main worktree's / default branch.
merge_target_dir() {
  local top
  if [[ -n $SOURCE_WORKTREE && -d $SOURCE_WORKTREE ]] &&
     [[ $(git -C "$SOURCE_WORKTREE" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) == "$COMMON_DIR" ]] &&
     top=$(git -C "$SOURCE_WORKTREE" rev-parse --show-toplevel 2>/dev/null) && [[ ! $top -ef $1 ]]; then
    printf '%s' "$SOURCE_WORKTREE"
  else
    printf '%s' "$COMMON_DIR"
  fi
}

# Populates: COPIES LINKS COPY_MODE PROVISION_FROM (config | auto | disabled | no-source)
provision_lists() {
  local rel name
  COPIES=() LINKS=() COPY_MODE=""
  if cfg_has provision; then
    PROVISION_FROM=config
    mapfile -t COPIES < <(cfg provision.copy)
    mapfile -t LINKS < <(cfg provision.link)
    COPY_MODE=$(cfg provision.copyMode)
  elif [[ ${SOP_PROVISION:-1} == 0 ]]; then
    PROVISION_FROM=disabled
    return 0
  else
    PROVISION_FROM=auto
    [[ -n $SOURCE_WORKTREE && -d $SOURCE_WORKTREE ]] || return 0
    # Ignored, untracked paths; --directory collapses ignored dirs (so .venv is one entry).
    while IFS= read -r -d '' rel; do
      rel=${rel%/} name=${rel##*/}
      case $name in
        .venv)       [[ -d $SOURCE_WORKTREE/$rel ]] && LINKS+=("$rel") ;;
        .env|.env.*) [[ -f $SOURCE_WORKTREE/$rel ]] && COPIES+=("$rel") ;;
      esac
    done < <(git -C "$SOURCE_WORKTREE" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null)
  fi
  if [[ -z $SOURCE_WORKTREE || ! -d $SOURCE_WORKTREE ]] && ((${#COPIES[@]} + ${#LINKS[@]})); then
    PROVISION_FROM=no-source
  fi
  return 0
}

# check_provision: dies (exit 2) on a configured provision path or copyMode that could only fail
# halfway through. Call after provision_lists.
check_provision() {
  local rel clause='([ugoa]*([-+=]([rwxXst]*|[ugo]))+|[-+=]0*[0-7]{1,4})'
  [[ $PROVISION_FROM != auto && $PROVISION_FROM != disabled ]] || return 0
  for rel in "${COPIES[@]}" "${LINKS[@]}"; do
    [[ $rel != /* && /$rel/ != */../* ]] || die "provision path must be repo-relative: $rel"
  done
  [[ -z $COPY_MODE || $COPY_MODE =~ ^0*[0-7]{1,4}$ || $COPY_MODE =~ ^$clause(,$clause)*$ ]] ||
    die "provision.copyMode must be an octal or symbolic mode (got '$COPY_MODE' in $CONFIG_FILE)"
}

# provision <worktree>: copy / symlink gitignored local files from the source worktree.
# Populates: PROVISIONED (JSON array body)
provision() {
  local wt=$1 rel
  PROVISIONED=""
  provision_lists
  check_provision
  if [[ $PROVISION_FROM == no-source ]]; then
    warn "provision skipped: no source worktree found (set \"sourceWorktree\" in .agents/spec-ops-pipeline.json)"
    return 0
  fi
  for rel in "${COPIES[@]}"; do [[ -n $rel ]] && provision_one copy "$wt" "$rel" "$COPY_MODE"; done
  for rel in "${LINKS[@]}"; do [[ -n $rel ]] && provision_one link "$wt" "$rel" ""; done
  return 0
}

provision_one() {
  local how=$1 wt=$2 rel=$3 mode=$4 src dest
  # `ln -s` fails on a destination ending in "/" or "/.", and "dir/" would match a dir-only pattern.
  while [[ $how == link && ( $rel == */ || $rel == */. ) ]]; do rel=${rel%.}; rel=${rel%/}; done
  src="$SOURCE_WORKTREE/$rel" dest="$wt/$rel"
  if [[ ! -e $src ]]; then warn "provision: $src not found, skipped"; return 0; fi
  if [[ -e $dest || -L $dest ]]; then warn "provision: $rel already exists, left as is"; return 0; fi
  if ! git -C "$wt" check-ignore -q "$rel"; then
    # A pattern with a trailing slash ignores the directory but not a symlink to it.
    if [[ $how == link && -d $src ]] && git -C "$wt" check-ignore -q "$rel/"; then
      warn "provision: $rel is ignored only as a directory in $wt, so a link to it would not be; skipped (ignore \"${rel##*/}\" without the trailing slash)"
    else
      warn "provision: $rel is not gitignored in $wt, skipped"
    fi
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  case $how in
    copy) cp -pR "$src" "$dest"; [[ -z $mode ]] || chmod -- "$mode" "$dest" ;;
    link) ln -s "$src" "$dest" ;;
  esac
  PROVISIONED+="${PROVISIONED:+,}\"$(json_escape "$how:$rel")\""
}

# Removes directories left empty between a removed worktree and the root ("branch" style).
# The caller resolves ROOT_DIR before the removal, while the config is still readable.
prune_empty_parents() {
  local dir
  dir=$(dirname "$1")
  while [[ $dir == "$ROOT_DIR"/* ]] && rmdir "$dir" 2>/dev/null; do
    dir=$(dirname "$dir")
  done
}

# Projects compose_down handled, i.e. whose containers were all inside the worktree.
COMPOSE_OWN_PROJECTS=()

# compose_down <worktree>: stops Compose projects started only from inside the worktree.
compose_down() {
  local wt=$1 rows project dir rc=0 ps_limit down_limit
  [[ ${SOP_COMPOSE_DOWN:-1} != 0 ]] && command -v docker >/dev/null || return 0
  ps_limit=$(positive_or "${SOP_DOCKER_TIMEOUT:-}" 30)
  down_limit=$(positive_or "${SOP_COMPOSE_DOWN_TIMEOUT:-}" 120)
  rows=$(with_timeout "$ps_limit" docker ps -a --filter label=com.docker.compose.project \
    --format '{{.Label "com.docker.compose.project"}}{{"\t"}}{{.Label "com.docker.compose.project.working_dir"}}' \
    2>/dev/null) || rc=$?
  if ((rc)); then
    ((rc != 124 && rc != 137)) || warn "docker ps timed out after ${ps_limit}s; Compose projects not stopped"
    return 0
  fi
  # "project<TAB>1" if the container's working dir is inside the worktree, else "project<TAB>0".
  rows=$(awk -F'\t' -v wt="$wt" '$1 != "" { print $1 "\t" ($2 == wt || index($2, wt "/") == 1) "\t" $2 }' <<<"$rows")
  while IFS= read -r project; do
    [[ -n $project ]] || continue
    if awk -F'\t' -v p="$project" '$1 == p && $2 == 0 { found = 1 } END { exit !found }' <<<"$rows"; then
      warn "compose project '$project' also has containers outside $wt; left running"
      continue
    fi
    COMPOSE_OWN_PROJECTS+=("$project")
    dir=$(awk -F'\t' -v p="$project" '!found && $1 == p { print $3; found = 1 }' <<<"$rows")
    [[ -d $dir ]] || dir=/
    rc=0
    (cd "$dir" && with_timeout "$down_limit" docker compose -p "$project" down) >&2 || rc=$?
    if ((rc == 0)); then
      printf 'stopped compose project: %s\n' "$project" >&2
    elif ((rc == 124 || rc == 137)); then
      warn "docker compose down timed out after ${down_limit}s for project '$project'; removing the worktree anyway"
    else
      warn "docker compose down failed for project '$project'; removing the worktree anyway"
    fi
  done < <(awk -F'\t' '$2 == 1 { print $1 }' <<<"$rows" | sort -u)
}

# reclaim_networks <worktree>: after compose_down, removes the networks of Compose projects that
# have no container left in any state: the projects compose_down handled, the default project
# name of the worktree directory and the project its root compose file resolves to. Runs
# `pool --prune` limited to those projects, so the orphan rule lives in one place.
reclaim_networks() {
  local wt=$1 p out args=()
  [[ ${SOP_COMPOSE_DOWN:-1} != 0 ]] && command -v docker >/dev/null || return 0
  command -v python3 >/dev/null || { warn "python3 not found; Compose networks not reclaimed"; return 0; }
  for p in "${COMPOSE_OWN_PROJECTS[@]}"; do args+=(--project "$p"); done
  out=$(cmd_pool --prune --compose-dir "$wt" "${args[@]}") || true
  [[ $out != *'"error"'* ]] || warn "Compose networks not reclaimed: $out"
}

emit_json() {
  printf '{"layout":"%s","repo":"%s","common_dir":"%s","main_worktree":"%s","worktree_path":"%s","branch":"%s","resolved_by":"%s","path_style":"%s"%s}\n' \
    "$LAYOUT" "$(json_escape "$REPO_NAME")" "$(json_escape "$COMMON_DIR")" "$(json_escape "$MAIN_WORKTREE")" \
    "$(json_escape "$WORKTREE_PATH")" "$(json_escape "$1")" "$RESOLVED_BY" "$PATH_STYLE" "${2:-}"
}

cmd_config() {
  command -v python3 >/dev/null || die "python3 is required"
  resolve_root
  provision_lists
  local user_config
  user_config=$(find_user_config)
  python3 - "$CONFIG_FILE" "$LAYOUT" "$REPO_NAME" "$ANCHOR_DIR" "$MAIN_WORKTREE" \
    "$SOURCE_WORKTREE" "$ROOT_DIR" "$RESOLVED_BY" "$PATH_STYLE" "$DEFAULT_BRANCH" \
    "$DEFAULT_BASE" "$BRANCH_PREFIX" "$STAGE_PREFIX" "$PROVISION_FROM" "$COPY_MODE" \
    "$(printf '%s\n' "${COPIES[@]}")" "$(printf '%s\n' "${LINKS[@]}")" \
    "$user_config" "${SOP_AUTO_MERGE_RISK:-}" "${SOP_MERGE_METHOD:-}" \
    "${SOP_AUTO_CLEANUP:-}" "${SOP_AUTO_MERGE:-}" <<'PY'
import json, sys
(config, layout, repo, anchor, main_wt, source, root, resolved_by, path_style,
 default_branch, default_base, branch_prefix, stage_prefix, provision_from, copy_mode,
 copies, links, user_config, env_auto_merge_risk,
 env_merge_method, env_auto_cleanup, env_auto_merge) = sys.argv[1:23]
RISKS = ("L", "M", "H")
USER_KEYS = ("maxParallel", "workerNotes", "offerBareLayout", "autoMergeRisk", "mergeMethod",
             "autoCleanup")

def fail(message):
    print(f"worktree: {message}", file=sys.stderr)
    sys.exit(2)

def load(path):
    if not path:
        return {}
    try:
        with open(path) as f:
            value = json.load(f)
    except (OSError, ValueError) as e:
        fail(f"cannot read {path}: {e}")
    if not isinstance(value, dict):
        fail(f"{path} must hold a JSON object")
    return value

repo_data, user_data = load(config), load(user_config)

def check_removed_auto_merge():
    # autoMerge / SOP_AUTO_MERGE were removed. Walk the old precedence (env before files,
    # repo before user, autoMergeRisk before autoMerge in one layer): where the removed key
    # would still have decided, fail, so an old "manual" opt-out never turns into auto-merging.
    layers = [
        ("env SOP_AUTO_MERGE", env_auto_merge_risk, env_auto_merge,
         "set SOP_AUTO_MERGE_RISK instead (manual -> none, low-risk -> L, all -> L,M,H)"),
    ]
    for path, layer in ((config, repo_data), (user_config, user_data)):
        if path:
            layers.append((f"autoMerge in {path}", "autoMergeRisk" in layer, "autoMerge" in layer,
                           'replace it with autoMergeRisk ("manual" -> [], "low-risk" -> ["L"], '
                           '"all" -> ["L", "M", "H"])'))
    decided = False
    for where, has_risk, has_legacy, fix in layers:
        if has_legacy:
            if decided or has_risk:
                print(f"worktree: {where} was removed and is ignored; {fix}", file=sys.stderr)
            else:
                fail(f"{where} was removed; {fix}")
        decided = decided or bool(has_risk)

check_removed_auto_merge()

# The repo config wins key by key; the user config only fills in USER_KEYS.
data, origin = dict(repo_data), {}
origin.update((key, config) for key in data)
for key, value in user_data.items():
    if key in USER_KEYS and key not in data:
        data[key], origin[key] = value, user_config

def choice(key, env_name, env_value, allowed, default):
    value = env_value or data.get(key, default)
    if value not in allowed:
        where = f"env {env_name}" if env_value else f"{key} in {origin[key]}"
        fail(f"{key} must be one of: {' '.join(allowed)} (got '{value}' from {where})")
    return value

def risk_levels():
    if env_auto_merge_risk:
        where = "env SOP_AUTO_MERGE_RISK"
        value = [] if env_auto_merge_risk == "none" else \
            [r.strip() for r in env_auto_merge_risk.split(",") if r.strip()]
    elif "autoMergeRisk" in data:
        where, value = f"autoMergeRisk in {origin['autoMergeRisk']}", data["autoMergeRisk"]
    else:
        return ["L", "M"]
    if not isinstance(value, list) or any(r not in RISKS for r in value):
        fail(f"autoMergeRisk must be a list of {', '.join(RISKS)} (got {json.dumps(value)} from {where})")
    return [r for r in RISKS if r in value]

max_parallel = data.get("maxParallel", 4)
if not isinstance(max_parallel, int) or isinstance(max_parallel, bool) or max_parallel < 1:
    fail(f"maxParallel must be an integer >= 1 (got {json.dumps(max_parallel)} from {origin['maxParallel']})")
auto_merge_risk = risk_levels()
merge_method = choice("mergeMethod", "SOP_MERGE_METHOD", env_merge_method,
                      ("squash", "merge", "rebase"), "squash")
if env_auto_cleanup:
    if env_auto_cleanup not in ("0", "1"):
        fail(f"SOP_AUTO_CLEANUP must be 0 or 1 (got '{env_auto_cleanup}')")
    auto_cleanup = env_auto_cleanup == "1"
else:
    auto_cleanup = data.get("autoCleanup", True)
    if not isinstance(auto_cleanup, bool):
        fail(f"autoCleanup must be true or false (got {json.dumps(auto_cleanup)} from {origin['autoCleanup']})")
offer_bare = layout == "standard" and data.get("offerBareLayout", True) is not False
print(json.dumps({
    "config_file": config or None,
    "user_config_file": user_config or None,
    "layout": layout,
    "repo": repo,
    "anchor": anchor,
    "main_worktree": main_wt or None,
    "source_worktree": source or None,
    "worktree_root": root,
    "resolved_by": resolved_by,
    "path_style": path_style,
    "default_branch": default_branch or None,
    "default_base": default_base,
    "branch_prefix": branch_prefix,
    "stage_prefix": stage_prefix,
    "provision": {
        "from": provision_from,
        "copy": [p for p in copies.splitlines() if p],
        "link": [p for p in links.splitlines() if p],
        "copy_mode": copy_mode or "preserve",
    },
    "max_parallel": max_parallel,
    "worker_notes": data.get("workerNotes", []),
    "offer_bare_migration": offer_bare,
    "auto_merge_risk": auto_merge_risk,
    "merge_method": merge_method,
    "auto_cleanup": auto_cleanup,
}, ensure_ascii=False, indent=2))
PY
}

cmd_path() {
  validate_slug "${1:-}"
  resolve_path task "$1"
  emit_json "$BRANCH_PREFIX$1"
}

cmd_create() {
  local slug=${1:-} base=$DEFAULT_BASE base_sha branch
  validate_slug "$slug"; shift
  while (($#)); do
    case $1 in
      --base) [[ $# -ge 2 ]] || die "--base needs a value"; base=$2; shift 2 ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  branch="$BRANCH_PREFIX$slug"
  base_sha=$(git rev-parse --verify --quiet "$base^{commit}") || die "base ref '$base' not found"
  git show-ref --verify --quiet "refs/heads/$branch" && die "branch '$branch' already exists"
  resolve_path task "$slug"
  [[ -e $WORKTREE_PATH ]] && die "target path already exists: $WORKTREE_PATH"
  provision_lists
  check_provision

  mkdir -p "$(dirname "$WORKTREE_PATH")"
  git worktree add --quiet -b "$branch" "$WORKTREE_PATH" "$base_sha" >&2
  printf '%s\n' "$base_sha" >"$(git -C "$WORKTREE_PATH" rev-parse --absolute-git-dir)/sop-base"
  provision "$WORKTREE_PATH"
  emit_json "$branch" ",\"base\":\"$base_sha\",\"provisioned\":[$PROVISIONED]"
}

cmd_integrate() {
  local id=${1:-} base="" base_sha branch b file merged_json=""
  local -a branches=() conflicts=()
  validate_slug "$id"; shift
  while (($#)); do
    case $1 in
      --base) [[ $# -ge 2 ]] || die "--base needs a value"; base=$2; shift 2 ;;
      -*) die "unknown argument: $1" ;;
      *) branches+=("$1"); shift ;;
    esac
  done
  [[ -n $base ]] || die "--base is required"
  ((${#branches[@]})) || die "no branches to integrate"
  branch="$STAGE_PREFIX$id"
  base_sha=$(git rev-parse --verify --quiet "$base^{commit}") || die "base ref '$base' not found"
  git show-ref --verify --quiet "refs/heads/$branch" && die "branch '$branch' already exists"
  for b in "${branches[@]}"; do
    git show-ref --verify --quiet "refs/heads/$b" || die "branch '$b' not found"
    [[ -n $(git rev-list -n 1 "$base_sha..$b") ]] ||
      die "branch '$b' has no commits beyond base (commit the approved changes first)"
  done
  resolve_path stage "$id"
  [[ -e $WORKTREE_PATH ]] && die "target path already exists: $WORKTREE_PATH"
  provision_lists
  check_provision

  mkdir -p "$(dirname "$WORKTREE_PATH")"
  git worktree add --quiet -b "$branch" "$WORKTREE_PATH" "$base_sha" >&2
  printf '%s\n' "$base_sha" >"$(git -C "$WORKTREE_PATH" rev-parse --absolute-git-dir)/sop-base"
  provision "$WORKTREE_PATH"

  for b in "${branches[@]}"; do
    if ! git -C "$WORKTREE_PATH" merge --quiet --no-ff --no-edit "$b" >&2; then
      conflicts=()
      while IFS= read -r -d '' file; do conflicts+=("$file"); done \
        < <(git -C "$WORKTREE_PATH" diff -z --name-only --diff-filter=U)
      git -C "$WORKTREE_PATH" merge --abort >/dev/null 2>&1 || true
      for file in "${conflicts[@]}"; do
        [[ $file != *[[:cntrl:]]* ]] || printf -v file '%q' "$file"
        printf 'CONFLICT  %s\n' "$file"
      done
      printf 'worktree: merging %s into %s failed; worktree kept at %s (merged so far: [%s])\n' \
        "$b" "$branch" "$WORKTREE_PATH" "$merged_json" >&2
      exit 1
    fi
    merged_json+="${merged_json:+,}\"$(json_escape "$b")\""
  done
  emit_json "$branch" ",\"base\":\"$base_sha\",\"merged\":[$merged_json],\"provisioned\":[$PROVISIONED]"
}

cmd_remove() {
  local name="" prefix=$BRANCH_PREFIX force=0 pr_merged=0 branch path dirty lock missing=0 target
  while (($#)); do
    case $1 in
      --force) force=1; shift ;;
      --pr-merged) pr_merged=1; shift ;;
      --stage)
        [[ $# -ge 2 && -z $name ]] || die "usage: remove <slug> | remove --stage <id>"
        prefix=$STAGE_PREFIX name=$2; shift 2 ;;
      -*) die "unknown argument: $1" ;;
      *) [[ -z $name ]] || die "unexpected argument: $1"; name=$1; shift ;;
    esac
  done
  validate_slug "$name"
  branch="$prefix$name"
  path=$(find_task_worktree "$branch")
  [[ -n $path ]] || die "no worktree found on branch '$branch'"

  [[ -e $path || -L $path ]] || missing=1
  # Every refusal comes before the first side effect (compose down, networks, removal, branch).
  lock=$(worktree_lock "$path")
  if [[ -n $lock ]]; then
    ((missing == 0)) ||
      die "worktree is $lock and its directory is missing: $path (git worktree unlock it first)"
    die "worktree is $lock, nothing removed: $path (git worktree unlock it first)"
  fi
  ! worktree_path_shared "$path" ||
    die "more than one worktree entry has this path, nothing removed: $path (see git worktree list)"
  if ((!missing)); then
    worktree_link_ok "$path" ||
      die "worktree .git is missing or broken, nothing removed: $path (see git worktree repair)"
    [[ $(git -C "$path" symbolic-ref --quiet HEAD) == "refs/heads/$branch" ]] ||
      die "directory belongs to another worktree (not on $branch), nothing removed: $path"
    # Provisioned files are gitignored, so they never count as dirty here.
    dirty=$(git -C "$path" status --porcelain)
    if [[ -n $dirty && $force -eq 0 ]]; then
      printf '%s\n' "$dirty" >&2
      die "worktree has uncommitted changes: $path (re-run with --force to discard)"
    fi
  fi
  target=$(merge_target_dir "$path")
  [[ $PATH_STYLE != branch ]] || resolve_root
  # Run from inside the worktree, git would lose its current directory with the removal.
  [[ $(pwd -P)/ != "$path"/* ]] || cd "$COMMON_DIR"
  compose_down "$path"
  reclaim_networks "$path"
  if ((force)); then git worktree remove --force "$path"; else git worktree remove "$path"; fi
  ((missing == 0)) || printf 'worktree directory was already gone: %s\n' "$path" >&2
  printf 'removed worktree: %s\n' "$path" >&2
  [[ $PATH_STYLE == branch ]] && prune_empty_parents "$path"

  # Not `git branch -d`: with an upstream set, it accepts a branch merged only into that.
  # A HEAD that is the branch itself (bare HEAD on it) proves nothing about a merge.
  if [[ $(git -C "$target" symbolic-ref --quiet HEAD) != "refs/heads/$branch" ]] &&
     git -C "$target" merge-base --is-ancestor "refs/heads/$branch" HEAD &&
     git branch -D "$branch" >/dev/null 2>&1; then
    printf 'deleted merged branch: %s\n' "$branch" >&2
  elif ((pr_merged)) && git branch -D "$branch" >/dev/null 2>&1; then
    # A squash or rebase merge leaves no trace of the branch in HEAD; the caller checked the PR.
    printf 'deleted branch (PR merged): %s\n' "$branch" >&2
  elif [[ $prefix == "$STAGE_PREFIX" &&
          -z $(git rev-list --no-merges "refs/heads/$branch" --not --exclude="$branch" --branches) ]] &&
       git branch -D "$branch" >/dev/null 2>&1; then
    # A stage branch holding only merges of still-existing branches can be rebuilt
    # with `integrate`, so drop it to let the same stage id be integrated again.
    printf 'deleted stage branch (rebuildable from its task branches): %s\n' "$branch" >&2
  else
    printf 'kept branch (not merged into HEAD): %s\n' "$branch" >&2
  fi
}

cmd_list() {
  local path branch kind name
  linked_worktrees | while IFS=$'\t' read -r path branch; do
    if [[ $branch == "$STAGE_PREFIX"* ]]; then kind=stage name=${branch#"$STAGE_PREFIX"}
    elif [[ $branch == "$BRANCH_PREFIX"* ]]; then kind=task name=${branch#"$BRANCH_PREFIX"}
    else continue
    fi
    printf '{"kind":"%s","slug":"%s","branch":"%s","path":"%s"}\n' \
      "$kind" "$(json_escape "$name")" "$(json_escape "$branch")" "$(json_escape "$path")"
  done
}

# Prints "<kind> <slug>" for a spec-ops-pipeline branch; fails for any other branch.
sop_kind() {
  if [[ $1 == "$STAGE_PREFIX"* ]]; then printf 'stage %s\n' "${1#"$STAGE_PREFIX"}"
  elif [[ $1 == "$BRANCH_PREFIX"* ]]; then printf 'task %s\n' "${1#"$BRANCH_PREFIX"}"
  else return 1
  fi
}

cmd_status() {
  local check=0 bad=0 path branch prunable kind name state head base base_file ahead
  local staged unstaged untracked conflicts
  export GIT_OPTIONAL_LOCKS=0   # read-only: no index refresh, no lock contention with Workers
  while (($#)); do
    case $1 in
      --check) check=1; shift ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  while IFS=$'\t' read -r path branch prunable; do
    read -r kind name < <(sop_kind "$branch") || continue
    head=null base=null ahead=null staged=0 unstaged=0 untracked=0 conflicts=0
    if ((prunable)) || [[ ! -d $path ]]; then
      state=missing
    else
      head="\"$(git -C "$path" rev-parse --short HEAD)\""
      base_file="$(git -C "$path" rev-parse --absolute-git-dir)/sop-base"
      if [[ -r $base_file ]]; then
        base="\"$(<"$base_file")\""
        ahead=$(git -C "$path" rev-list --count "$(<"$base_file")..HEAD")
      fi
      read -r staged unstaged untracked conflicts < <(git -C "$path" status --porcelain=v1 | awk '
        { xy = substr($0, 1, 2); x = substr(xy, 1, 1); y = substr(xy, 2, 1) }
        xy == "??" { u++; next }
        xy ~ /^(DD|AU|UD|UA|DU|AA|UU)$/ { c++; next }
        { if (x != " ") s++; if (y != " ") w++ }
        END { print s + 0, w + 0, u + 0, c + 0 }')
      if ((staged + unstaged + untracked + conflicts)); then state=dirty; else state=clean; fi
    fi
    [[ $state == clean ]] || bad=1
    printf '{"kind":"%s","slug":"%s","branch":"%s","path":"%s","state":"%s","head":%s,"base":%s,"ahead_of_base":%s,"staged":%d,"unstaged":%d,"untracked":%d,"conflicts":%d}\n' \
      "$kind" "$(json_escape "$name")" "$(json_escape "$branch")" "$(json_escape "$path")" \
      "$state" "$head" "$base" "$ahead" "$staged" "$unstaged" "$untracked" "$conflicts"
  done < <(worktree_entries)
  ((check == 0 || bad == 0))
}

cmd_provision() {
  local wt=${1:-}
  [[ -n $wt && $# -eq 1 ]] || die "usage: provision <worktree>"
  [[ -d $wt ]] || die "not a directory: $wt"
  wt=$(realpath "$wt")
  [[ $(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) == "$COMMON_DIR" ]] ||
    die "not a worktree of this repository: $wt"
  [[ -z $SOURCE_WORKTREE || $wt != "$(realpath -m "$SOURCE_WORKTREE")" ]] ||
    die "refusing to provision the source worktree itself: $wt"
  provision "$wt"
  printf '{"worktree_path":"%s","provisioned":[%s]}\n' "$(json_escape "$wt")" "$PROVISIONED"
}

# The run dir holds a run's plan, specs, whitelists, logs, and state.json. It lives in the
# git common dir: outside every work tree (no effect on baselines or scope gates), shared by
# all worktrees, and kept across agent sessions.
cmd_rundir() {
  local archive=0 dir=$COMMON_DIR/sop-run target
  while (($#)); do
    case $1 in
      --archive) archive=1; shift ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  if ((archive)); then
    [[ -d $dir ]] || die "no run dir to archive: $dir"
    target=$dir.$(date -u +%Y%m%dT%H%M%SZ)
    [[ -e $target ]] && die "archive target already exists: $target"
    mv "$dir" "$target"
    printf '{"archived":"%s"}\n' "$(json_escape "$target")"
    return
  fi
  mkdir -p "$dir/logs"
  printf '{"run_dir":"%s","logs":"%s","has_state":%s}\n' "$(json_escape "$dir")" \
    "$(json_escape "$dir/logs")" "$([[ -f $dir/state.json ]] && echo true || echo false)"
}

# cmd_pool [--prune] [--project <p>]... [--compose-dir <dir>]: Docker address-pool capacity as
# one JSON line; --prune removes orphans. --project / --compose-dir (the default directory-name
# project of <dir> and the project its root compose file resolves to) limit orphans to those
# projects.
cmd_pool() {
  local prune=0 projects=() compose_dirs=()
  while (($#)); do
    case $1 in
      --prune) prune=1; shift ;;
      --project) (($# >= 2)) || die "--project needs a value"; projects+=("$2"); shift 2 ;;
      --compose-dir) (($# >= 2)) || die "--compose-dir needs a value"; compose_dirs+=("$2"); shift 2 ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  if ! command -v docker >/dev/null; then
    printf '{"docker":false,"reason":"docker not found"}\n'; return 0
  fi
  python3 - "$prune" "$(positive_or "${SOP_DOCKER_TIMEOUT:-}" 30)" "${SOURCE_WORKTREE:-}" \
    "$(printf '%s\n' "${projects[@]}")" "$(printf '%s\n' "${compose_dirs[@]}")" <<'PY'
import ipaddress, json, os, re, subprocess, sys

prune = sys.argv[1] == "1"
TIMEOUT = float(sys.argv[2])
source = sys.argv[3]
only_projects = [p for p in sys.argv[4].splitlines() if p]
compose_dirs = [d for d in sys.argv[5].splitlines() if d]
LABEL = "com.docker.compose.project"
COMPOSE_FILES = ("compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml")

class Timeout(Exception):
    pass

def docker(*args, cwd=None):
    try:
        return subprocess.run(["docker", *args], capture_output=True, text=True, cwd=cwd,
                              timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        raise Timeout("docker %s timed out after %gs" % (" ".join(args[:2]), TIMEOUT))

def default_pools():
    pools = [("172.%d.0.0/16" % i, 16) for i in range(17, 32)]
    return pools + [("192.168.0.0/16", 20)]

pruned = []

def emit(obj):
    print(json.dumps(obj, separators=(",", ":")))
    sys.exit(0)

def fail(msg):
    emit({"docker": True, "error": msg, "pruned": pruned})

def docker_error(step, r):
    lines = (r.stderr or "").strip().splitlines()
    return "docker %s failed: %s" % (step, lines[0].strip()) if lines else "docker %s failed" % step

def valid_pool(p):
    if not isinstance(p, dict):
        return None
    base = p.get("Base", p.get("base"))
    size = p.get("Size", p.get("size"))
    if not isinstance(base, str) or not isinstance(size, int) or isinstance(size, bool):
        return None
    try:
        net = ipaddress.ip_network(base, strict=False)
    except ValueError:
        return None
    if net.version != 4 or size < net.prefixlen or size > 32:
        return None
    return (base, size)

def load_pools():
    # This one `docker info` call is also the reachability check.
    try:
        r = docker("info", "--format", "{{json .DefaultAddressPools}}")
    except Timeout:
        emit({"docker": False, "reason": "docker daemon not responding"})
    if r.returncode != 0:
        emit({"docker": False, "reason": "docker daemon unreachable"})
    try:
        data = json.loads(r.stdout.strip() or "null")
    except ValueError:
        data = None
    if data is None or data == []:
        return default_pools(), "default"
    pools = []
    for p in data if isinstance(data, list) else []:
        v = valid_pool(p)
        if v:
            pools.append(v)
        else:
            try:
                shown = json.dumps(p)
            except (TypeError, ValueError):
                shown = repr(p)
            print("worktree: ignoring invalid default-address-pools entry: " + shown, file=sys.stderr)
    if not pools:
        fail("no valid default-address-pools entry")
    return pools, "daemon"

def inspect_networks():
    r = docker("network", "ls", "-q")
    if r.returncode != 0:
        fail(docker_error("network ls", r))
    ids = r.stdout.split()
    if not ids:
        return []
    r = docker("network", "inspect", *ids)
    if r.returncode != 0:
        fail(docker_error("network inspect", r))
    try:
        nets = json.loads(r.stdout)
    except ValueError:
        nets = None
    if not isinstance(nets, list) or not all(isinstance(n, dict) for n in nets):
        fail("docker network inspect failed: output is not a JSON list of networks")
    return nets

def subnets(nets):
    out = []
    for n in nets:
        for c in ((n.get("IPAM") or {}).get("Config") or []):
            s = c.get("Subnet") or ""
            if not s or ":" in s:
                continue
            try:
                out.append(ipaddress.ip_network(s, strict=False))
            except ValueError:
                pass
    return out

def capacity(pools, subs):
    total = used = 0
    for base_s, size in pools:
        base = ipaddress.ip_network(base_s, strict=False)
        total += 2 ** (size - base.prefixlen)
        shift = 32 - size
        b0, b1 = int(base.network_address), int(base.broadcast_address)
        spans = []
        for s in subs:
            lo, hi = max(int(s.network_address), b0), min(int(s.broadcast_address), b1)
            if lo <= hi:
                spans.append(((lo - b0) >> shift, (hi - b0) >> shift))
        spans.sort()
        cur_lo = cur_hi = None
        for lo, hi in spans:
            if cur_hi is None or lo > cur_hi + 1:
                if cur_hi is not None:
                    used += cur_hi - cur_lo + 1
                cur_lo, cur_hi = lo, hi
            else:
                cur_hi = max(cur_hi, hi)
        if cur_hi is not None:
            used += cur_hi - cur_lo + 1
    return total, used

def compose_config(d):
    """Resolved config of d's root compose file: {} without one, None when it cannot be read."""
    if not d or not any(os.path.isfile(os.path.join(d, f)) for f in COMPOSE_FILES):
        return {}
    try:
        r = docker("compose", "config", "--format", "json", cwd=d)
    except Timeout:
        return None
    if r.returncode != 0:
        return None
    try:
        cfg = json.loads(r.stdout)
    except ValueError:
        return None
    return cfg if isinstance(cfg, dict) else None

def dir_project(d):
    # Compose's default project name: the directory name, normalized.
    name = re.sub(r"[^a-z0-9_-]", "", os.path.basename(os.path.normpath(d)).lower())
    return name.lstrip("_-")

def per_worktree():
    cfg = compose_config(source)
    if cfg is None:
        return None
    nets = cfg.get("networks") or {}
    if not isinstance(nets, dict):
        return None
    return sum(1 for n in nets.values() if not (isinstance(n, dict) and n.get("external")))

def has_containers(*flt):
    r = docker("ps", "-a", "-q", "--filter", *flt)
    return r.returncode != 0 or bool(r.stdout.strip())

def find_orphans(nets, wanted):
    orphans, project_busy = [], {}
    for n in nets:
        p = (n.get("Labels") or {}).get(LABEL)
        name = n.get("Name")
        if not p or not name or (wanted is not None and p not in wanted):
            continue
        if p not in project_busy:
            project_busy[p] = has_containers("label=%s=%s" % (LABEL, p))
        if project_busy[p] or has_containers("network=" + name):
            continue
        orphans.append(name)
    return sorted(set(orphans))

def main():
    pools, pools_from = load_pools()
    wanted = None
    if only_projects or compose_dirs:
        wanted = set(only_projects)
        for d in compose_dirs:
            wanted.add(dir_project(d))
            name = (compose_config(d) or {}).get("name")
            if isinstance(name, str):
                wanted.add(name)
        wanted.discard("")
    nets = inspect_networks()
    orphans = find_orphans(nets, wanted)
    if prune:
        for name in orphans:
            if docker("network", "rm", name).returncode == 0:
                pruned.append(name)
                print("removed network: " + name, file=sys.stderr)
            else:
                print("worktree: docker network rm failed for '%s'; continuing" % name, file=sys.stderr)
        if pruned:
            nets = inspect_networks()
    total, used = capacity(pools, subnets(nets))
    out = {"docker": True, "pools_from": pools_from, "total": total, "used": used,
           "free": total - used}
    if wanted is None:   # a full report; a limited (reclaim) run skips the compose lookup
        out["per_worktree"] = per_worktree()
    out.update(orphans=orphans, pruned=pruned)
    emit(out)

try:
    main()
except Timeout as e:
    fail(str(e))
except Exception as e:  # never leak a traceback: unreadable docker data is reported as JSON
    fail("unexpected docker data: %s" % e)
PY
}

# Fast-forwards the source worktree's branch to its upstream (origin/<branch> without one).
# Skips (exit 1, nothing changed) on a detached HEAD, tracked changes, no upstream, a failed
# fetch, or local commits the upstream lacks.
cmd_sync() {
  (($# == 0)) || die "sync takes no arguments"
  local src=$SOURCE_WORKTREE branch remote merge_ref upstream from to
  skip() {
    printf '{"synced":false,"worktree":"%s","branch":"%s","reason":"%s"}\n' \
      "$(json_escape "$src")" "$(json_escape "${branch:-}")" "$(json_escape "$1")"
    exit 1
  }
  [[ -n $src ]] || skip "no source worktree"
  branch=$(git -C "$src" symbolic-ref --quiet --short HEAD) || skip "detached HEAD"
  [[ -z $(git -C "$src" status --porcelain --untracked-files=no) ]] || skip "uncommitted changes"
  remote=$(git -C "$src" config "branch.$branch.remote" || echo origin)
  merge_ref=$(git -C "$src" config "branch.$branch.merge" || echo "refs/heads/$branch")
  git -C "$src" remote get-url "$remote" >/dev/null 2>&1 || skip "no '$remote' remote"
  git -C "$src" fetch --quiet "$remote" "${merge_ref#refs/heads/}" >&2 2>&1 ||
    skip "cannot fetch $remote/${merge_ref#refs/heads/}"
  upstream=refs/remotes/$remote/${merge_ref#refs/heads/}
  git -C "$src" rev-parse --verify --quiet "$upstream" >/dev/null || upstream=FETCH_HEAD
  from=$(git -C "$src" rev-parse HEAD)
  git -C "$src" merge-base --is-ancestor HEAD "$upstream" || skip "local commits not on $remote"
  git -C "$src" merge --ff-only --quiet "$upstream" >&2 2>&1 || skip "fast-forward failed"
  to=$(git -C "$src" rev-parse HEAD)
  printf '{"synced":true,"worktree":"%s","branch":"%s","from":"%s","to":"%s","updated":%s}\n' \
    "$(json_escape "$src")" "$(json_escape "$branch")" "$from" "$to" \
    "$([[ $from == "$to" ]] && echo false || echo true)"
}

usage() {
  # Prints the header comment (up to the first non-comment line); with "block" only the
  # `Usage:` block (up to the first bare `#` line after it).
  awk -v mode="${1:-full}" '
    NR == 1 { next }
    !/^#/ { exit }
    { line = $0; sub(/^# ?/, "", line) }
    mode == "block" && !on { if (line ~ /^Usage:/) on = 1; else next }
    mode == "block" && $0 == "#" { exit }
    { print line }' "$0"
}

main() {
  local cmd=${1:-}
  [[ -n $cmd ]] || { usage block >&2; exit 2; }
  shift
  case $cmd in
    -h|--help) usage; exit 0 ;;
  esac
  require_git
  inspect_repo
  case $cmd in
    config) cmd_config ;;
    path)   cmd_path "$@" ;;
    create) cmd_create "$@" ;;
    integrate) cmd_integrate "$@" ;;
    remove) cmd_remove "$@" ;;
    list)   cmd_list ;;
    status) cmd_status "$@" ;;
    provision) cmd_provision "$@" ;;
    rundir) cmd_rundir "$@" ;;
    pool)   cmd_pool "$@" ;;
    sync)   cmd_sync "$@" ;;
    *) die "unknown command: $cmd" ;;
  esac
}

main "$@"
