#!/usr/bin/env bash
# Scope gate: verify every file the Worker touched is covered by the whitelist.
#
# Usage:
#   check_scope.sh <worktree> <whitelist-file> [--base <ref>]   gate (default mode)
#   check_scope.sh --list <dir> <whitelist-file>                 tracked files the whitelist covers
#   check_scope.sh --overlap <dir> <whitelist-file>...           files/patterns shared by 2+ whitelists
#
# Gate: changed set = committed since base  ∪  staged/unstaged vs HEAD  ∪  untracked.
# Renames count as delete + add, so both paths must be allowed.
# Base defaults to the fork point recorded by `worktree.sh create`.
#
# --list / --overlap are read-only spec-time checks against the tracked files of <dir>
# (e.g. source_worktree). --overlap prints OVERLAP for tracked files in 2+ whitelists and
# POSSIBLE for allow patterns of different whitelists that could match the same new file.
#
# Whitelist format (one pattern per line, paths relative to repo root):
#   src/auth/**          # ** spans directories
#   src/auth/*.ts        # *  stays within one directory
#   tests/auth/          # trailing / means the whole directory
#   !src/auth/secrets.ts # leading ! forbids, overriding positive matches
#   # comments and blank lines are ignored
#
# Exit: 0 = all in scope / no overlap, 1 = violations / OVERLAP found (listed on stdout),
#       2 = usage or git error.
set -euo pipefail
# Match bytes, so that the result does not depend on the caller's locale.
export LC_ALL=C

readonly REGEX_SPECIALS='.[]\^$+(){}|'
# One byte-wise UTF-8 character other than "/" (what `?` stands for), and a whole valid UTF-8 name.
readonly CONT=$'[\x80-\xbf]'
readonly ONE_CHAR=$'([^/\x80-\xff]|[\xc2-\xf4]'"$CONT+)"
utf8=$'[\x01-\x7f]|[\xc2-\xdf]'"$CONT"
utf8+=$'|\xe0[\xa0-\xbf]'"$CONT"$'|[\xe1-\xec\xee\xef]'"$CONT$CONT"$'|\xed[\x80-\x9f]'"$CONT"
utf8+=$'|\xf0[\x90-\xbf]'"$CONT$CONT"$'|[\xf1-\xf3]'"$CONT$CONT$CONT"$'|\xf4[\x80-\x8f]'"$CONT$CONT"
readonly UTF8_NAME="^($utf8)*\$"
# Only a name with such a byte can be invalid UTF-8, so ASCII names skip the regex above.
readonly HIGH_BYTE=$'[\x80-\xff]'
# What load_whitelist trims: ASCII whitespace, then as UTF-8 bytes U+0085, 00A0, 1680,
# 2000-200A, 2028, 2029, 202F, 205F, 3000 and FEFF (under LC_ALL=C [[:space:]] is ASCII only).
readonly BLANKS=(
  ' ' $'\t' $'\n' $'\v' $'\f' $'\r'
  $'\xc2\x85' $'\xc2\xa0' $'\xe1\x9a\x80'
  $'\xe2\x80\x80' $'\xe2\x80\x81' $'\xe2\x80\x82' $'\xe2\x80\x83' $'\xe2\x80\x84' $'\xe2\x80\x85'
  $'\xe2\x80\x86' $'\xe2\x80\x87' $'\xe2\x80\x88' $'\xe2\x80\x89' $'\xe2\x80\x8a'
  $'\xe2\x80\xa8' $'\xe2\x80\xa9' $'\xe2\x80\xaf' $'\xe2\x81\x9f' $'\xe3\x80\x80' $'\xef\xbb\xbf'
)

die() { printf 'check_scope: %s\n' "$*" >&2; exit 2; }
usage() { sed -n '2,25p' "$0" >&2; exit 2; }

# Glob -> anchored ERE. `**/` = zero or more dirs, `**` = anything, `*` / `?` stay in one segment.
glob_to_regex() {
  local glob=$1 out="" i c next
  [[ $glob == */ ]] && glob+="**"
  for ((i = 0; i < ${#glob}; i++)); do
    c=${glob:i:1} next=${glob:i+1:1}
    if [[ $c == "*" && $next == "*" ]]; then
      if [[ ${glob:i+2:1} == "/" ]]; then out+="(.*/)?"; ((i += 2)); else out+=".*"; ((i += 1)); fi
    elif [[ $c == "*" ]]; then out+="[^/]*"
    elif [[ $c == "?" ]]; then out+=$ONE_CHAR
    elif [[ $REGEX_SPECIALS == *"$c"* ]]; then out+="\\$c"
    else out+=$c
    fi
  done
  printf '^%s$' "$out"
}

# Sets trimmed: <string> without the BLANKS at either end.
trim() {
  local blank before
  trimmed=$1
  while :; do
    before=$trimmed
    for blank in "${BLANKS[@]}"; do trimmed=${trimmed#"$blank"}; trimmed=${trimmed%"$blank"}; done
    [[ $trimmed == "$before" ]] && return
  done
}

# load_whitelist <file>: sets allow/deny (regexes) and allow_globs (raw allow patterns).
load_whitelist() {
  local line trimmed
  [[ -r $1 ]] || die "whitelist not readable: $1"
  allow=() deny=() allow_globs=()
  while IFS= read -r line || [[ -n $line ]]; do
    trim "${line%%#*}"; line=$trimmed
    [[ -z $line ]] && continue
    if [[ $line == !* ]]; then
      trim "${line#!}"
      deny+=("$(glob_to_regex "$trimmed")")
    else
      allow+=("$(glob_to_regex "$line")"); allow_globs+=("$line")
    fi
  done <"$1"
  ((${#allow[@]})) || die "whitelist has no allow patterns: $1"
}

# Is <path> valid UTF-8? A name that is not is never in scope.
valid_name() { [[ ! $1 =~ $HIGH_BYTE || $1 =~ $UTF8_NAME ]]; }

# Is <path> allowed and not denied? The caller has checked valid_name.
matches() {
  local re ok=1
  for re in "${allow[@]}"; do [[ $1 =~ $re ]] && { ok=0; break; }; done
  for re in ${deny[@]+"${deny[@]}"}; do [[ $1 =~ $re ]] && { ok=1; break; }; done
  return "$ok"
}

in_scope() { valid_name "$1" && matches "$1"; }

# Sets printable: <path> as is, or shell-quoted if it has control characters (one line per file).
to_printable() {
  if [[ $1 == *[[:cntrl:]]* ]]; then printf -v printable '%q' "$1"; else printable=$1; fi
}

# read_tracked <dir>: sets tracked.
read_tracked() {
  mapfile -d "" -t tracked < <(git -C "$1" ls-files -z)
  wait "$!" || die "git ls-files failed in: $1"
}

# Could two allow patterns match the same path? Literal paths are tested against the other
# pattern; two wildcard patterns overlap when one literal prefix extends the other.
may_overlap() {
  local a=$1 b=$2 pa pb
  pa=${a%%[*?]*} pb=${b%%[*?]*}
  if [[ $pa == "$a" && $a != */ ]]; then [[ $a =~ $(glob_to_regex "$b") ]]; return; fi
  if [[ $pb == "$b" && $b != */ ]]; then [[ $b =~ $(glob_to_regex "$a") ]]; return; fi
  [[ $pa == "$pb"* || $pb == "$pa"* ]]
}

require_worktree() {
  [[ -d $1 ]] || die "directory not found: $1"
  git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git work tree: $1"
}

list_mode() {
  (($# == 2)) || usage
  require_worktree "$1"
  load_whitelist "$2"
  local n=0 file printable
  local -a tracked=()
  read_tracked "$1"
  for file in "${tracked[@]}"; do
    in_scope "$file" || continue
    to_printable "$file"; printf '%s\n' "$printable"; ((n += 1))
  done
  printf '%d tracked file(s) in scope\n' "$n" >&2
}

overlap_mode() {
  (($# >= 2)) || usage
  local dir=$1; shift
  require_worktree "$dir"
  local -A owners=() count=()
  local -a globs=() globs_wl=() tracked=() valid=()
  local wl file printable g i j overlaps=0 possible=0
  read_tracked "$dir"
  # Once per file, not once per file and whitelist.
  for file in "${tracked[@]}"; do
    if valid_name "$file"; then valid+=("$file"); fi
  done
  for wl in "$@"; do
    load_whitelist "$wl"
    for file in ${valid[@]+"${valid[@]}"}; do
      matches "$file" || continue
      owners[$file]+="${owners[$file]:+, }$wl"; count[$file]=$((${count[$file]:-0} + 1))
    done
    for g in "${allow_globs[@]}"; do globs+=("$g"); globs_wl+=("$wl"); done
  done
  local -a shared=()
  for file in "${!count[@]}"; do
    if [[ ${count[$file]} -gt 1 ]]; then
      to_printable "$file"; shared+=("OVERLAP   $printable  (${owners[$file]})")
    fi
  done
  overlaps=${#shared[@]}
  ((overlaps == 0)) || printf '%s\n' "${shared[@]}" | LC_ALL=C sort
  for ((i = 0; i < ${#globs[@]}; i++)); do
    for ((j = i + 1; j < ${#globs[@]}; j++)); do
      [[ ${globs_wl[i]} == "${globs_wl[j]}" ]] && continue
      if may_overlap "${globs[i]}" "${globs[j]}"; then
        printf 'POSSIBLE  %s (%s) ~ %s (%s)\n' "${globs[i]}" "${globs_wl[i]}" "${globs[j]}" "${globs_wl[j]}"
        ((possible += 1))
      fi
    done
  done
  printf '\n%d tracked file(s) in 2+ whitelists, %d possible pattern overlap(s)\n' "$overlaps" "$possible"
  ((overlaps == 0))
}

(($# >= 1)) || usage
case $1 in
  --list) shift; list_mode "$@"; exit ;;
  --overlap) shift; overlap_mode "$@"; exit ;;
esac

(($# >= 2)) || usage
worktree=$1 whitelist=$2; shift 2
base=""
while (($#)); do
  case $1 in
    --base) [[ $# -ge 2 ]] || die "--base needs a value"; base=$2; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ -d $worktree ]] || die "worktree not found: $worktree"
[[ -r $whitelist ]] || die "whitelist not readable: $whitelist"
git -C "$worktree" rev-parse --git-dir >/dev/null 2>&1 || die "not a git worktree: $worktree"

if [[ -z $base ]]; then
  base_file="$(git -C "$worktree" rev-parse --absolute-git-dir)/sop-base"
  [[ -r $base_file ]] || die "no recorded base; pass --base <ref>"
  base=$(<"$base_file")
fi
git -C "$worktree" rev-parse --verify --quiet "$base^{commit}" >/dev/null || die "base '$base' not found"

load_whitelist "$whitelist"

mapfile -d "" -t changed < <(
  {
    git -C "$worktree" diff --name-only --no-renames -z "$base" HEAD -- &&
      git -C "$worktree" diff --name-only --no-renames -z HEAD -- &&
      git -C "$worktree" ls-files -z --others --exclude-standard
  } | LC_ALL=C sort -zu
)
wait "$!" || die "git failed to list changes in: $worktree"

violations=0
for file in "${changed[@]}"; do
  to_printable "$file"
  if in_scope "$file"; then printf 'IN-SCOPE   %s\n' "$printable"; else printf 'VIOLATION  %s\n' "$printable"; ((violations += 1)); fi
done

printf '\n%d changed file(s), %d violation(s) (base %s)\n' "${#changed[@]}" "$violations" "${base:0:12}"
((violations == 0))
