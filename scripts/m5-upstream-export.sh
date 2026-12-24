#!/bin/bash
# Turn a branch into a patch series that is ready to send, and an audit into a table.
#
#   m5-upstream-export.sh series LINUX BASE BRANCH OUT   check and export BASE..BRANCH of the tree LINUX
#   m5-upstream-export.sh matrix AUDIT.tsv               print the hardware table of tools/m5-audit.sh
#
# `series` writes OUT/*.patch, OUT/by-subsystem/, OUT/checks.tsv and OUT/recipients.txt. It fails if
# checkpatch, rustfmt or a binding check complains, a commit has no Signed-off-by, a new file has no maintainer, or the
# patches don't give the tree of BRANCH when they are applied to BASE again.
set -euo pipefail

# In how many places rustfmt would change the source on stdin. With stdin it ends with 0 even then, so count what it says.
rust_places() {
	local out
	out=$(rustfmt --check --edition 2021 2>&1) || { echo unreadable; return; }
	grep -c '^Diff in' <<<"$out" || true
}

series() {
	local tree=$1 base branch=$3 out bad=0 commit patch sub result work copy file bindings before after
	base=$(git -C "$tree" merge-base "$2" "$branch")
	[ -n "$(git -C "$tree" rev-list "$base..$branch")" ] || { echo "nothing to export: $2 already contains $branch"; exit 2; }
	mkdir -p "$4"
	out=$(cd "$4" && pwd)
	[ -z "$(ls -A "$out")" ] || { echo "$out is not empty" >&2; exit 2; }
	# git can't name a base commit if the branch has merged its base meanwhile.
	git -C "$tree" format-patch -q --base="$base" -o "$out" "$base..$branch" 2>/dev/null ||
		git -C "$tree" format-patch -q --no-base -o "$out" "$base..$branch"

	# A full copy of BASE: the checkers come from there, and the patches have to apply to it.
	work=$(mktemp -d)
	copy=$work/linux
	git -C "$tree" worktree add -q --detach "$copy" "$base"
	trap 'git -C "$tree" worktree remove --force "$copy"; rm -rf "$work"' RETURN

	printf 'patch\tsubsystem\tcheckpatch\tsigned off\n' >"$out/checks.tsv"
	for patch in "$out"/*.patch; do
		commit=$(sed -n '1s/^From \([0-9a-f]*\) .*/\1/p' "$patch")
		sub=$(git -C "$tree" show --numstat --format= "$commit" | sort -rn | head -1 | cut -f3 | xargs dirname | cut -d/ -f1-3)
		if result=$(cd "$copy" && ./scripts/checkpatch.pl --strict --terse --ignore FILE_PATH_CHANGES "$patch" 2>&1); then
			result=clean	# says nothing more in this case
		else
			result=$(grep -oE '[0-9]+ errors, .*' <<<"$result" | tail -1)
			result=${result:-checkpatch did not run}
			bad=1
		fi
		grep -q '^Signed-off-by: ' "$patch" || bad=1
		printf '%s\t%s\t%s\t%s\n' "$(basename "$patch")" "$sub" "$result" "$(grep -c '^Signed-off-by: ' "$patch")" >>"$out/checks.tsv"
		mkdir -p "$out/by-subsystem/${sub//\//-}"
		cp "$patch" "$out/by-subsystem/${sub//\//-}/"
	done
	(cd "$copy" && ./scripts/get_maintainer.pl --no-rolestats "$out"/*.patch) >"$out/recipients.txt" || bad=1
	[ -s "$out/recipients.txt" ] || { echo "WRONG: no recipients found"; bad=1; }

	# Rust: some files aren't clean in BASE, but the branch must not add to it.
	while read -r file; do
		before=0
		[ ! -e "$copy/$file" ] || before=$(rust_places <"$copy/$file")
		after=$(git -C "$tree" show "$branch:$file" | rust_places)
		if [ "$after" = unreadable ] || [ "$before" = unreadable ] || [ "$after" -gt "$before" ]; then
			echo "WRONG: rustfmt would change $file in $after places, before the branch in $before"
			bad=1
		fi
	done < <(git -C "$tree" diff --name-only --diff-filter=d "$base" "$branch" -- '*.rs')
	git -C "$copy" -c user.name=x -c user.email=x@invalid am -q "$out"/*.patch 2>/dev/null || true
	if [ "$(git -C "$copy" rev-parse 'HEAD^{tree}')" = "$(git -C "$tree" rev-parse "$branch^{tree}")" ]; then
		echo "applied to the base again, the patches give the same tree"
	else
		echo "WRONG: applied to the base again, the patches do not give the tree of $branch"
		bad=1
	fi
	# checkpatch only asks whether MAINTAINERS covers a new file. Look it up instead.
	while read -r file; do
		(cd "$copy" && [ -f "$file" ] && ./scripts/get_maintainer.pl --no-git-fallback --nol --no-rolestats -f "$file" | grep @ >/dev/null) ||
			{ echo "WRONG: MAINTAINERS has nobody for $file"; bad=1; }
	done < <(git -C "$tree" diff --name-only --diff-filter=A "$base" "$branch")
	bindings=$(git -C "$tree" diff --name-only --diff-filter=d "$base" "$branch" -- 'Documentation/devicetree/bindings/*.yaml' | paste -sd:)
	if [ -n "$bindings" ]; then
		# A good run says nothing; make ends with 0 even when a schema is wrong.
		make -s -C "$copy" O="$work/build" defconfig dt_binding_check DT_SCHEMA_FILES="$bindings" >"$out/bindings.log" 2>&1 &&
			[ ! -s "$out/bindings.log" ] && echo "bindings: clean" || { echo "WRONG: see $out/bindings.log"; bad=1; }
	fi
	column -t -s $'\t' "$out/checks.tsv"
	echo "$(grep -c '' "$out/recipients.txt") recipients in $out/recipients.txt"
	return $bad
}

matrix() {
	awk -F'\t' 'BEGIN { print "| Area | Result | Check | Value |"; print "|---|---|---|---|" }
		{ gsub(/\|/, "\\|"); printf "| %s | %s | %s | %s |\n", $2, $3, $4, $5; count[$3]++ }
		END { printf "\n"; for (r in count) printf "%s: %d  ", r, count[r]; print "" }' "$1"
}

case ${1:-} in
	series) [ $# = 5 ] && shift && series "$@" ;;
	matrix) [ $# = 2 ] && matrix "$2" ;;
	*) sed -n '2,12s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
