#!/usr/bin/env bash
#
# Claude Code agent-team quiescence tracker.
#
# In-process agent-team teammates (CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS) are
# invisible to notify.sh's two existing background-work checks: they run
# inside the lead session's own process (no OS child for pgrep, no entry in
# `claude agents --json`), and the Agent call that spawns them resolves
# immediately (no unresolved tool_use in the transcript). Worse, a teammate
# finishing does NOT re-arm the runtime's idle_prompt notification - only a
# real user prompt does - so "suppress and wait for the next idle_prompt"
# would mean no alert at all. Verified live 2026-07-30 on 2.1.212/2.1.220.
#
# This script is wired to four hook events and maintains per-session state so
# that (a) notify.sh can suppress an idle_prompt while the team is still
# working, and (b) the alert notify.sh withheld is delivered once the whole
# team settles. "Settled" is distributed-termination detection: every
# teammate idle AND every team inbox empty (a non-empty inbox is a message in
# flight that is about to wake somebody) AND no fresh transcript writes.
#
# Events (wired in settings.json, all pointing here):
#   SubagentStart    - a teammate spawned OR woke from idle (verified: this
#                      re-fires on message wake). Mark it active. This is the
#                      only observable signal for wake-from-idle; without it,
#                      a woken teammate sitting in a long tool call looks
#                      idle-and-stale on every other signal.
#   TeammateIdle     - a teammate settled. Clear its active marker, then run
#                      the quiescence checker.
#   Stop             - the lead's turn ended (fires for teammate-message
#                      -triggered turns too, unlike idle_prompt). Record
#                      "lead is waiting", then run the checker.
#   UserPromptSubmit - the human is at the keyboard: clear the waiting /
#                      suppressed / alerted markers so the cycle can restart.
#                      Ignores <task-notification> deliveries, which fire
#                      this event too but are not human input.
#
# State: ~/.claude/hook-state/<session_id>/
#   active/<name>  - marker while teammate <name> is active
#   team           - team name (recorded from TeammateIdle payloads)
#   lead-waiting   - lead turn ended, session is waiting on the human
#   suppressed     - notify.sh withheld an idle_prompt because of team
#                    activity; the checker only ever alerts when this is set,
#                    so normal (team-less or already-quiet) sessions keep the
#                    runtime's own 60s idle timing and notify.sh's delivery.
#   alerted        - an alert already fired for this waiting period (either
#                    path); prevents duplicates until the human returns.
#   alert-lock/    - mkdir-based claim so concurrent checker instances
#                    (Stop and TeammateIdle can land in the same second)
#                    cannot double-fire.
#
# The checker's firing sequence is: claim lock -> re-verify after a 0.5s
# settle sleep -> alert via notify.sh (type "team_settled"). The sleep closes
# the one measured race (~10-100ms): a message drained from an inbox whose
# recipient's SubagentStart hasn't landed yet. It runs at most once per
# quiescence episode, never in a hot path.
#
# Lives in the dotfiles castle, symlinked to ~/.claude/hooks/.

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

STATE_ROOT="$HOME/.claude/hook-state"
LOG="/tmp/claude-notifications.log"
STALE_SECS=2          # transcript quiet-window for "no fresh writes"
SETTLE_SLEEP=0.5      # re-verify delay after first quiescence pass
LOCK_STALE_SECS=60    # reclaim an alert-lock left by a crashed instance

log_line() {
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "team-quiescence: $1" >> "$LOG"
}

input=$(cat)
event=$(printf '%s' "$input" | jq -r '.hook_event_name // ""')
sid=$(printf '%s' "$input" | jq -r '.session_id // ""')
[ -z "$sid" ] && exit 0
state="$STATE_ROOT/$sid"

# Age of a file's last modification in whole seconds (BSD stat).
file_age() {
	local m
	m=$(stat -f %m "$1" 2>/dev/null) || return 1
	echo $(( $(date +%s) - m ))
}

# Resolve this session's team name: prefer what TeammateIdle told us, else
# scan the session's subagent metadata (teammate metas carry teamName).
team_name() {
	local t meta
	t=$(cat "$state/team" 2>/dev/null)
	if [ -z "$t" ]; then
		for meta in "$HOME/.claude/projects/"*/"$sid"/subagents/agent-*.meta.json; do
			[ -e "$meta" ] || continue
			t=$(jq -r 'select(.taskKind == "in_process_teammate") | .teamName // empty' "$meta" 2>/dev/null)
			[ -n "$t" ] && break
		done
	fi
	printf '%s' "$t"
}

# Quiescence predicate. $1 = teammate name to exempt (its own idle event
# triggered this check), $2 = 1 to exempt the lead transcript (Stop
# triggered this check, so the lead just wrote by definition).
# Returns 0 iff the team is settled and the lead is waiting on the human.
quiescent() {
	local exempt="$1" lead_exempt="$2" team m name f j age
	[ -f "$state/lead-waiting" ] || return 1

	team=$(team_name)
	[ -z "$team" ] && return 1   # no team -> not this machinery's business

	# Every teammate idle. Self-heal: a marker whose teammate is no longer a
	# team member (killed mid-work, or the whole team dir cleaned up on
	# shutdown) would otherwise suppress alerts forever - drop it.
	for m in "$state/active/"*; do
		[ -e "$m" ] || continue
		name=$(basename "$m")
		if [ -f "$HOME/.claude/teams/$team/config.json" ] \
			&& jq -e --arg n "$name" '.members[] | select(.name == $n)' \
				"$HOME/.claude/teams/$team/config.json" >/dev/null 2>&1; then
			return 1   # genuinely active teammate
		fi
		rm -f "$m"     # stale marker: not a live member anymore
	done

	# Every inbox empty - a queued message is work in flight. (The team dir
	# disappearing entirely means all teammates shut down: vacuously empty.)
	for f in "$HOME/.claude/teams/$team/inboxes/"*.json; do
		[ -e "$f" ] || continue
		[ "$(tr -d ' \n\t\r' < "$f")" = "[]" ] || return 1
	done

	# No fresh transcript writes (belt-and-suspenders for any missed event).
	# The triggering teammate's transcript is always fresh - the event we're
	# reacting to IS its final write - so it is exempt.
	for j in "$HOME/.claude/projects/"*/"$sid"/subagents/agent-*.jsonl; do
		[ -e "$j" ] || continue
		case "$j" in */agent-a"$exempt"-*.jsonl) [ -n "$exempt" ] && continue ;; esac
		age=$(file_age "$j") || continue
		[ "$age" -ge "$STALE_SECS" ] || return 1
	done

	# Lead transcript quiet too: a teammate's report may have just woken the
	# lead, whose lead-waiting marker is then stale - its turn will end with
	# a Stop that re-runs this checker.
	if [ "$lead_exempt" != "1" ]; then
		local lt
		lt=$(printf '%s' "$input" | jq -r '.transcript_path // ""')
		if [ -n "$lt" ] && [ -f "$lt" ]; then
			age=$(file_age "$lt") || age=$STALE_SECS
			[ "$age" -ge "$STALE_SECS" ] || return 1
		fi
	fi

	# No live OS children either (mirrors notify.sh's first check, same
	# exclusions): the "suppressed" marker may have been set while BOTH a
	# teammate and e.g. a Monitor were running; the teammate settling doesn't
	# mean the Monitor is done, and alerting past it would break notify.sh's
	# contract. When that work finishes, its task-notification starts a lead
	# turn whose Stop re-runs this checker. Only reached in the deferred-
	# alert slow path, so the `claude` CLI cost is fine.
	local pid child cmd exe
	pid=$(claude agents --json --all 2>/dev/null \
		| jq -r --arg sid "$sid" '.[] | select(.sessionId == $sid) | .pid // empty' 2>/dev/null)
	if [ -n "$pid" ]; then
		for child in $(pgrep -P "$pid" 2>/dev/null); do
			cmd=$(ps -o command= -p "$child" 2>/dev/null)
			[ -z "$cmd" ] && continue
			exe="${cmd%% *}"
			case "$exe" in
				claude|*/claude|*/claude/versions/*|caffeinate|*/caffeinate) continue ;;
			esac
			return 1
		done
	fi
	return 0
}

run_checker() {
	local exempt="$1" lead_exempt="$2"
	[ -d "$state" ] || return 0
	[ -f "$state/alerted" ] && return 0
	# Only deliver an alert notify.sh explicitly deferred; otherwise the
	# runtime's own idle_prompt (60s) timing stays authoritative.
	[ -f "$state/suppressed" ] || return 0
	quiescent "$exempt" "$lead_exempt" || return 0

	# Claim the alert (concurrent Stop + TeammateIdle checkers). Reclaim a
	# lock a crashed instance left behind.
	if [ -d "$state/alert-lock" ]; then
		local lage
		lage=$(file_age "$state/alert-lock") || lage=0
		[ "$lage" -ge "$LOCK_STALE_SECS" ] && rm -rf "$state/alert-lock"
	fi
	mkdir "$state/alert-lock" 2>/dev/null || return 0

	sleep "$SETTLE_SLEEP"
	if quiescent "$exempt" "$lead_exempt"; then
		touch "$state/alerted"
		rm -rf "$state/alert-lock"
		local cwd tp
		cwd=$(printf '%s' "$input" | jq -r '.cwd // ""')
		tp=$(printf '%s' "$input" | jq -r '.transcript_path // ""')
		log_line "team settled, delivering deferred alert (session $sid, trigger $event)"
		jq -n --arg sid "$sid" --arg cwd "$cwd" --arg tp "$tp" \
			'{notification_type: "team_settled",
			  message: "Agent team settled — waiting for your input",
			  session_id: $sid, cwd: $cwd, transcript_path: $tp}' \
			| bash "$HOME/.claude/hooks/notify.sh"
	else
		rm -rf "$state/alert-lock"
	fi
}

case "$event" in
	SubagentStart)
		# Teammates carry their name as agent_type AND embedded in agent_id
		# ("a<name>-<hash>"); the TUI's anonymous utility subagents and plain
		# background subagents don't match and are ignored.
		atype=$(printf '%s' "$input" | jq -r '.agent_type // ""')
		aid=$(printf '%s' "$input" | jq -r '.agent_id // ""')
		if [ -n "$atype" ] && [ "${aid#a$atype-}" != "$aid" ]; then
			mkdir -p "$state/active"
			touch "$state/active/$atype"
		fi
		;;
	TeammateIdle)
		name=$(printf '%s' "$input" | jq -r '.teammate_name // ""')
		team=$(printf '%s' "$input" | jq -r '.team_name // ""')
		mkdir -p "$state"
		[ -n "$team" ] && printf '%s' "$team" > "$state/team"
		[ -n "$name" ] && rm -f "$state/active/$name"
		run_checker "$name" 0
		;;
	Stop)
		mkdir -p "$state"
		touch "$state/lead-waiting"
		run_checker "" 1
		;;
	UserPromptSubmit)
		# Task notifications fire this event too; only a human prompt should
		# reset the alert cycle.
		first=$(printf '%s' "$input" | jq -r '.prompt // ""' | head -c 20)
		case "$first" in "<task-notification"*) exit 0 ;; esac
		rm -f "$state/lead-waiting" "$state/suppressed" "$state/alerted"
		# Opportunistic cleanup of long-dead sessions' state.
		find "$STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime +7 \
			-exec rm -rf {} + 2>/dev/null
		;;
esac
exit 0
