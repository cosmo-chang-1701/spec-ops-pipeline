#!/usr/bin/env bash
# Tests for check_scope.sh (gate, --list, --overlap).  Run: bash tests/check_scope_test.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
C=$SCRIPTS/check_scope.sh

repo=$(make_repo scope)
mkdir -p "$repo/src/pay/vendor" "$repo/src/auth" "$repo/tests/pay"
for f in src/pay/charge.py src/pay/vendor/lib.py src/auth/token.py tests/pay/test_charge.py src/shared.py; do
  echo x >"$repo/$f"
done
git -C "$repo" add -A && git -C "$repo" commit -qm files
printf 'src/pay/**\ntests/pay/\n!src/pay/vendor/**\n# comment\n\n' >"$WORK/pay.wl"
printf 'src/auth/*.py\nsrc/shared.py\n' >"$WORK/auth.wl"
printf 'src/**\n' >"$WORK/src.wl"
printf 'tests/auth/**\n' >"$WORK/new.wl"
rc() { "$@" >/dev/null 2>&1; echo $?; }

section "gate"
base=$(git -C "$repo" rev-parse HEAD)
check_eq "no changes: exit 0" "$(rc bash "$C" "$repo" "$WORK/pay.wl" --base "$base")" 0
echo y >>"$repo/src/pay/charge.py"; echo n >"$repo/tests/pay/test_new.py"
check_eq "whitelisted edit + untracked file: exit 0" "$(rc bash "$C" "$repo" "$WORK/pay.wl" --base "$base")" 0
echo y >>"$repo/src/pay/vendor/lib.py"
out=$(bash "$C" "$repo" "$WORK/pay.wl" --base "$base"); r=$?
check_eq "denied path: exit 1" "$r" 1
check "denied path reported" grep -q '^VIOLATION  src/pay/vendor/lib.py$' <<<"$out"
git -C "$repo" checkout -q -- src/pay/vendor/lib.py
echo y >>"$repo/src/shared.py"
check_eq "path outside whitelist: exit 1" "$(rc bash "$C" "$repo" "$WORK/pay.wl" --base "$base")" 1
git -C "$repo" checkout -q -- . && rm "$repo/tests/pay/test_new.py"
check_eq "missing base without record: exit 2" "$(rc bash "$C" "$repo" "$WORK/pay.wl")" 2

section "--list"
out=$(bash "$C" --list "$repo" "$WORK/pay.wl" 2>"$WORK/err"); r=$?
check_eq "exit 0" "$r" 0
check_eq "tracked files in scope, deny applied" "$out" $'src/pay/charge.py\ntests/pay/test_charge.py'
check "count on stderr" grep -q '^2 tracked file(s) in scope$' "$WORK/err"
check_eq "no matches is not an error" "$(rc bash "$C" --list "$repo" "$WORK/new.wl")" 0
printf '!src/**\n' >"$WORK/deny-only.wl"
check_eq "deny-only whitelist: exit 2" "$(rc bash "$C" --list "$repo" "$WORK/deny-only.wl")" 2
check_eq "not a work tree: exit 2" "$(rc bash "$C" --list "$WORK" "$WORK/pay.wl")" 2

section "--overlap"
check_eq "disjoint whitelists: exit 0" "$(rc bash "$C" --overlap "$repo" "$WORK/pay.wl" "$WORK/auth.wl")" 0
out=$(bash "$C" --overlap "$repo" "$WORK/pay.wl" "$WORK/auth.wl")
check "disjoint whitelists: no POSSIBLE" bash -c '! grep -q POSSIBLE <<<"$1"' _ "$out"
out=$(bash "$C" --overlap "$repo" "$WORK/pay.wl" "$WORK/auth.wl" "$WORK/src.wl"); r=$?
check_eq "shared tracked files: exit 1" "$r" 1
check "OVERLAP names both whitelists" grep -qF "OVERLAP   src/pay/charge.py  ($WORK/pay.wl, $WORK/src.wl)" <<<"$out"
check "denied file is not an overlap" bash -c '! grep -q "OVERLAP   src/pay/vendor" <<<"$1"' _ "$out"
check "literal path vs wildcard: POSSIBLE" grep -qF "POSSIBLE  src/shared.py ($WORK/auth.wl) ~ src/** ($WORK/src.wl)" <<<"$out"
printf 'tests/au*\n' >"$WORK/prefix.wl"
out=$(bash "$C" --overlap "$repo" "$WORK/new.wl" "$WORK/prefix.wl"); r=$?
check_eq "only untracked-file overlap: exit 0" "$r" 0
check "shared literal prefix: POSSIBLE" grep -qF "POSSIBLE  tests/auth/** ($WORK/new.wl) ~ tests/au* ($WORK/prefix.wl)" <<<"$out"
check_eq "no whitelist: exit 2" "$(rc bash "$C" --overlap "$repo")" 2
check_eq "unreadable whitelist: exit 2" "$(rc bash "$C" --overlap "$repo" "$WORK/missing.wl")" 2

# new_repo <name>: clean clone with one more commit holding src/old.py; sets r and base.
new_repo() {
  r=$(make_repo "$1")
  mkdir -p "$r/src" && echo x >"$r/src/old.py"
  git -C "$r" add -A && git -C "$r" commit -qm src
  base=$(git -C "$r" rev-parse HEAD)
}
commit_all() { git -C "$r" add -A && git -C "$r" commit -qm c; }
gate() { out=$(bash "$C" "$r" "$1" --base "$base" 2>"$WORK/err"); status=$?; }
has_line() { check "$1" grep -qxF -- "$2" <<<"$out"; }
printf '**\n!secret/**\n' >"$WORK/nosecret.wl"
printf 'src/**\n' >"$WORK/only-src.wl"

section "non-ASCII paths"
new_repo utf8
mkdir "$r/secret" && echo x >"$r/secret/密.txt" && echo x >"$r/src/設定.py"
for state in untracked committed; do
  [[ $state == committed ]] && commit_all
  gate "$WORK/nosecret.wl"
  check_eq "$state denied: exit 1" "$status" 1
  has_line "$state denied path reported" "VIOLATION  secret/密.txt"
  has_line "$state allowed path reported" "IN-SCOPE   src/設定.py"
done
check_eq "--list: raw path, deny applied" \
  "$(bash "$C" --list "$r" "$WORK/only-src.wl" 2>/dev/null)" $'src/old.py\nsrc/設定.py'
out=$(bash "$C" --list "$r" "$WORK/nosecret.wl" 2>/dev/null)
check "--list: denied path absent" bash -c '! grep -q "^secret/" <<<"$1"' _ "$out"
out=$(bash "$C" --overlap "$r" "$WORK/only-src.wl" "$WORK/nosecret.wl")
has_line "--overlap: raw path" "OVERLAP   src/設定.py  ($WORK/only-src.wl, $WORK/nosecret.wl)"
printf 'src/??.py\n' >"$WORK/q.wl"
for loc in C C.UTF-8; do
  check_eq "? is one character (caller locale $loc)" \
    "$(LC_ALL=$loc bash "$C" --list "$r" "$WORK/q.wl" 2>/dev/null)" 'src/設定.py'
done

section "Unicode whitespace in the whitelist"
new_repo blanks
mkdir "$r/secret" && echo x >"$r/secret/k" && echo x >"$r/src/new.py"
ideo=$'\xe3\x80\x80' nbsp=$'\xc2\xa0' bom=$'\xef\xbb\xbf'
# blanks <name> <whitelist text>: src/new.py stays allowed, secret/k stays denied.
blanks() {
  printf '%s' "$2" >"$WORK/blank.wl"
  gate "$WORK/blank.wl"
  check_eq "$1: exit 1" "$status" 1
  has_line "$1: allow applies" "IN-SCOPE   src/new.py"
  has_line "$1: deny applies" "VIOLATION  secret/k"
}
blanks "trailing U+3000" "src/**$ideo"$'\n'"secret/**$ideo"$'\n'"!secret/**$ideo"$'\n'
blanks "leading BOM on an allow line" "${bom}src/**"$'\n'"secret/**"$'\n'"!secret/**"$'\n'
blanks "leading BOM on a deny line" "$bom!secret/**"$'\n'"**"$'\n'
blanks "space after !" $'**\n! secret/**\n'
blanks "mixed blanks around !" "**"$'\n'" $nbsp!$ideo $nbsp secret/**$nbsp$ideo # why"$'\r\n'
codes=(0085 00a0 1680 2000 2001 2002 2003 2004 2005 2006 2007 2008 2009 200a 2028 2029 202f 205f 3000 feff)
for code in "${codes[@]}"; do
  blank=$(python3 -c 'import sys; sys.stdout.buffer.write(chr(int(sys.argv[1], 16)).encode())' "$code")
  printf '**\n%s!%ssecret/**%s\n' "$blank" "$blank" "$blank" >"$WORK/blank.wl"
  gate "$WORK/blank.wl"
  has_line "U+$code trimmed" "VIOLATION  secret/k"
done
echo x >"$r/src/a${ideo}b"
printf 'src/a%sb\n' "$ideo" >"$WORK/inner.wl"
gate "$WORK/inner.wl"
has_line "whitespace inside a pattern stays" "IN-SCOPE   src/a${ideo}b"

section "patterns that could never match"
new_repo refused
mkdir "$r/secret" && echo x >"$r/secret/k"
# refused <name> <whitelist text> [line number]: exit 2, naming the file and line.
refused() {
  printf '%s' "$2" >"$WORK/bad.wl"
  gate "$WORK/bad.wl"
  check_eq "$1: exit 2" "$status" 2
  check "$1: file and line named" grep -qF "$WORK/bad.wl:${3:-2}: " "$WORK/err"
}
# utf8_char <hex code point>
utf8_char() { python3 -c 'import sys; sys.stdout.buffer.write(chr(int(sys.argv[1], 16)).encode())' "$1"; }
for code in 0001 0008 000e 001f 007f 00ad 061c 180e 200b 200c 200d 200e 200f 202a 202b 202c 202d 202e \
  2060 2061 2062 2063 2064 2066 2067 2068 2069 206a 206b 206c 206d 206e 206f 3164; do
  refused "U+$code ending a deny line" $'**\n!secret/**'"$(utf8_char "$code")"$'\n'
done
zwsp=$(utf8_char 200b) zwj=$(utf8_char 200d) feff=$(utf8_char feff) shy=$(utf8_char 00ad)
refused "U+200B on an allow line" $'src/**\nsecret/**'"$zwsp"$'\n'
refused "U+200B mid-pattern" $'**\n!sec'"$zwsp"$'ret/**\n'
refused "U+00AD mid-pattern" $'**\n!sec'"$shy"$'ret/**\n'
refused "U+FEFF mid-pattern" $'**\n!sec'"$feff"$'ret/**\n'
refused "U+200D starting a pattern" $'**\n!'"$zwj"$'secret/**\n'
refused "lone byte a0" $'**\n!secret/**\xa0\n'
refused "empty after !" $'**\n!\n'
refused "only a comment after !" $'**\n! # secret/**\n'
refused "leading slash, deny" $'**\n!/secret/**\n'
refused "leading slash, allow" $'src/**\n/secret/**\n'
refused "leading ./" $'**\n!./secret/**\n'
refused ". component" $'**\n!secret/./k\n'
refused ".. component" $'**\n!src/../secret/**\n'
refused "trailing /.." $'**\nsrc/..\n'
refused "# inside a deny pattern" $'**\n!secret/#k\n'
refused "# right after a deny pattern" $'**\n!secret/**#why\n'
refused "line number counts comments and blanks" $'# a\n\n**\n!/secret\n' 4
for mode in --list --overlap; do
  check_eq "$mode refuses it too" "$(rc bash "$C" "$mode" "$r" "$WORK/bad.wl")" 2
done
printf '# %s %s \xa0 /x ../y #z\n** # %s#\n!secret/** # %s\n' "$zwsp" "$shy" "$zwsp" "$feff$zwsp" >"$WORK/comment.wl"
gate "$WORK/comment.wl"
check_eq "anything in a comment: exit 1" "$status" 1
has_line "anything in a comment: deny applies" "VIOLATION  secret/k"
mkdir "$r/src/..x" && echo x >"$r/src/a${zwj}b" && echo x >"$r/src/..x/.h"
printf 'src/a%sb\nsrc/..x/.h\nsecret/k#note\n' "$zwj" >"$WORK/inner-ok.wl"
gate "$WORK/inner-ok.wl"
check_eq "accepted patterns: exit 0" "$status" 0
has_line "U+200D inside a name accepted" "IN-SCOPE   src/a${zwj}b"
has_line "dots inside a name accepted" "IN-SCOPE   src/..x/.h"
has_line "# on an allow line still starts a comment" "IN-SCOPE   secret/k"

section "worktree root"
new_repo root
echo x >"$r/outside.txt"
ln -s "$r" "$WORK/root-link"
# at <mode> <dir>: sets status and err.
at() {
  case $1 in
    gate) bash "$C" "$2" "$WORK/only-src.wl" --base "$base" >/dev/null 2>"$WORK/err" ;;
    *) bash "$C" "$1" "$2" "$WORK/only-src.wl" >/dev/null 2>"$WORK/err" ;;
  esac
  status=$?
}
for mode in gate --list --overlap; do
  at "$mode" "$r/src"
  check_eq "$mode, subdirectory: exit 2" "$status" 2
  check "$mode, subdirectory: root named" grep -qF "not the worktree root: $r/src (use $(git -C "$r" rev-parse --show-toplevel))" "$WORK/err"
  at "$mode" "$r/.git"
  check_eq "$mode, inside .git: exit 2" "$status" 2
done
at gate "$WORK/root-link"
check_eq "gate, symlink to the root: judged" "$status" 1
for mode in --list --overlap; do
  at "$mode" "$WORK/root-link"
  check_eq "$mode, symlink to the root: exit 0" "$status" 0
done

section "root file named HEAD"
new_repo headfile
echo x >"$r/HEAD"
printf 'HEAD\n' >"$WORK/head.wl"
for state in untracked committed modified; do
  [[ $state == committed ]] && commit_all
  [[ $state == modified ]] && echo y >>"$r/HEAD"
  gate "$WORK/head.wl"
  check_eq "$state: exit 0" "$status" 0
  has_line "$state: reported" "IN-SCOPE   HEAD"
done

section "many ASCII names"
new_repo many
(cd "$r/src" && seq -f 'f%g.py' 3000 | xargs touch)
git -C "$r" add -A
SECONDS=0
out=$(timeout 60 bash "$C" --list "$r" "$WORK/only-src.wl" 2>/dev/null); status=$?
check_eq "--list over 3000 files: exit 0" "$status" 0
check_eq "all listed" "$(wc -l <<<"$out" | tr -d ' ')" 3001
check "within 30s" test "$SECONDS" -lt 30

section "non-UTF-8 names"
new_repo bytes
mkdir "$r/secret" && echo x >"$r/secret/"$'\x80' && echo x >"$r/"$'\xff'
printf '**\n!secret/?\n' >"$WORK/q-deny.wl"
for wl in nosecret q-deny; do
  gate "$WORK/$wl.wl"
  check_eq "$wl: never passes" "$status" 1
  check "$wl: nothing in scope" bash -c '! grep -q "^IN-SCOPE" <<<"$1"' _ "$out"
done
git -C "$r" add -A
out=$(bash "$C" --overlap "$r" "$WORK/nosecret.wl" "$WORK/q-deny.wl")
check "--overlap: non-UTF-8 name never shared" \
  bash -c '! LC_ALL=C grep -aqF -- "$1" <<<"$2"' _ $'\xff' "$out"

section "committed changes, clean worktree"
new_repo committed
echo y >>"$r/src/old.py" && commit_all
gate "$WORK/only-src.wl"
check_eq "in scope: exit 0" "$status" 0
has_line "in-scope path reported" "IN-SCOPE   src/old.py"
echo y >"$r/out.txt" && commit_all
gate "$WORK/only-src.wl"
check_eq "out of scope: exit 1" "$status" 1
has_line "out-of-scope path reported" "VIOLATION  out.txt"
new_repo rename
git -C "$r" mv src/old.py moved.py && commit_all
gate "$WORK/only-src.wl"
check_eq "rename out of the whitelist: exit 1" "$status" 1
has_line "outside path of the rename reported" "VIOLATION  moved.py"

section "control characters"
new_repo newline
echo x >"$r/src/a"$'\n'"b"
gate "$WORK/only-src.wl"
check_eq "newline name: exit 0" "$status" 0
has_line "newline name on one line" "IN-SCOPE   \$'src/a\\nb'"
check "newline name counts once" grep -q '^1 changed file(s), 0 violation(s)' <<<"$out"

section "git failures"
new_repo gitfail
mkdir "$WORK/shim"
cat >"$WORK/shim/git" <<SHIM
#!/usr/bin/env bash
[[ "\$*" == \$FAIL_ON ]] && exit 128
exec "$REAL_GIT" "\$@"
SHIM
chmod +x "$WORK/shim/git"
# failing <name> <pattern of the git arguments> <check_scope args>...
failing() {
  local name=$1 pattern=$2; shift 2
  out=$(FAIL_ON=$pattern PATH="$WORK/shim:$PATH" bash "$C" "$@" 2>/dev/null); status=$?
  check_eq "$name: exit 2" "$status" 2
  check_eq "$name: no result lines" "$out" ""
}
failing "gate, committed diff" "*diff*-z $base HEAD --" "$r" "$WORK/only-src.wl" --base "$base"
failing "gate, diff vs HEAD" "*diff*-z HEAD --" "$r" "$WORK/only-src.wl" --base "$base"
failing "gate, untracked listing" "*ls-files*" "$r" "$WORK/only-src.wl" --base "$base"
failing "--list, ls-files" "*ls-files*" --list "$r" "$WORK/only-src.wl"
failing "--overlap, ls-files" "*ls-files*" --overlap "$r" "$WORK/only-src.wl" "$WORK/nosecret.wl"

finish
