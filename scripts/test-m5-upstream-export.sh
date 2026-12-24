#!/bin/bash
# Test m5-upstream-export.sh with one planted mistake for each of its checks, on throw-away commits.
#
#   test-m5-upstream-export.sh LINUX COMMIT    a kernel tree with devicetree bindings and Rust, and a commit to start from
#
# Each case has to end as expected and with the words that name its own mistake. Takes about a minute per case.
set -euo pipefail
script=$(cd "$(dirname "$0")" && pwd)/m5-upstream-export.sh tree=$1 start=$(git -C "$1" rev-parse "$2")
work=$(mktemp -d) failed=0
git -C "$tree" worktree add -q --detach "$work/linux" "$start"
trap 'git -C "$tree" worktree remove --force "$work/linux"; rm -rf "$work"' EXIT
cd "$work/linux"
git config --local --get user.email >/dev/null || export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.org GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.org
c_file=lib/string.c clean_rs= dirty_rs= binding=

save() { # subject [no sign-off]
	git add -A
	{ printf '%s\n\nA change for the test of the export script. It is never sent\nanywhere.\n' "$1"; [ $# = 2 ] || printf '\nSigned-off-by: Test <test@example.org>\n'; } |
		git commit -q --author='Test <test@example.org>' -F -
}
comment() { printf '\n/* A line for the test of the export script. */\n' >>"$c_file"; }
places() { rustfmt --check --edition 2021 <"$1" 2>/dev/null | grep -c '^Diff in' || true; }
expect() { # name, exit code, words in the output, base
	local out code=0
	rm -rf "$work/out"
	out=$("$script" series "$tree" "${4:-$start}" "$(git rev-parse HEAD)" "$work/out" 2>&1) || code=$?
	[ ! -e "$work/out/bindings.log" ] || out+=$'\n'$(cat "$work/out/bindings.log")
	if [ "$code" = "$2" ] && grep -E "$3" <<<"$out" >/dev/null; then
		echo "ok    $1: exit $code, $(grep -m1 -oE "$3" <<<"$out" | sed "s#$work/##g" | cut -c1-120)"
	else
		echo "FAIL  $1: exit $code instead of $2, or not said: $3"; sed 's/^/      /' <<<"$out" | tail -12; failed=1
	fi
	git checkout -q --detach "$start"
}

while read -r f; do
	n=$(places "$f")
	if [ "$n" = 0 ]; then clean_rs=${clean_rs:-$f}; elif rustfmt --check --edition 2021 <"$f" >/dev/null 2>&1; then dirty_rs=${dirty_rs:-$f}; fi
	[ -z "$clean_rs" ] || [ -z "$dirty_rs" ] || break
done < <(git ls-files 'drivers/gpu/drm/*.rs')
binding=$(git grep -l '^additionalProperties: false' -- 'Documentation/devicetree/bindings/iommu/*.yaml' | sed -n 1p)
echo "Rust file without places: $clean_rs; with $(places "$dirty_rs"): $dirty_rs; binding: $binding"

comment; save 'lib: string: add a comment'
expect 'nothing wrong' 0 'same tree'
printf '\n// a change that rustfmt likes\n' >>"$dirty_rs"; save 'rust: add a comment to a file that is not clean'
expect 'a good change in a Rust file that is not clean' 0 'same tree'

printf '\nstatic int planted( int a ){ return a ; }\n' >>"$c_file"; save 'lib: string: a planted mistake'
expect 'checkpatch' 1 '[1-9][0-9]* errors'
comment; save 'lib: string: add a comment' unsigned
expect 'no Signed-off-by' 1 '1 errors, .* 0$'
printf '\nfn planted( ){let a=1;let _=a;}\n' >>"$clean_rs"; save 'rust: a planted mistake'
expect 'rustfmt, clean file' 1 'WRONG: rustfmt would change .* in [1-9][0-9]* places, before the branch in 0'
printf '\nfn planted( ){let a=1;let _=a;}\n' >>"$dirty_rs"; save 'rust: a planted mistake'
expect 'rustfmt, file that was not clean' 1 'WRONG: rustfmt would change .* in [0-9]+ places, before the branch in [1-9]'
printf '\nfn planted( {\n' >>"$clean_rs"; save 'rust: a planted mistake'
expect 'Rust that does not parse' 1 'WRONG: rustfmt would change .* in unreadable places'
printf 'What:\t\t/sys/planted\nDate:\t\tJanuary 2027\nContact:\tnobody\nDescription:\n\t\tNothing.\n' >Documentation/ABI/testing/sysfs-planted; save 'Documentation: ABI: a planted file'
expect 'new file without a maintainer' 1 'WRONG: MAINTAINERS has nobody for .*sysfs-planted'
sed -i '0,/^additionalProperties: false/s//additionalPropertys: false/' "$binding"; save 'dt-bindings: iommu: a planted mistake'
expect 'devicetree binding' 1 "additionalPropertys' is not one of|'additionalPropertys' (does|is|was)[^,]*"
comment; save 'lib: string: add a comment'; one=$(git rev-parse HEAD)
git checkout -q --detach "$start"; printf '\n' >>README; save 'README: add a line'
git merge -q --no-commit "$one" >/dev/null 2>&1; printf '\n/* Only in the merge. */\n' >>"$c_file"; save 'Merge with a change of its own'
expect 'a merge that changes something itself' 1 'WRONG: applied to the base again.*'
printf '#!/usr/bin/perl\n' >scripts/get_maintainer.pl; save 'scripts: get_maintainer: say nothing'; broken=$(git rev-parse HEAD)
comment; save 'lib: string: add a comment'
expect 'no recipients' 1 'WRONG: no recipients found' "$broken"
[ $failed = 0 ] && echo "all cases as expected"
exit $failed
