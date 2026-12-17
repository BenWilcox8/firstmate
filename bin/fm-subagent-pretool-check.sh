#!/usr/bin/env bash
# PreToolUse guard against primary-session delegation outside the fleet.
#
# A firstmate primary that delegates through a harness's own delegation,
# scheduling, or background-work tool creates work with no `state/<id>.meta` and
# no `data/<id>/brief.md`. Only `bin/fm-spawn.sh` writes that metadata, and
# untracked project work contributes nothing to the in-flight branch of
# bin/fm-supervision-lib.sh or bin/fm-turnend-guard.sh. So such work is not
# merely unsupervised: absent an independent X-mode need, it makes the whole
# guard stack structurally inert, and it dies with the primary session instead
# of living in its own backend session.
#
# This scoped PreToolUse guard is the shipped mechanism.
# Claude primaries should also use an untracked per-home local
# `permissions.deny` list as hardening for known Claude delegation tools,
# because it removes them from the model's schema entirely.
# That deny list must not be tracked: it is Claude-only rather than
# harness-agnostic, and tracked project settings propagate into linked
# worktrees where they disarm legitimate crewmates.
# The tracked Claude matcher is deliberately `.*`: a stem-enumerating matcher
# would reintroduce the fail-open-by-enumeration problem this guard exists to
# solve, because any future tool name outside the matcher would never reach this
# script.
# This script is therefore the single owner of classification.
# It matches a delegation-SHAPED tool name rather than a fixed list, so a future
# tool that ships before anyone updates a local deny list is still refused.
#
# The guard is narrow by design. It classifies ONE thing: the shape of the tool
# name. It makes no judgment about whether the work should be delegated at all,
# which is a reasoning boundary no tool-shape hook can enforce.
# See docs/subagent-guard.md for the complete contract and validation record.
#
# In-session subagents are the one delegation-shaped tool a supervisor home may
# turn on. When the home's config/subagents reads "on" and no
# config/subagents-off is present, Claude Code's subagent tool (`Agent`) is
# allowed on a payload Claude itself delivered, unless the call asks for
# worktree or remote isolation, which would give it a workspace or a life
# outside this session. Every other delegation-shaped tool keeps the deny.
# docs/configuration.md "In-session subagents" owns the setting.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-subagent-pretool-check.sh
#   bin/fm-subagent-pretool-check.sh --tool '<tool-name>'
#
# Stdin mode extracts .tool_name for Claude and Codex, or .toolName for Grok.
# CLI mode is for adapters that already hold the tool name (OpenCode, Pi).
#
# Exit/output contract (identical shape to bin/fm-cd-pretool-check.sh):
#   ALLOW - exit 0 and no output.
#   DENY - exit 2, a Claude-shaped deny object on stderr, and a Grok-shaped
#          deny object on stdout unless --claude was supplied.
#   INERT - not a genuine primary home (a crewmate/scout task worktree or a
#           non-firstmate repo): exit 0 with no output, exactly like ALLOW.
#   SUBAGENTS - the home's in-session subagent setting is on and the call is
#           Claude's `Agent` tool without isolation: exit 0 with no output.
#   ESCAPE - FM_ALLOW_SUBAGENT=1 in the environment allows deliberately.
#   FAIL OPEN - malformed or empty stdin, or missing jq for stdin transport.
#
# Claude requires stdout to remain empty on deny.
# Codex blocks on exit 2 and displays stderr.
# Grok consumes the stdout decision object.
# OpenCode and Pi consume exit 2 plus stderr.
set -u

# Lowercase substrings that mark a tool name as delegation-shaped: it creates
# work, an agent, a schedule, or an isolated workspace that firstmate would not
# know about. This list is the single owner of the shipped classification.
DELEGATION_STEMS='agent subagent task workflow cron schedul worktree delegate spawn dispatch handoff remote sendmessage monitor'

# Exact lowercase tool names that match a stem above but only OBSERVE or STOP
# work that already exists. Reading or ending unaccounted work is not creating
# it, and denying these would strand already-running work with no way to inspect
# or end it. A local Claude deny list may still remove these from the
# schema; this shipped guard deliberately stays narrower so it can never be the
# reason a runaway task cannot be stopped.
OBSERVE_ONLY_TOOLS='taskoutput taskstop taskget tasklist cronlist bashoutput killshell managesubagents managetask'

# Exact lowercase tool names that match a stem above but create no RUNNABLE
# work. These write only the harness's session-local todo list, which has no
# executor: it spawns no agent, allocates no worktree, registers no schedule,
# and starts nothing that could outlive the session or escape a firstmate
# guard. Denying them stops the primary tracking its own plan while granting no
# delegation power, and the deny text would tell it to run bin/fm-brief.sh for a
# todo entry, so the stem match here is a false positive rather than a policy.
# This is a separate list from OBSERVE_ONLY_TOOLS on purpose: these tools WRITE,
# so folding them into a list documented as observe-or-stop would make that
# contract untrue. Both lists are exact-name, never substring, so neither can
# widen by accident.
PLAN_ONLY_TOOLS='taskcreate taskupdate'

# Exact lowercase tool names of Claude Code's in-session subagent tool, which a
# home's config/subagents setting can allow. Claude Code 2.1.217 and 2.1.352
# deliver it to PreToolUse as `Agent`. The legacy name `Task` stays out on
# purpose: that exact name is generic across harnesses (omp ships a built-in
# `task` delegation tool), and an allowance must never reach a tool whose
# lifecycle was not verified. The list is exact-name, never substring.
SUBAGENT_TOOLS='agent'

TOOL=""
PAYLOAD=""
TOOL_SET=0
CLAUDE_MODE=0
AGY_MODE=0

usage() {
  cat <<'EOF'
Usage: fm-subagent-pretool-check.sh [--tool <tool-name>] [--claude|--agy]

With no --tool, reads a PreToolUse-style JSON payload on stdin (Claude/Codex
tool_name, Grok toolName, or Antigravity toolCall.name).
Denies a delegation-SHAPED tool name in a genuine primary home.
Claude primaries may also add an untracked per-home permissions.deny list that
removes known delegation tools from the model schema before this hook is needed.
Do not ship that Claude-only list in tracked project settings, because linked
worktrees inherit it and legitimate crewmates would lose their delegation tools.
This hook remains as the shipped guard for future delegation-shaped names
outside any local fixed list.
Fires only in a genuine firstmate primary or secondmate home; it is a silent
no-op in a crewmate/scout task worktree or any non-firstmate repo, where a
worker using delegation tools is legitimate.
In-session subagents: when the home's config/subagents reads "on" and no
config/subagents-off is present, Claude's Agent tool is allowed on a
Claude-delivered payload (--claude, stdin) unless it asks for worktree or
remote isolation. docs/configuration.md "In-session subagents" owns the setting.
Exits 0 to allow and 2 to deny, naming the real crewmate dispatch path instead.
With --agy, exits 0 on deny and emits a JSON decision object on stdout.
Set FM_ALLOW_SUBAGENT=1 in the session environment to allow every
delegation-shaped tool deliberately.
Malformed transport fails open.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tool)
      [ "$#" -gt 1 ] || { echo "error: --tool requires a value" >&2; exit 2; }
      TOOL=$2
      TOOL_SET=1
      shift 2
      ;;
    --tool=*)
      TOOL=${1#--tool=}
      TOOL_SET=1
      shift
      ;;
    --claude)
      CLAUDE_MODE=1
      shift
      ;;
    --agy)
      AGY_MODE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "$TOOL_SET" -eq 0 ]; then
  PAYLOAD=$(cat 2>/dev/null || true)
  [ -n "$PAYLOAD" ] || exit 0
  command -v jq >/dev/null 2>&1 || exit 0
  TOOL=$(printf '%s' "$PAYLOAD" | jq -r '(.toolCall.name // .tool_name // .toolName // empty)' 2>/dev/null) || exit 0
fi

[ -n "$TOOL" ] || exit 0

LC_ALL=C NORMALIZED=$(printf '%s' "$TOOL" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')

# An MCP tool belongs to an external integration, not to the harness's own
# delegation surface, and its name is chosen by that server. Never classify one
# here: an MCP server with a task or agent noun in a tool name is common and
# blocking it would be a false positive with no bearing on fleet dispatch.
case "$TOOL" in
  mcp__*) exit 0 ;;
esac

for allowed in $OBSERVE_ONLY_TOOLS $PLAN_ONLY_TOOLS; do
  [ "$NORMALIZED" != "$allowed" ] || exit 0
done

MATCHED=""
for stem in $DELEGATION_STEMS; do
  case "$NORMALIZED" in
    *"$stem"*) MATCHED=$stem; break ;;
  esac
done
[ -n "$MATCHED" ] || exit 0

# The whole-guard escape hatch. It releases every delegation-shaped tool, so it
# is an environment variable rather than a flag or a state file: it must be set
# when the session is launched, which makes a genuinely intended use possible
# and an accidental one impossible, because no in-session tool call can set it
# for the call that follows. The narrower in-session subagent setting below is
# a config file because it releases only a tool whose work dies with the
# session.
[ "${FM_ALLOW_SUBAGENT:-}" != "1" ] || exit 0

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}

# Scope to a genuine primary home, exactly as the session-start nudge and the
# turn-end guard do. fm_primary_scope_matches accepts a plain checkout or a
# marked secondmate home - both operate a fleet and must dispatch through it -
# and rejects a linked task worktree, which is the shape bin/fm-spawn.sh always
# hands a crewmate. A crewmate using delegation tools inside its own task
# worktree is legitimate and stays allowed. Any failure to confirm the home is
# inert (exit 0), never a block, so a broken environment never denies a call.
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# Name the dedicated scout entry point only when this home carries it; degrade
# to the two-step brief-then-spawn path when it does not, rather than naming a
# script that is not there.
if [ -f "$FM_ROOT/bin/fm-scout.sh" ]; then
  ROUTE='first classify the work under the AGENTS.md intake contract: work already classified as a scout goes to bin/fm-scout.sh "<question>" [project], while authorized ship work and its bounded research go to bin/fm-brief.sh then bin/fm-spawn.sh'
else
  ROUTE='first classify the work under the AGENTS.md intake contract, then use bin/fm-brief.sh followed by bin/fm-spawn.sh for dispatched work'
fi

REASON="[subagent-dispatch] a supervisor home dispatches durable work through the fleet, not through the harness's own delegation, scheduling, or worktree tools: work started that way has no durable fleet record, leaves every firstmate guard inert, and dies with this session. Instead, $ROUTE (blocked tool: $TOOL, delegation-shaped on \"$MATCHED\"). In-session subagents through Claude's Agent tool follow this home's config/subagents setting instead (docs/configuration.md \"In-session subagents\"). Launch the session with FM_ALLOW_SUBAGENT=1 for a deliberate exception."

# The home's in-session subagent setting. It is on only when config/subagents
# holds exactly "on" (surrounding whitespace aside) and no home-local
# config/subagents-off is present. Every other state, including an absent or
# unreadable file, is off, so the deny stands.
SUBAGENTS_OFF_WHY=''
subagents_setting_on() {
  local value
  if [ -e "$CONFIG/subagents-off" ] || [ -L "$CONFIG/subagents-off" ]; then
    SUBAGENTS_OFF_WHY='this home opts out with config/subagents-off'
    return 1
  fi
  value=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$CONFIG/subagents" 2>/dev/null) || value=''
  if [ "$value" != on ]; then
    SUBAGENTS_OFF_WHY='config/subagents does not read "on"'
    return 1
  fi
}

# True only for a payload Claude Code itself delivered: the tracked Claude entry
# (--claude) reading stdin, from no foreign host that also loads the tracked
# Claude settings. Grok marks its hook processes in the environment (the same
# two markers the other tracked Claude entries check), Cursor stamps
# cursor_version into the payload (bin/fm-hook-host-lib.sh), and pi-code stamps
# a transcript under /.pi/ (docs/turnend-guard.md). Their delegation tools are
# not verified as session-bound, so any doubt keeps the deny.
claude_delivered_payload() {
  [ "$CLAUDE_MODE" -eq 1 ] && [ "$TOOL_SET" -eq 0 ] || return 1
  [ -z "${GROK_AGENT:-}${GROK_HOOK_EVENT:-}" ] || return 1
  # shellcheck source=bin/fm-hook-host-lib.sh
  . "$SCRIPT_DIR/fm-hook-host-lib.sh" || return 1
  ! fm_hook_payload_is_foreign_host "$PAYLOAD" || return 1
  printf '%s' "$PAYLOAD" | jq -e '(.transcript_path // "") | type == "string" and contains("/.pi/") | not' >/dev/null 2>&1
}

for name in $SUBAGENT_TOOLS; do
  [ "$NORMALIZED" = "$name" ] || continue
  if ! subagents_setting_on; then
    REASON="[subagent-dispatch] in-session subagents are off in this home: $SUBAGENTS_OFF_WHY. That setting is the captain's (docs/configuration.md \"In-session subagents\"), so do not change it without the captain's word. Do this work in the session yourself, or for work that must outlive the session, own a worktree, or deliver a change, $ROUTE (blocked tool: $TOOL)."
  elif claude_delivered_payload; then
    # Worktree isolation gives the subagent its own workspace and remote
    # isolation runs it outside this session; both are fleet work. Any other
    # non-empty value is unknown, so it keeps the deny too.
    ISOLATION=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.isolation // empty | if type == "string" then . else tojson end' 2>/dev/null) || ISOLATION='unreadable'
    [ -n "$ISOLATION" ] || exit 0
    REASON="[subagent-dispatch] in-session subagents are on in this home, but a supervisor's subagent must stay inside this session: isolation \"$ISOLATION\" gives it its own worktree or a life outside the session, which only fleet dispatch may start. Run the subagent without isolation, or for durable work $ROUTE (blocked tool: $TOOL)."
  fi
done

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

ESCAPED=$(json_escape "$REASON")
if [ "$AGY_MODE" -eq 1 ]; then
  if command -v jq >/dev/null 2>&1; then
    jq -cn --arg r "$REASON" '{decision:"deny",reason:$r}'
  else
    printf '{"decision":"deny","reason":"%s"}\n' "$ESCAPED"
  fi
  exit 0
fi
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$ESCAPED" >&2
[ "$CLAUDE_MODE" -eq 1 ] || printf '{"decision":"deny","reason":"%s"}\n' "$ESCAPED"
exit 2
