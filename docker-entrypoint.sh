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
# A roll is then one act, not a race: move the tag (or set PI_ED_REF in the pod spec) and restart.
PI_ED_REF=${PI_ED_REF:-roll-2026-11-27}
if ! bash -lic "pi install git:github.com/initialed85/pi-ed@${PI_ED_REF}"; then
	echo "error: could not pin the pi-ed package to ${PI_ED_REF}; refusing to start on an unpinned source"
	exit 1
fi

bash -lic 'pi update --extensions'

# A global setting has to be written where a global setting is read from. `SettingsManager.getCacheWarmingMode`
# (dist/core/settings-manager.js:738) reads `globalSettings` only, so a project `.pi/settings.json` cannot set
# it, and settings.json is not mounted - it lives in the container layer and is created by the per-pod hook -
# so the entrypoint is the only durable place for it.
#
# Measured on the installed releases before writing this: Pi's OWN default is already "idle"
# (dist/core/settings-defaults.js:65 in both 1.6.1 and 1.7.0; the schema at settings-schema.js:277 defaults to
# it; `getCacheWarmingMode` falls back to `SETTINGS_DEFAULTS.cacheWarming` when the key is absent). So an unset
# key is idle, not streaming, and writing the key changes no behaviour today. It is written anyway for the same
# reason the package is pinned: the value stops depending on what a future Pi release decides the default
# should be. "idle" is the profile that also warms between agent runs; "off" is the one that warms nothing.
#
# Validated against the three literals the schema accepts (CACHE_WARMING_MODES = off|streaming|idle), because a
# typo here would land in every pod's settings.json and be silently ignored by Pi, which is the worst shape of
# this failure: configured, green, and doing nothing.
PI_CACHE_WARMING_MODE=${PI_CACHE_WARMING_MODE:-idle}
case "$PI_CACHE_WARMING_MODE" in
	off | streaming | idle) ;;
	*)
		echo "error: PI_CACHE_WARMING_MODE='$PI_CACHE_WARMING_MODE' is not one of off, streaming, idle."
		echo "       Pi validates this key against a literal union and ignores anything else, so it would look set."
		exit 1
		;;
esac

# Runs AFTER the hook, the pinned install and `pi update --extensions`, because those are the steps that
# rewrite settings.json (re-running the hook unpinned was measured to replace the whole `packages` entry).
# Merged with node - which the image has, and jq it does not - rather than rewritten, so the pin survives.
# On a file node cannot parse this refuses instead of replacing it: destroying a pin is worse than skipping a
# setting, and the exit code means the pod does not boot on a settings file nobody understands.
PI_SETTINGS_PATH=${PI_SETTINGS_PATH:-${HOME:-/root}/.pi/agent/settings.json}
export PI_SETTINGS_PATH PI_CACHE_WARMING_MODE
if ! bash -lic 'node -e "const fs=require(\"fs\");const p=process.env.PI_SETTINGS_PATH;let d;try{d=JSON.parse(fs.readFileSync(p,\"utf8\"))}catch(e){console.error(\"error: \"+p+\" is not readable JSON: \"+e.message+\" - refusing to write cacheWarming over it\");process.exit(1)};if(d.cacheWarming===process.env.PI_CACHE_WARMING_MODE){console.log(\"settings.json: cacheWarming already \"+d.cacheWarming)}else{d.cacheWarming=process.env.PI_CACHE_WARMING_MODE;fs.writeFileSync(p,JSON.stringify(d,null,2)+\"\\n\");console.log(\"settings.json: set cacheWarming=\"+d.cacheWarming)}"'; then
	echo "error: could not set cacheWarming in ${PI_SETTINGS_PATH}; refusing to start with an unconfigured warming profile"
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

# shellcheck disable=SC2016
tmux new-session -d -s "${NAME}" -c "/workspace/${NAME}" -- bash -lic "${PI_COMMAND} -c --name ${NAME} --model ${MODEL?MODEL env var empty or unset} || sleep 10" &

# ttyd serves its UI under -b, and the front depends on that base path matching the agent's name:
# /coordinator/ is rewritten to /coordinator/ on the upstream only because ttyd listens there.
# The inner `tmux attach` runs in a shell ttyd spawns later, so it reads NAME from the environment
# (exported above) rather than from this script's quoting.
# shellcheck disable=SC2016
exec ttyd -p 7681 -w "/workspace/${NAME}" -W -b "/${NAME}" -t fontSize=12 -t enableResize=true -t enableTrzsz=true -t enableSixel=true -t scrollback=0 bash -c 'tmux attach -t "$NAME" || kill -SIGINT 1'
