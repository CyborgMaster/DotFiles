#!/usr/bin/env bash
#
# Claude Code "Notification" hook.
#
# Fires whenever a Claude Code session is waiting on you (permission prompts,
# idle-input prompts, etc.). Claude Code sends the event payload as JSON on
# stdin. This script:
#
#   1. Nudges the terminal - iTerm "request attention" + a bell. These ride the
#      terminal stream, so they reach your local iTerm even over SSH.
#   2. Then, depending on where the session is actually running:
#        - Local machine: plays a sound (afplay) and posts a desktop banner via
#          terminal-notifier (falls back to osascript). On iTerm, clicking the
#          banner jumps to the *exact* tab that is waiting.
#        - Remote dev box (over SSH): emits an iTerm OSC-9 notification, which
#          travels back through SSH and is shown by the iTerm on your local
#          machine. (terminal-notifier / osascript / afplay would only act on
#          the dev box, where you can't see or hear them.)
#
# Wired up from ~/.claude/settings.json:
#     "hooks": { "Notification": [ { "matcher": "", "hooks": [
#         { "type": "command", "command": "bash \"$HOME/.claude/hooks/notify.sh\"" }
#     ] } ] }
#
# This file lives in the dotfiles castle and is symlinked to
# ~/.claude/hooks/notify.sh, so configs reference the ~/.claude path, never the
# repo path.
#
# Suppressing "still settling" pings: when notification_type is "idle_prompt"
# (this session's turn ended and it's waiting on you), we first check whether
# any session for this same project (this one, or a background agent spawned
# via /background) still has a live child process - a Monitor poll loop, a
# `run_in_background` Bash task, etc. If so, we skip the alert rather than
# paging you for a state that isn't final yet.
#
# Session discovery uses `claude agents --json --cwd <path>` - the documented,
# scriptable CLI interface (see `claude agents --help`), not undocumented
# internals. But we still verify liveness ourselves via `pgrep -P <pid>`
# rather than trusting that command's own status/state fields, because we hit
# real staleness trying two "more proper" app-level signals first:
#   - ~/.claude/jobs/<jobId>/state.json tracks a background agent's own
#     fan-out work (`inFlight`/`fan`, the same data the footer's "N shell"
#     reads) - but its worker process gets recycled into a `bg-spare` pool
#     once free, and inFlight can be left stuck nonzero forever after the
#     underlying work actually finished, with nothing left to correct it.
#   - Checking the worker's current pid/command line (e.g. for "bg-spare")
#     to "verify" that seemed reasonable, but produced false NEGATIVES: a
#     background Bash task runs detached from the top-level process that
#     spawned it, so the worker can be sitting idle-as-spare while its own
#     backgrounded shell is still genuinely running.
# A session's own live children are ground truth for "is there still
# something running here" in both directions, and cover the interactive
# case too (a Monitor/background Bash task started directly in an
# interactive session, no separate spawned agent - this is exactly the
# ENG-462 case that motivated this approach). We haven't confirmed whether
# `claude agents --json`'s own status/state fields are immune to the same
# staleness as the internal file was, so we don't rely on them for this.
#
# A third kind of background work is invisible to BOTH checks above:
# in-process agent-team teammates (CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS).
# They run inside the session's own process (no OS child), have no entry in
# `claude agents --json`, and the Agent call that spawns them resolves
# immediately (no unresolved tool_use). And a teammate finishing does NOT
# re-arm idle_prompt - only a real user prompt does - so suppressing here and
# hoping for a later idle_prompt would drop the alert entirely. So this
# script checks team quiescence (all teammates idle, all team inboxes empty,
# no fresh teammate-transcript writes) via state maintained by the companion
# hook team-quiescence.sh; when the team is busy we suppress AND leave a
# "suppressed" marker, and team-quiescence.sh delivers the deferred alert
# once the team settles - it does that by piping a synthesized payload with
# notification_type "team_settled" back through this script, which (like any
# non-idle_prompt type) skips the suppression checks and fires immediately.
#
# Other notification types (permission prompts, auth, elicitation, etc.) are
# always actionable right now regardless of what else is running, so they
# skip this check and fire immediately.

# Hooks can run with a minimal PATH; make sure Homebrew tools (jq,
# terminal-notifier), the `claude` CLI itself, and the system tools are all
# findable.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

# ---- config ----------------------------------------------------------------
SOUND="/System/Library/Sounds/Glass.aiff"   # any file in /System/Library/Sounds
MAX_TITLE_CHARS=48                           # how much of the session title to show
FOCUS_SCRIPT="$HOME/.claude/hooks/iterm-focus.applescript"
LOG="/tmp/claude-notifications.log"
# ----------------------------------------------------------------------------

# Log a line with a timestamp prefix. Without this, diagnosing a reported
# false-positive/negative after the fact means guessing sequencing from line
# order alone - not enough once a session has gone through several
# monitor/cwd transitions (this bit us investigating an ENG-531 report).
log_line() {
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$1" >> "$LOG"
}

# Read the JSON payload from stdin.
input=$(cat)

# Pull out the fields we use.
message=$(printf '%s' "$input"   | jq -r '.message // "Needs your attention"' | head -c 200)
cwd=$(printf '%s' "$input"       | jq -r '.cwd // ""')
session_id=$(printf '%s' "$input"| jq -r '.session_id // ""')
transcript=$(printf '%s' "$input"| jq -r '.transcript_path // ""')
notification_type=$(printf '%s' "$input" | jq -r '.notification_type // ""')

# Project = the folder the session runs in.
project=$(basename "$cwd" 2>/dev/null)
case "$project" in ""|.) project="Claude Code";; esac

# Session label: use the session title from the transcript, truncated to
# MAX_TITLE_CHARS. Two kinds of title line can appear:
#   - "custom-title" (field "customTitle") : a name you set yourself with /name
#   - "ai-title"     (field "aiTitle")     : Claude's auto-generated title
# Take the most recent line of either kind so an explicit /name wins, and read
# whichever field that line carries. Brand-new sessions have no title yet, so
# fall back to a short session id.
label=""
if [ -n "$transcript" ] && [ -f "$transcript" ]; then
	# `tr -d '\000'` strips stray NUL bytes: transcripts can contain them (e.g.
	# in tool output), and a single NUL makes grep treat the whole file as
	# binary and emit nothing, which silently dropped the title.
	label=$(tr -d '\000' < "$transcript" 2>/dev/null \
		| grep -E '"type":"(custom-title|ai-title)"' \
		| tail -1 \
		| jq -r '.customTitle // .aiTitle // empty' 2>/dev/null)
fi
if [ -n "$label" ]; then
	label=$(printf '%s' "$label" | cut -c1-"$MAX_TITLE_CHARS")
else
	label="session $(printf '%s' "$session_id" | cut -c1-8)"
fi

# Are we running on a remote dev box (over SSH) or on the local machine?
# The local-machine notifiers (terminal-notifier / osascript / afplay) all act
# on the machine they run on, so over SSH they'd fire on the dev box where you
# can't see them. SSH_* are set by sshd in the remote session's environment.
if [ -n "$SSH_CONNECTION" ] || [ -n "$SSH_TTY" ] || [ -n "$SSH_CLIENT" ]; then
	remote=1
else
	remote=0
fi

# tmux passthrough wrapper for terminal escape sequences (DCS) when in tmux.
if [ -n "$TMUX" ]; then pre='\033Ptmux;\033'; suf='\033\\'; else pre=''; suf=''; fi

# If this is just "your turn ended, waiting on input" (idle_prompt) and this
# session (or a sibling for the same project) has a live child process, skip
# the alert - it's not settled yet, whatever's running will finish and
# re-trigger this hook on its own.
if [ "$notification_type" = "idle_prompt" ] && [ -n "$cwd" ]; then
	# FIRST: in-process agent-team teammates (see header). This must run
	# before the live-children check below: a teammate's Bash call is an OS
	# child of this same session pid, so the pid check would suppress WITHOUT
	# leaving the "suppressed" marker - and since a finishing teammate never
	# re-arms idle_prompt, that would drop the alert entirely.
	# Quiescence = every teammate idle (per team-quiescence.sh's markers,
	# validated against live team membership so a killed teammate's stale
	# marker can't suppress forever) + every team inbox empty (a queued
	# message is about to wake somebody) + no teammate transcript written in
	# the last 2s. If busy: suppress and leave the "suppressed" marker that
	# authorizes team-quiescence.sh to deliver the deferred alert later.
	state="$HOME/.claude/hook-state/$session_id"
	team=""
	for meta in "$HOME/.claude/projects/"*/"$session_id"/subagents/agent-*.meta.json; do
		[ -e "$meta" ] || continue
		team=$(jq -r 'select(.taskKind == "in_process_teammate") | .teamName // empty' "$meta" 2>/dev/null)
		[ -n "$team" ] && break
	done
	if [ -n "$team" ]; then
		busy=""
		for marker in "$state/active/"*; do
			[ -e "$marker" ] || continue
			tname=$(basename "$marker")
			if [ -f "$HOME/.claude/teams/$team/config.json" ] \
				&& jq -e --arg n "$tname" '.members[] | select(.name == $n)' \
					"$HOME/.claude/teams/$team/config.json" >/dev/null 2>&1; then
				busy="teammate $tname active"
				break
			fi
			rm -f "$marker"   # not a live member anymore: stale marker
		done
		if [ -z "$busy" ]; then
			for inbox in "$HOME/.claude/teams/$team/inboxes/"*.json; do
				[ -e "$inbox" ] || continue
				if [ "$(tr -d ' \n\t\r' < "$inbox")" != "[]" ]; then
					busy="inbox $(basename "$inbox" .json) non-empty"
					break
				fi
			done
		fi
		if [ -z "$busy" ]; then
			now=$(date +%s)
			for tj in "$HOME/.claude/projects/"*/"$session_id"/subagents/agent-*.jsonl; do
				[ -e "$tj" ] || continue
				tm=$(stat -f %m "$tj" 2>/dev/null) || continue
				if [ $((now - tm)) -lt 2 ]; then
					busy="transcript $(basename "$tj") fresh"
					break
				fi
			done
		fi
		mkdir -p "$state"
		if [ -n "$busy" ]; then
			touch "$state/suppressed"
			log_line "Claude: $project | $label | suppressed (team $team: $busy; team-quiescence.sh owns the re-alert)"
			exit 0
		fi
		# Quiescent - but if an alert (deferred or normal) already fired for
		# this waiting period, don't repeat it: on current builds a teammate-
		# message-triggered turn re-arms idle_prompt ~60s after the deferred
		# alert, which would double-page. Cleared on the next human prompt.
		if [ -f "$state/alerted" ]; then
			log_line "Claude: $project | $label | suppressed (already alerted for this waiting period)"
			exit 0
		fi
		# Otherwise fall through toward a normal alert (the checks below may
		# still suppress), and mark it so the team-quiescence.sh checker
		# doesn't deliver a duplicate.
		touch "$state/alerted"
	fi

	# Match by cwd (to catch a sibling bg agent sharing this project - the
	# original PR#67/ENG-462 motivation) AND by this exact session_id (to
	# always find *this* session's own pid regardless of cwd). Both matter:
	# a fast-moving session actively cd-ing around (e.g. multi-repo work like
	# ENG-531's production-tier-bootstrap) can have `claude agents --json`'s
	# live cwd already drift away from what THIS notification's payload cwd
	# was by the time we query a fraction of a second later - confirmed by
	# watching it happen: the transcript still recorded one cwd for the
	# session's most recent message while `claude agents --json` had already
	# moved on to a different one. cwd is a volatile join key for such a
	# session; session_id isn't, so we don't rely on cwd alone to find
	# ourselves.
	agents_json=$(claude agents --json --all 2>/dev/null)
	# claude agents --json --cwd <path> matches "under <path>" (prefix), not
	# exact - a session sitting in a broad directory (e.g. plain $HOME) would
	# otherwise get every unrelated session anywhere below it lumped in. We
	# fetch --all unfiltered and do our own exact-equality/session_id match
	# instead of trusting --cwd's prefix semantics.
	for sib_pid in $(printf '%s' "$agents_json" | jq -r --arg cwd "$cwd" --arg sid "$session_id" '.[] | select(.cwd == $cwd or .sessionId == $sid) | .pid // empty' 2>/dev/null); do
		# Ignore Claude Code's own housekeeping children: `caffeinate` (a
		# keep-awake companion spawned whenever a session does real work,
		# unrelated to whether there's an in-flight task) and any nested
		# `claude` process itself (daemon/bg-spare management). We match only
		# on the executable (first word of the command), not the whole
		# command line: a genuine backgrounded shell task's full command
		# routinely CONTAINS "claude" too (it sources
		# ~/.claude/shell-snapshots/... and writes to a /tmp/claude-*-cwd
		# file), so a substring match over the whole line false-positives on
		# real work. `pgrep -l`'s short name is just the version string like
		# "2.1.212" here, not "claude", so we check the resolved executable
		# path instead - which can be the versioned binary
		# (~/.local/share/claude/versions/X.Y.Z), the `~/.local/bin/claude`
		# wrapper, or a bare `claude` if PATH-resolved.
		for child in $(pgrep -P "$sib_pid" 2>/dev/null); do
			cmd=$(ps -o command= -p "$child" 2>/dev/null)
			[ -z "$cmd" ] && continue
			exe="${cmd%% *}"
			case "$exe" in
				claude|*/claude|*/claude/versions/*|caffeinate|*/caffeinate) continue ;;
			esac
			log_line "Claude: $project | $label | suppressed (pid $sib_pid has live child pid $child)"
			exit 0
		done
	done

	# Second, independent check: any subagent dispatched via the Agent tool
	# (fork, Explore, general-purpose, whatever) runs in-process, sharing the
	# model/session infrastructure rather than spawning an OS child - none of
	# them show up in claude agents --json or via pgrep, so the check above
	# is blind to all of them. Originally this only checked subagent_type
	# "fork" (forking explicitly ends the current turn by design, to keep
	# chatting while it churns), but a plain Explore dispatch (ENG-531) hit
	# the exact same gap: idle_prompt fired while it was still running. Since
	# a normal (blocking) tool call always gets its result before a turn can
	# end, ANY tool_use with no later tool_result at idle_prompt time is
	# inherently still-async work in flight - so rather than keep
	# enumerating subagent types one at a time as new ones get reported, we
	# check unresolved tool_use generically, regardless of tool name or
	# subagent type. Bounded to the last 3000 transcript lines rather than
	# the whole file - only recent history is ever relevant here, and this
	# cut full-file scan time from ~0.7s to ~0.2s on the largest real
	# transcript on this machine (~12k lines, 27MB).
	if [ -n "$transcript" ] && [ -f "$transcript" ]; then
		recent=$(tail -n 3000 "$transcript" 2>/dev/null | tr -d '\000')
		use_ids=$(printf '%s' "$recent" | grep -F '"tool_use"' \
			| jq -r '.message.content[]? | select(.type=="tool_use") | .id' 2>/dev/null)
		if [ -n "$use_ids" ]; then
			result_ids=$(printf '%s' "$recent" | grep -F '"tool_result"' \
				| jq -r '.message.content[]? | select(.type=="tool_result") | .tool_use_id' 2>/dev/null)
			for uid in $use_ids; do
				if ! printf '%s\n' "$result_ids" | grep -qF "$uid"; then
					log_line "Claude: $project | $label | suppressed (tool call $uid still in flight)"
					exit 0
				fi
			done
		fi
	fi
fi

# 1. Attention nudge + bell. These travel down the terminal stream, so they
#    reach the local iTerm whether the session is local or remote. The bell is
#    also the audible cue when remote (afplay would only beep on the dev box).
printf "${pre}\033]1337;RequestAttention=once\a${suf}" > /dev/tty 2>/dev/null
printf '\a' > /dev/tty 2>/dev/null

# 2. The visible notification.
if [ "$remote" -eq 1 ]; then
	# --- Remote (SSH): iTerm OSC-9 notification, rendered by your local iTerm. ---
	#     One string only; we pack project + session title + message into it.
	printf "${pre}\033]9;%s\a${suf}" "Claude: $project | $label | $message" > /dev/tty 2>/dev/null
else
	# --- Local: audible cue + desktop banner (with click-to-focus on iTerm). ---
	afplay "$SOUND" >/dev/null 2>&1 &   # backgrounded so it never delays the banner

	guid="${ITERM_SESSION_ID##*:}"      # iTerm session GUID (used for click-to-focus)

	# Map the current terminal to its bundle id (for foregrounding non-iTerm apps).
	case "$TERM_PROGRAM" in
		iTerm.app)      bundle="com.googlecode.iterm2" ;;
		Apple_Terminal) bundle="com.apple.Terminal" ;;
		ghostty)        bundle="com.mitchellh.ghostty" ;;
		WezTerm)        bundle="com.github.wez.wezterm" ;;
		vscode)         bundle="com.microsoft.VSCode" ;;
		*)              bundle="" ;;
	esac

	if command -v terminal-notifier >/dev/null 2>&1; then
		set -- -title "Claude: $project" -subtitle "$label" -message "$message" -group "claude-$session_id"
		if [ "$TERM_PROGRAM" = "iTerm.app" ] && [ -n "$guid" ] && [ -f "$FOCUS_SCRIPT" ]; then
			# Click the banner -> jump straight to the waiting iTerm tab.
			set -- "$@" -execute "osascript '$FOCUS_SCRIPT' '$guid'"
		elif [ -n "$bundle" ]; then
			# Other terminals: click just brings the app forward.
			set -- "$@" -activate "$bundle"
		fi
		terminal-notifier "$@" >/dev/null 2>&1
	else
		# terminal-notifier not installed: plain banner via osascript.
		osascript -e "display notification \"$message\" with title \"Claude: $project\" subtitle \"$label\"" >/dev/null 2>&1
	fi
fi

# Small debug log.
log_line "Claude: $project | $label | $message"
exit 0
