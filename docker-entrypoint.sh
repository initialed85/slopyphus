#!/bin/bash

set -e

# The agent's own name. In compose the container's hostname is already the agent name, so this stays
# unset; in Kubernetes a pod's hostname is its pod name, which is a generated suffix, not "coordinator".
# NAME is what everything here is keyed on: the workspace directory, the tmux session, the pi identity,
# and ttyd's base path, which the nginx front proxies to. Set NAME in the pod spec and the pod name stops
# mattering.
NAME="${NAME:-$(hostname)}"
export NAME

# shellcheck disable=SC1091
source /root/.bashrc

mkdir -p "/workspace/${NAME}"
pushd "/workspace/${NAME}"

touch /docker-entrypoint-hook.sh >/dev/null 2>&1 || true

bash -lic 'pi update'

if ! bash -lic "bash /docker-entrypoint-hook.sh"; then
	echo "error: failed to run /docker-entrypoint-hook.sh"
	exit 1
fi

# The pi-ed package has to land on the roll tag, not on whatever master was when this pod happened to start.
# The hook above installs it from home-ops clusters/dev/applications/slopyphus/configmap-credentials.yaml with
# an *unpinned* git source, and pi resolves an unpinned git source to the default branch. Measured on
# 2026-11-27 in a throwaway PI_CODING_AGENT_DIR (so no running pod was touched):
#
#   pi install git:github.com/initialed85/pi-ed   -> settings.json: "git:github.com/initialed85/pi-ed"
#   pi update --extensions                         -> clone HEAD 6dd831a (master), while roll-2026-11-27 was f3df978
#   pi install git:github.com/initialed85/pi-ed@roll-2026-11-27
#   pi update --extensions                         -> clone HEAD f3df978, and it stays there on every later update
#
# That is pi's documented behaviour (docs/packages.md: "Git tags and commits are also pinned; package updates
# reconcile the checkout but do not move a configured ref"), and it is the difference between a fleet that is
# one build and a fleet that is sixteen pods each frozen at the moment it last rebooted - which is what the
# idle-compaction gate was measured on: pods running a fail-open gate beside pods running a deferred one.
#
# Order matters and is the non-obvious half: re-installing the same source unpinned *replaces* the pinned
# declaration (measured: settings.json went from `...@roll-2026-11-27` back to the unpinned string), so this
# must run after the hook, and the fleet-wide fix is still to pin the hook's own string in home-ops.
#
# A roll is then one act, not a race: ship an image whose default names the exact pi-ed commit, restart.
#
# The default is a FULL 40-CHAR SHA, not a dated tag, and that is a deliberate change of position. Under the
# rule pi-ed has adopted - a roll cuts a NEW dated tag and never force-moves one - a tag name buys nothing
# over a sha: both are immutable once cut, and both still need a slopyphus commit plus an image build to move
# the fleet, so neither route is cheaper. The sha is strictly safer on one axis: a tag default has to EXIST in
# github.com/initialed85/pi-ed before this image deploys, or the existence check below exits 1 and all 18 pods
# refuse to start. Naming a commit that is already on master removes that cross-repo ordering dependency.
#
# What the tag names are worth right now, measured 2026-11-29: roll-2026-11-27 and roll-2026-11-29 have BOTH
# been force-moved (703a470 -> 4637a9a -> d9d5f3a), so three names resolved to one commit and none of them
# identified a build. Do not pin any of them. A dated tag stays the human-facing name and belongs in the
# commit message; the pod pins the object.
#
# The one thing a sha pin costs: it holds only while pi-ed keeps that commit reachable. A history rewrite on
# master can orphan it and the pod then cannot fetch it, which the repair path below reports with the sha in
# the message instead of a bare git fatal.
#
# Why this commit (2026-11-29, from pi-ed): it is the build that makes the gate authoritative over Pi's own
# warming decision. An extension that throws currently falls back to Pi's decision (cache-warmer.js:220), and
# this one also vetoes any decision made while the session is mid-turn (ctx.isIdle() false, or Pi's
# continuationProbability >= 1), recording `agentActive` in the decision row. Measured by pi-ed: with `cost`
# declared in models.json and no gate loaded, Pi warms on its own ~50 s after a turn; with the gate loaded in
# `observe` it answers stop unconditionally and zero warm requests leave the pod.
#
# The sentence that used to follow this one claimed Pi's default is `cacheWarming: "streaming"`, that its warmer
# stops at settle and only asks mid-turn, and that a priced model therefore warmed nothing on this fleet until
# cacheWarming was flipped to `idle`. That claim is retracted - pi-ed retracted it on 2026-11-29 after I measured
# the default, and it is retracted here in the file that carried it, because a comment in an entrypoint is
# something a future operator acts on. Measured against both releases this fleet ships: the default is `idle`
# (1.6.0 dist/core/settings-defaults.js:60, 1.7.0 :64) and the schema default is that same literal
# (settings-schema.js:266-268 and 277-279); `streaming` is opt-in. Nothing about this gate depends on a flip.
# The previous default d9d5f3a stays reachable on both roll tags, so pods still running the last image are
# not stranded by this bump.
# pi-ed tracks master unless a pin is explicitly set (Ed's directive, via pi-ed, 2026-12: stop pinning
# versions, track latest). UNSET or EMPTY PI_ED_REF means "track master": the per-pod hook installs pi-ed
# unpinned and the `pi update --extensions` further down refreshes it to master HEAD. A NON-empty value is
# pinned exactly as before - validated below (full sha / roll tag, never an abbreviated sha), installed and
# reconciled against the remote - so this stays backward-compatible while home-ops still injects PI_ED_REF.
# JOINT LANDING with home-ops: to switch the fleet to master they set configmap.yaml's PI_ED_REF to "" and
# change NOTHING else - never delete the key, because 18 agent manifests pull it through a non-optional
# configMapKeyRef and a missing key is a CreateContainerConfigError on every pod. This entrypoint change must
# be live first: the previous default turned an empty value into the stale baked sha rather than master.
PI_ED_REF=${PI_ED_REF:-}

# A pin has to be something pi can fetch. Measured 2026-11-29 against github.com/initialed85/pi-ed:
#   short sha, cold clone        -> installs (the object is already in the fresh clone, no fetch needed)
#   short sha, existing checkout -> `git fetch origin 4637a9a` = "fatal: couldn't find remote ref", exit 128
#   full 40-char sha             -> works both ways (GitHub answers a reachable sha in want)
#   tag / branch                 -> works both ways
# So an abbreviated sha validates on the freshly-built pod you test on and breaks every pod that already
# has a checkout - which is how 13 agent pods reached CrashLoopBackOff on 2026-11-29 with nothing but a git
# fatal to read. Fail here instead, with the reason and the fix in the same line.
if [ -n "$PI_ED_REF" ]; then
case "$PI_ED_REF" in
	"")
	echo "error: PI_ED_REF is empty. Use a roll tag (roll-YYYY-MM-DD), a branch, or a full 40-char sha." >&2
	exit 1
	;;
	[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*)
	if printf '%s' "$PI_ED_REF" | grep -Eq '^[0-9a-f]{7,39}$'; then
		echo "error: PI_ED_REF='$PI_ED_REF' is an abbreviated sha, and pi can only fetch a ref or a full 40-char sha."
		echo "       On an existing checkout this fails with \"couldn't find remote ref\" and the pod will not start."
		echo "       Use the roll tag (roll-YYYY-MM-DD) or the full sha: git -C <repo> rev-parse $PI_ED_REF" >&2
		exit 1
	fi
	;;
esac

# Format is only half of it: a well-formed name that does not exist on the remote fails the install in the
# same way, and `pi install` says so only with a git fatal. One ls-remote answers it up front and names the
# rolls that do exist. Measured 2026-11-29: `--exit-code` returns 2 for a missing ref and 0 for a tag or
# branch, so rc 2 is a definitive reject and anything else is left to pi. Skipped for a full 40-char sha,
# which ls-remote cannot match (it filters ref names, not objects) but which pi can fetch.
PI_ED_URL=${PI_ED_URL:-https://github.com/initialed85/pi-ed}
if ! printf '%s' "$PI_ED_REF" | grep -Eq '^[0-9a-f]{40}$'; then
	# `|| rc=$?` is not decoration: the script runs under `set -e`, so a bare non-zero git would kill the
	# pod here with no message, which is the silent-failure class this check exists to remove.
	rc=0
	git ls-remote --exit-code --tags --heads "$PI_ED_URL" "$PI_ED_REF" >/dev/null 2>&1 || rc=$?
	if [ "$rc" -eq 2 ]; then
		echo "error: PI_ED_REF='$PI_ED_REF' does not exist on $PI_ED_URL."
		echo "       available rolls: $(git ls-remote --tags "$PI_ED_URL" 2>/dev/null | awk '{print $2}' | sed 's|refs/tags/||' | tr '\n' ' ')"
		echo "       if that list is empty this is a network failure, not a bad ref, and pi install will decide." >&2
		exit 1
	fi
fi

if ! bash -lic "pi install git:github.com/initialed85/pi-ed@${PI_ED_REF}"; then
	echo "error: could not install the pi-ed pin '${PI_ED_REF}'; refusing to start on a pin that does not fetch (leave PI_ED_REF empty to track master)"
	exit 1
fi
fi

# Reconcile the checkout BEFORE asserting on it. Pi force-fetches tags in this step, which is what makes a
# moved tag visible to a pod that already has it locally (measured by pi-ed: `pi update --extensions`
# corrected their pod where `pi install` could not), so the check below judges the state the boots on.
bash -lic 'pi update --extensions'

# The shape and existence of the ref are not enough. Measured 2026-11-29 in a throwaway origin and confirmed
# independently by pi-ed on a pod with a persistent clone: after a tag is force-moved upstream, a pod that
# already has that tag locally checks out the OLD commit, and nothing complains.
#
#   git checkout roll-v1                  -> old commit, clean exit
#   git fetch origin roll-v1              -> rc=0 and the local tag is NOT updated  <- why pi install cannot
#                                             correct it: it resolves the name against the stale local tag
#   git fetch --force --tags origin       -> local tag moves, checkout then gets the new commit
#
# So a pod can report the new tag and run the previous build, which is the silent version of the divergence
# the pin exists to prevent. Compare what the remote says the ref IS against what landed, repair with a
# forced tag fetch, and only then assert. Repair-first matters: hard-failing here would crash-loop the whole
# fleet over a stale local tag when one fetch makes the pod correct.
if [ -n "$PI_ED_REF" ]; then
PI_ED_DIR=${PI_ED_DIR:-/root/.pi/agent/git/github.com/initialed85/pi-ed}
remote_target() {
	# ls-remote lists refs, so an abbreviated or full sha has no line to match: pi can still fetch a full
	# 40-char sha, so treat the value itself as the target. Annotated tags peel, lightweight ones do not.
	if printf '%s' "$PI_ED_REF" | grep -Eq '^[0-9a-f]{40}$'; then printf '%s' "$PI_ED_REF"; return 0; fi
	local out
	# One call, both patterns: `ls-remote <url> X` returns the TAG OBJECT sha for an annotated tag and never
	# peels it, so asking for X alone would compare a tag-object sha against a commit and false-fail every
	# pod. Measured 2026-11-29: annotated -> X gives the object, X^{} gives the commit; lightweight -> only X
	# matches (the commit); branch -> only refs/heads/X. Prefer the peel, fall back to the plain line.
	out=$(git ls-remote "$PI_ED_URL" "$PI_ED_REF" "$PI_ED_REF^{}" 2>/dev/null || true)
	printf '%s\n' "$out" | awk -v want="$PI_ED_REF" '
		$2 == "refs/tags/" want "^{}" { peeled = $1 }
		$2 == "refs/tags/" want || $2 == "refs/heads/" want { plain = $1 }
		END { print (peeled != "" ? peeled : plain) }'
}

if [ -d "$PI_ED_DIR/.git" ]; then
	want=$(remote_target || true)
	have=$(git -C "$PI_ED_DIR" rev-parse HEAD 2>/dev/null || true)
	if [ -n "$want" ] && [ -n "$have" ] && [ "$want" != "$have" ]; then
		echo "warn: pi-ed checkout is $(printf '%s' "$have" | cut -c1-7) but ${PI_ED_REF} is $(printf '%s' "$want" | cut -c1-7) remotely; force-fetching tags"
		git -C "$PI_ED_DIR" fetch --force --tags origin >/dev/null 2>&1 || true
		# --force --tags moves the stale local tag AND brings every ref on the remote, so a commit reachable
		# from a branch or tag arrives with it (measured: a stale clone reached an absent sha this way). The
		# by-name fetch is the belt for a commit that is reachable only as a sha, which GitHub answers and a
		# local file:// origin refuses.
		git -C "$PI_ED_DIR" fetch origin "$PI_ED_REF" >/dev/null 2>&1 || true
		git -C "$PI_ED_DIR" -c advice.detachedHead=false checkout "$PI_ED_REF" >/dev/null 2>&1 || true
		have=$(git -C "$PI_ED_DIR" rev-parse HEAD 2>/dev/null || true)
		if [ "$want" != "$have" ]; then
			echo "error: ${PI_ED_REF} still resolves to $(printf '%s' "$have" | cut -c1-7) locally and $(printf '%s' "$want" | cut -c1-7) remotely after a forced tag fetch."
			echo "       the pod would report the pinned build while running a different one, so it will not start on it."
			if printf '%s' "$PI_ED_REF" | grep -Eq '^[0-9a-f]{40}$'; then
				echo "       a sha cannot be moved, so this means the commit is not reachable on $PI_ED_URL: it was"
				echo "       rewritten away or never pushed. Pin a commit that is still on master, or fetch the object."
			else
				echo "       if ${PI_ED_REF} was force-moved, cut a new dated tag instead and pin that."
			fi
			exit 1
		fi
		echo "ok: pi-ed checkout corrected to ${have}"
	fi
fi
fi

# A global setting has to be written where a global setting is read from. `SettingsManager.getCacheWarmingMode`
# (dist/core/settings-manager.js:738) reads `globalSettings` only, so a project `.pi/settings.json` cannot set
# it, and settings.json is not mounted - it lives in the container layer and is created by the per-pod hook -
# so the entrypoint is the only durable place for it.
#
# Measured with Pi's own `SettingsManager.create()` against fixture settings files on the release this image
# ships, which is what corrected a wrong premise in the request for this change:
#
#   file says cacheWarming="idle"      -> getCacheWarmingMode() = "idle"
#   key absent                         -> getCacheWarmingMode() = "idle"      <- Pi's default IS idle:
#                                            settings-defaults.js:60 on 1.6.0 and :64 on 1.7.0, and the schema
#                                            default is that same literal (settings-schema.js:266-268 and
#                                            277-279). Not streaming. An unset key was already idle.
#   file says cacheWarming="streaming" -> getCacheWarmingMode() = "streaming"
#   file says cacheWarming="off"       -> getCacheWarmingMode() = "off"        <- the value that warms nothing
#   file says cacheWarming="warm"      -> getCacheWarmingMode() = "idle", errors = []   <- silently ignored
#
# So writing "idle" changes no behaviour today; it is written so the profile stops depending on what a future Pi
# release decides the default should be, and so it is something an operator can read out of a pod. If the intent
# is zero warm spend, the value is "off".
#
# Deliberately NOT named PI_SETTINGS_PATH or PI_CACHE_WARMING_MODE. Pi exports both names into the environment of
# a running agent (measured in this pod: PI_SETTINGS_PATH=/root/.pi/agent/settings.json,
# PI_CACHE_WARMING_MODE=idle, and neither is set by the image ENV nor by the home-ops pod spec, so they come
# from Pi itself). Reading a name Pi owns means the write follows wherever Pi last said instead of where this
# pod's HOME actually is - and that is not hypothetical: an earlier version of this block, tested with HOME
# pointed at a fixture, wrote the real /root/.pi/agent/settings.json because PI_SETTINGS_PATH was already in the
# environment. The names are ours so nothing else can move them.
SLOPYPHUS_CACHE_WARMING_MODE=${SLOPYPHUS_CACHE_WARMING_MODE:-idle}
case "$SLOPYPHUS_CACHE_WARMING_MODE" in
	off | streaming | idle) ;;
	*)
		echo "error: SLOPYPHUS_CACHE_WARMING_MODE='$SLOPYPHUS_CACHE_WARMING_MODE' is not one of off, streaming, idle."
		echo "       Pi validates this key against a literal union and ignores anything else, so it would look set."
		exit 1
		;;
esac

# Runs AFTER the hook, the pinned install and `pi update --extensions`, because those are the steps that rewrite
# settings.json (re-running the hook unpinned was measured to replace the whole `packages` entry). Merged with
# node - the image has node and does not have jq - so the pin survives, and a file node cannot parse is refused
# rather than overwritten: destroying a pin is worse than skipping a setting.
#
# The node step re-reads the file after writing and exits non-zero unless the key is actually on disk, because
# "it printed a confident line" is not the acceptance property. An earlier version decided "already set" from
# `d.cacheWarming === mode`, which is also true when both are undefined - it would report success while writing
# nothing. A hasOwnProperty test plus a read-back closes that.
SLOPYPHUS_SETTINGS_PATH="${SLOPYPHUS_SETTINGS_PATH:-${HOME:-/root}/.pi/agent/settings.json}"
export SLOPYPHUS_SETTINGS_PATH SLOPYPHUS_CACHE_WARMING_MODE
if ! bash -lic 'node -e "const fs=require(\"fs\");const p=process.env.SLOPYPHUS_SETTINGS_PATH;const want=process.env.SLOPYPHUS_CACHE_WARMING_MODE;let d;try{d=JSON.parse(fs.readFileSync(p,\"utf8\"))}catch(e){console.error(\"error: \"+p+\" is not readable JSON: \"+e.message+\" - refusing to write cacheWarming over it\");process.exit(1)};if(!(\"cacheWarming\" in d)||d.cacheWarming!==want){d.cacheWarming=want;fs.writeFileSync(p,JSON.stringify(d,null,2)+\"\\n\")};let after;try{after=JSON.parse(fs.readFileSync(p,\"utf8\"))}catch(e){console.error(\"error: \"+p+\" cannot be re-read after the write: \"+e.message);process.exit(1)};if(!(\"cacheWarming\" in after)||after.cacheWarming!==want){console.error(\"error: \"+p+\" does not say cacheWarming=\"+want+\" after the write, it says \"+JSON.stringify(after.cacheWarming));process.exit(1)};if(!Array.isArray(after.packages)||after.packages.length===0){console.error(\"error: \"+p+\" lost its packages entry during the write\");process.exit(1)};console.log(\"settings.json: cacheWarming=\"+after.cacheWarming+\", packages=\"+JSON.stringify(after.packages))"'; then
	echo "error: could not set cacheWarming in ${SLOPYPHUS_SETTINGS_PATH}; refusing to start with an unconfigured warming profile"
	exit 1
fi
# Pi writes to the local (X11/xclip) clipboard when it can, which a container has no use for. OSC 52 is
# what actually reaches a browser: Pi sends the copied text to the terminal, tmux passes it through
# (allow-passthrough), and ttyd's client writes it into the browser clipboard.
export PI_CLIPBOARD_OSC52=1

# Inline images in a pane need three things at once, and `pi-images` (tools/pi-images.sh, installed by the
# Dockerfile) supplies all three: Pi in its non-alt-screen UI, because Pi's fullscreen TUI switches its own
# image output off (beforeTerminalStart nulls capabilities.images); the iterm2 protocol, because a terminal
# behind tmux does not answer Pi's capability probe the way Pi expects and the detected answer is none; and
# tmux's passthrough DCS around every OSC 1337, because tmux discards a bare OSC 1337 rather than carrying it.
#
# The cost is real and is the reason the choice is a switch: --tui-mode regular is not Pi's fullscreen UI, so
# the pane loses the alternate-screen interface and gets Pi's scrolling transcript instead. Pi's fullscreen mode
# cannot draw inline images in this stack at all -- in alt-screen it emits the kitty graphics protocol, xterm.js
# has no decoder for it, and a pane painted 0 pixels with it under tmux and without (measured, see PLAN.md).
# Set PI_PANE_MODE=fullscreen in the pod spec to have the fullscreen UI back and no inline images.
PI_PANE_MODE=${PI_PANE_MODE:-images}
case "$PI_PANE_MODE" in
	images | pi-images) PI_COMMAND=pi-images ;;
	fullscreen | plain | pi) PI_COMMAND=pi ;;
	*)
	echo "error: PI_PANE_MODE must be images or fullscreen, got '$PI_PANE_MODE'" >&2
	exit 1
	;;
esac

# Patch pi-tui to recognise anchor lines written by tools/tmux-osc-wrap.py. The relay intercepts
# OSC 1337 image sequences and writes a dim [[img:<name>:<rows>]] ANSI line instead of the bytes;
# pi-tui does not know about that token and renders the line as ordinary text, so the rows below it are
# never reserved and the picture sits on top of the rows the application owns. This is the duplicated
# status bar / drift seen on every redraw. The patch is idempotent and runs on every pod start.
PI_RELEASE="$(pi --version 2>/dev/null || true)"
if [ -n "$PI_RELEASE" ]; then
    PI_TUI_DIST="${HOME:-/root}/.pi/agent/install/releases/${PI_RELEASE}/node_modules/@earendil-works/pi-tui/dist"
    node /usr/local/share/slopyphus/patch-pi-tui.js "$PI_TUI_DIST" || echo "warn: pi-tui anchor patch skipped (layout may have changed)"
fi

# Activate the leakscan secret-scan hooks before the agent session starts, so every commit an agent makes is
# scanned. home-ops hack/leakscan wraps betterleaks (baked into the image above); its pre-commit hook scans
# the staged diff and its commit-msg hook scans the message. The commit-msg hook is the one that matters most:
# betterleaks' git-history mode never reads commit messages, so without it a secret typed into a message is
# invisible - which is exactly the class that leaked the rooter key. core.hooksPath alone does not stop
# `git commit --no-verify`, so the image also ships a git wrapper (/usr/local/bin/git) that refuses the flag
# and its short form -n; an agent cannot bypass the scan.
#
# `leakscan install` is idempotent (it rewrites the same two hook scripts and re-points core.hooksPath), so a
# pod that restarts re-establishes them rather than failing. It runs here, after the entrypoint's own git
# operations (clone/pull/ls-remote/pi install), because those create no commits and are unaffected; the first
# commit that matters is an agent's, inside the tmux session started below.
#
# Fatal on failure, like the pi-ed pin and cacheWarming blocks above: a pod that cannot install its secret
# scan would run unscanned, which is the failure this whole control exists to prevent. Better a crash-loop
# with a loud message than a silent pod that leaks a key. The read-back verifies the outcome rather than
# trusting "install printed a confident line" - the same discipline as the settings.json write.
LEAKSCAN_DIR=/usr/local/share/slopyphus/leakscan
LEAKSCAN_HOOKS="${HOME:-/root}/.config/leakscan/hooks"
if [ ! -x "$LEAKSCAN_DIR/leakscan" ]; then
	echo "error: $LEAKSCAN_DIR/leakscan is missing from the image; refusing to start unscanned." >&2
	echo "       the Dockerfile COPYs tools/leakscan here; a pod without it has a broken image." >&2
	exit 1
fi
if ! bash -lic "$LEAKSCAN_DIR/leakscan install $LEAKSCAN_HOOKS"; then
	echo "error: leakscan install failed; refusing to start without the pre-commit and commit-msg secret scan." >&2
	exit 1
fi
hooks_path=$(git config --global core.hooksPath || true)
if [ -z "$hooks_path" ] || [ ! -x "$hooks_path/pre-commit" ] || [ ! -x "$hooks_path/commit-msg" ]; then
	echo "error: core.hooksPath='$hooks_path' does not resolve to executable leakscan hooks after install." >&2
	exit 1
fi
echo "leakscan: hooks active at $hooks_path (pre-commit + commit-msg); --no-verify guarded by /usr/local/bin/git"

# shellcheck disable=SC2016
tmux new-session -d -s "${NAME}" -c "/workspace/${NAME}" -- bash -lic "${PI_COMMAND} -c --name ${NAME} --model ${MODEL?MODEL env var empty or unset} || sleep 10" &

# ttyd serves its UI under -b, and the front depends on that base path matching the agent's name:
# /coordinator/ is rewritten to /coordinator/ on the upstream only because ttyd listens there.
# The inner `tmux attach` runs in a shell ttyd spawns later, so it reads NAME from the environment
# (exported above) rather than from this script's quoting.
# shellcheck disable=SC2016
exec ttyd -p 7681 -w "/workspace/${NAME}" -W -b "/${NAME}" -t fontSize=12 -t enableResize=true -t enableTrzsz=true -t enableSixel=true -t scrollback=0 bash -c 'tmux attach -t "$NAME" || kill -SIGINT 1'
