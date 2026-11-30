#!/bin/bash
# Test the PI_ED_REF guard in docker-entrypoint.sh without installing anything.
#
# What makes this a test instead of a re-derivation: the block between the `# >>> pin-guard` and
# `# <<< pin-guard` markers is lifted verbatim out of the entrypoint at run time, so this judges
# the text the pods actually execute. A copy of the guard would pass forever while the real one
# rotted. Only the two side-effecting `bash -lic` steps are replaced with echo stubs; git
# ls-remote still runs for real, because "does this ref exist on the remote" is half of what the
# guard has to get right and it is the half that a configmap typo trips on.
#
# Nothing here reaches pi, settings.json or a git checkout: the lifted block never runs pi, and
# the stub proves the install that would have run. `PI_HOME` is not honoured by pi 1.7.0, which
# is why the safe way to test this at all is to never invoke pi.
#
#   ./hack/pin-guard-test.sh
#
# Exits 0 when every case behaves. Cases that reach ls-remote need network; a network failure
# shows up as a mismatch on the "does not exist" case, not as a silent pass.

set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
entrypoint=$here/../docker-entrypoint.sh
[ -f "$entrypoint" ] || { echo "no $entrypoint"; exit 1; }

lift=$(mktemp)
guard=$(mktemp)
trap 'rm -f "$lift" "$guard"' EXIT

awk '/^# >>> pin-guard/{f=1;next} /^# <<< pin-guard/{f=0} f' "$entrypoint" > "$lift"
if [ ! -s "$lift" ]; then
	echo "could not lift the pin-guard block: the markers in docker-entrypoint.sh are missing"
	exit 1
fi
if ! grep -q 'pi install git:github.com/initialed85/pi-ed' "$lift"; then
	echo "the lifted block no longer contains the pinned install; the test is judging the wrong region"
	exit 1
fi

# Stub only what mutates the pod. Everything else is byte-for-byte the entrypoint.
sed 's|if ! bash -lic "pi install git:github.com/initialed85/pi-ed@${PI_ED_REF}"; then|if ! echo "STUB pi install git:github.com/initialed85/pi-ed@${PI_ED_REF}"; then|' "$lift" > "$guard"
{ printf 'set -e\n'; cat "$guard"; } > "$guard.run"
mv "$guard.run" "$guard"
lifted_lines=$(wc -l < "$lift")

fails=0

# check <name> <want_rc> <want_regex> [PI_ED_REF value | --unset]
check() {
	local name=$1 want_rc=$2 want=$3 out rc
	if [ "${4:-}" = "--unset" ]; then
		out=$(env -u PI_ED_REF bash "$guard" 2>&1)
	else
		out=$(env PI_ED_REF="$4" bash "$guard" 2>&1)
	fi
	rc=$?

	local ok=ok
	[ "$rc" -eq "$want_rc" ] || { ok="rc $rc, wanted $want_rc"; fails=$((fails + 1)); }
	printf '%s\n' "$out" | grep -q -- "$want" || { ok="no match for /$want/"; fails=$((fails + 1)); }

	# The property that actually matters on a bad pin: nothing was installed.
	if [ "$want_rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'STUB pi install'; then
		ok="installed something despite refusing"
		fails=$((fails + 1))
	fi
	if [ "$want_rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'STUB pi install'; then
		ok="accepted without reaching the install"
		fails=$((fails + 1))
	fi
	# A `pin:` line means "passed the guards and installed". A refusal must not print one, or a
	# log sweep that greps for `pi-ed@` reads a rejected pin as a shipped pin.
	if [ "$want_rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '^pin: '; then
		ok="printed a pin: line despite refusing"
		fails=$((fails + 1))
	fi

	printf '  %-38s %-14s %s\n' "$name" "$ok" "$(printf '%s\n' "$out" | grep -E '^pin:|^error:' | head -1 | cut -c1-96)"
}

echo "pin guard: lifted $lifted_lines lines from docker-entrypoint.sh"
echo "  $(printf '%-38s %-14s %s' case status detail)"

check "unset -> baked default" 0 'pi-ed@b75c58b32a8983a3f0303ddbffc8cb93feccb57f (baked default)' --unset
check "env, full sha" 0 'pi-ed@619d174b4166f9e53ec46f9558c5b60382572392 (env)' "619d174b4166f9e53ec46f9558c5b60382572392"
check "env set but empty" 1 'PI_ED_REF is set but empty' ""
check "abbreviated sha" 1 'is an abbreviated sha' "619d174"
check "full sha + trailing space" 1 'does not exist on' "619d174b4166f9e53ec46f9558c5b60382572392 "
check "whitespace only" 1 'does not exist on' "   "
check "roll tag" 0 'pi-ed@roll-2026-11-30 (env)' "roll-2026-11-30"
# Accepted on purpose. The guard allows a branch so a roll can chase HEAD when that is what is
# wanted; on this fleet the pin is the point, so home-ops must not put a branch in the key.
# Asserting the acceptance is deliberate: changing it must be an edit here, not a surprise.
check "branch name" 0 'pi-ed@master (env)' "master"

if [ "$fails" -eq 0 ]; then
	echo "  all cases as documented"
	exit 0
fi
echo "  $fails assertion(s) failed"
exit 1
