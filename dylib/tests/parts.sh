# shellcheck shell=sh
# Runs a suite's parts side by side. Sourced by a suite right after it has checked its
# arguments. The suite counts its failures in `fails`, wraps what stands on its own in
#
#	if part "NAME"; then ... fi          or, in a loop,          part "NAME" || continue
#
# and ends with `parts_done`. Helpers that several parts use stay outside them.
#
# Several copies of the suite then walk all the parts, and `part` is true only in the copy
# that comes to one first, so each part runs once. The output is printed in the suite's order.
# CHECK_JOBS sets how many copies run (default: one per core, at most 12).
# PART=TEXT runs only the parts with TEXT in their name, for a quick look while editing.

parts_suite=$(basename "$0" .sh)

# A copy knows itself by its parent's process ID, so a PARTS_DIR from elsewhere changes nothing.
if [ "$(cat "${PARTS_DIR:-/nonexistent}/parent" 2>/dev/null)" != "$PPID" ]; then
	PARTS_DIR=$(mktemp -d) || exit 1
	export PARTS_DIR
	echo $$ > "$PARTS_DIR/parent"
	trap 'rm -rf "$PARTS_DIR"' EXIT
	pids=""
	trap 'for pid in $pids; do kill -TERM "-$pid" 2>/dev/null || :; done; wait || :; exit 130' INT TERM
	copies=${CHECK_JOBS:-$(getconf _NPROCESSORS_ONLN)}
	[ "$copies" -le 12 ] || copies=12
	started=$copies
	set -m   # each copy gets a process group, so that a stop also reaches what it started
	while [ "$copies" -gt 0 ]; do
		sh "$0" "$@" < /dev/null > "$PARTS_DIR/copy.$copies" 2>&1 &
		pids="$pids $!"
		copies=$((copies - 1))
	done
	set +m
	rc=0
	for pid in $pids; do wait "$pid" || rc=1; done
	cat "$PARTS_DIR"/part.*/out 2>/dev/null || { echo "FAIL: no part of $parts_suite ran"; rc=1; }
	# What a copy printed outside every part: why it stopped, and the same from each copy.
	cat "$PARTS_DIR"/copy.* | sort -u
	# A copy that left early with exit 0 never came to parts_done.
	[ "$(find "$PARTS_DIR" -name 'done.*' | wc -l)" -eq "$started" ] ||
		{ echo "FAIL: a part of $parts_suite stopped halfway"; rc=1; }
	if [ "$rc" -ne 0 ]; then
		echo "==> $parts_suite: failed, $(cat "$PARTS_DIR"/part.*/out 2>/dev/null | grep -c '^  FAIL') assertions"
		exit 1
	fi
	if [ -n "${PART:-}" ]; then echo "==> $parts_suite: only the parts with '$PART' ran, the rest were skipped"
	else echo "==> $parts_suite: all assertions hold"; fi
	exit 0
fi

parts_seen=0
fails=0
exec 3>&1
part() {
	parts_seen=$((parts_seen + 1))
	case "$1" in *"${PART:-}"*) ;; *) return 1 ;; esac
	parts_mine=$(printf '%s/part.%03d' "$PARTS_DIR" "$parts_seen")
	if ! mkdir "$parts_mine" 2>/dev/null; then
		[ -d "$parts_mine" ] || { echo "FAIL: cannot write in $PARTS_DIR" >&3; exit 1; }
		return 1
	fi
	exec > "$parts_mine/out" 2>&1
	echo "== $1"
}
parts_done() {
	: > "$PARTS_DIR/done.$$"
	[ "$fails" -eq 0 ] || exit 1
}
