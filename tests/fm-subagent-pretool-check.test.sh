#!/usr/bin/env bash
# Behavior tests for the primary-session delegation-shape guard: the tracked
# hook registration, shared settings boundary, and PreToolUse classifier.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-subagent-pretool-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-subagent-pretool-tests)
PRIMARY="$TMP_ROOT/primary"
STATE="$PRIMARY/state"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"

mkdir -p "$PRIMARY/bin" "$STATE"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q

BRIEF_ONLY_ROUTE='first classify the work under the AGENTS.md intake contract, then use bin/fm-brief.sh followed by bin/fm-spawn.sh for dispatched work'
SCOUT_ROUTE='first classify the work under the AGENTS.md intake contract: work already classified as a scout goes to bin/fm-scout.sh "<question>" [project], while authorized ship work and its bounded research go to bin/fm-brief.sh then bin/fm-spawn.sh'

# Every delegation, scheduling, worktree, and task-tracking tool Claude Code
# 2.1.217 offered a primary session in the observed baseline.
# This inventory is shape-classification coverage for the shipped guard and the
# recommended local Claude deny-list hardening list, but tracked settings must
# not ship that Claude-only permissions layer.
DELEGATION_TOOLS='Task Agent Workflow RemoteTrigger Monitor ScheduleWakeup SendMessage EnterWorktree ExitWorktree CronCreate CronDelete CronList TaskCreate TaskGet TaskList TaskUpdate TaskStop TaskOutput'

# Tools that must stay available: denying these would break ordinary work.
PRESERVED_TOOLS='Bash Edit Read Write Skill ToolSearch WebFetch WebSearch NotebookEdit ReportFindings DesignSync PushNotification'

# Session-local todo-list tools. They match a delegation stem but create no
# runnable work, so the guard's plan-only exclusion must allow them.
PLAN_ONLY_TOOLS='TaskCreate TaskUpdate'

# Names the plan-only exclusion must NOT release. Five of them contain a
# plan-only name as a substring and would be let through by a substring rather
# than exact-name match; bare Task is what a shortened entry of "task" would
# release. Together they make the exact-name contract testable instead of
# assumed.
PLAN_ONLY_NEAR_MISSES='TaskCreateAgent TaskCreateWorktree TaskUpdateAgent RemoteTaskCreate Task TaskCreator'

run_tool() {
  local tool=$1 rc=0
  shift
  : > "$OUT"
  : > "$ERR"
  env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" "$@" \
    "$CHECK" --claude --tool "$tool" > "$OUT" 2> "$ERR" || rc=$?
  return "$rc"
}

expect_allow() {
  local label=$1 tool=$2 rc=0
  shift 2
  run_tool "$tool" "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "$label ($tool) must allow, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$label ($tool) allow wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label ($tool) allow wrote stderr: $(cat "$ERR")"
}

expect_deny() {
  local label=$1 tool=$2 rc=0
  run_tool "$tool" || rc=$?
  [ "$rc" -eq 2 ] || fail "$label ($tool) must deny with exit 2, got $rc"
  [ ! -s "$OUT" ] || fail "$label ($tool) deny wrote stdout: $(cat "$OUT")"
  jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and .hookSpecificOutput.permissionDecision == "deny"' "$ERR" >/dev/null 2>&1 \
    || fail "$label ($tool) deny omitted Claude's permission decision: $(cat "$ERR")"
  jq -e --arg tool "$tool" '.systemMessage | startswith("[subagent-dispatch]") and contains("blocked tool: " + $tool)' "$ERR" >/dev/null 2>&1 \
    || fail "$label ($tool) deny message lost its code or tool name: $(jq -r '.systemMessage' "$ERR")"
}

# ---------------------------------------------------------------------------
# Delegation-shape PreToolUse guard.
# ---------------------------------------------------------------------------

test_guard_denies_every_currently_known_delegation_tool() {
  local tool
  for tool in $DELEGATION_TOOLS; do
    case "$tool" in
      TaskOutput|TaskStop|TaskGet|TaskList|CronList) continue ;;
      TaskCreate|TaskUpdate) continue ;;
    esac
    expect_deny "known delegation tool" "$tool"
  done
  pass "the guard independently denies every work-creating delegation tool by shape"
}

test_guard_denies_hypothetical_future_tools() {
  # A fixed deny list is fail-open against tools that do not exist yet.
  # None of these names is on any list.
  local tool
  for tool in SubagentCreate SpawnWorker DelegateTask AgentPool WorkflowRun \
              ScheduleJob CronSchedule CreateWorktree DispatchAgent TaskHandoff \
              RemoteExec BackgroundAgent; do
    expect_deny "future delegation tool" "$tool"
  done
  pass "the guard denies delegation-shaped tools that no deny list knows about yet"
}

test_guard_allows_ordinary_and_observe_only_tools() {
  local tool
  for tool in $PRESERVED_TOOLS; do
    expect_allow "ordinary tool" "$tool"
  done
  # Observing or stopping work that already exists is not creating unaccounted
  # work, and blocking it would strand a runaway task with no way to end it.
  for tool in TaskOutput TaskStop TaskGet TaskList CronList BashOutput KillShell; do
    expect_allow "observe-or-stop tool" "$tool"
  done
  pass "the guard leaves ordinary tools and observe-or-stop operations alone"
}

test_guard_allows_session_local_todo_tools() {
  # These write, so they are not observe-or-stop, but what they write is the
  # harness's session-local todo list: no executor, no agent, no worktree, no
  # schedule, nothing that outlives the session. Denying them stops the primary
  # tracking its own plan and grants no delegation power in exchange.
  local tool
  for tool in $PLAN_ONLY_TOOLS; do
    expect_allow "session-local todo tool" "$tool"
  done
  pass "the guard leaves the session-local todo list alone"
}

test_plan_only_exclusion_is_exact_name() {
  # The plan-only exclusion must never widen by substring or by a shorter stem.
  # Every name here would be released by such a widening and must stay denied.
  local tool
  for tool in $PLAN_ONLY_NEAR_MISSES; do
    expect_deny "plan-only near miss" "$tool"
  done
  pass "the plan-only exclusion releases exactly two names and nothing that merely contains them"
}

test_guard_never_classifies_mcp_tools() {
  # An MCP server names its own tools; a task or agent noun there is common and
  # has nothing to do with fleet dispatch.
  local tool
  for tool in mcp__linear__list_issues mcp__tracker__create_task \
              mcp__acme__spawn_agent mcp__slack__slack_send_message; do
    expect_allow "MCP tool" "$tool"
  done
  pass "MCP tool names are never classified as harness delegation"
}

test_deny_message_defers_to_intake_classification() {
  local actual
  printf '#!/usr/bin/env bash\n' > "$PRIMARY/bin/fm-scout.sh"
  run_tool Agent && fail "scout-present case must still deny"
  actual=$(jq -r '.systemMessage' "$ERR")
  case "$actual" in
    *"$SCOUT_ROUTE"*) ;;
    *) fail "deny must reserve bin/fm-scout.sh for classified scout work: $actual" ;;
  esac
  case "$actual" in
    *'investigation or diagnosis goes to bin/fm-scout.sh'*) fail "deny must not classify all investigation or diagnosis as scout work: $actual" ;;
  esac
  rm -f "$PRIMARY/bin/fm-scout.sh"
  run_tool Agent && fail "scout-absent case must still deny"
  actual=$(jq -r '.systemMessage' "$ERR")
  case "$actual" in
    *"$BRIEF_ONLY_ROUTE"*) ;;
    *) fail "deny must degrade to brief-then-spawn when fm-scout.sh is absent: $actual" ;;
  esac
  pass "deny defers to intake classification and degrades gracefully without fm-scout.sh"
}

test_escape_hatch_allows_deliberate_use() {
  local rc value
  expect_allow "escape hatch set" Agent FM_ALLOW_SUBAGENT=1
  expect_deny "escape hatch unset" Agent
  for value in '' 0 yes true 11; do
    rc=0
    run_tool Agent "FM_ALLOW_SUBAGENT=$value" || rc=$?
    [ "$rc" -eq 2 ] || fail "FM_ALLOW_SUBAGENT='$value' must not release the guard, got exit $rc"
  done
  pass "the single documented escape hatch releases the guard only on the exact opt-in value"
}

test_task_worktree_and_non_firstmate_repo_are_inert() {
  local child="$TMP_ROOT/child" plain="$TMP_ROOT/plain" rc=0
  git -C "$PRIMARY" config user.name fixture
  git -C "$PRIMARY" config user.email fixture@example.test
  git -C "$PRIMARY" add AGENTS.md
  git -C "$PRIMARY" commit -qm fixture
  git -C "$PRIMARY" worktree add -q -b fixture-child "$child"
  mkdir -p "$child/bin" "$child/state"
  printf '# fixture\n' > "$child/AGENTS.md"
  : > "$OUT"
  : > "$ERR"
  FM_ROOT_OVERRIDE="$child" FM_HOME="$child" FM_STATE_OVERRIDE="$child/state" \
    "$CHECK" --claude --tool Agent > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "a crewmate task worktree must be out of scope, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "task-worktree no-op wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "task-worktree no-op wrote stderr: $(cat "$ERR")"

  mkdir -p "$plain/bin"
  git -C "$plain" init -q
  rc=0
  FM_ROOT_OVERRIDE="$plain" FM_HOME="$plain" FM_STATE_OVERRIDE="$plain/state" \
    "$CHECK" --claude --tool Agent > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "a non-firstmate repo must be out of scope, got exit $rc"
  pass "the guard is inert in a crewmate task worktree and in a non-firstmate repo"
}

test_secondmate_home_is_in_scope() {
  local second="$TMP_ROOT/second" rc=0
  git -C "$PRIMARY" worktree add -q -b fixture-second "$second"
  mkdir -p "$second/bin" "$second/state"
  printf '# fixture\n' > "$second/AGENTS.md"
  printf 'sm-fixture\n' > "$second/.fm-secondmate-home"
  FM_ROOT_OVERRIDE="$second" FM_HOME="$second" FM_STATE_OVERRIDE="$second/state" \
    "$CHECK" --claude --tool Agent > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "a marked secondmate home operates a fleet and must be guarded, got exit $rc"
  pass "a marked secondmate home is guarded even though it is a linked worktree"
}

test_stdin_transports_and_output_shapes() {
  local rc=0
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Agent","tool_input":{"prompt":"go"}}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "Claude-shaped stdin must deny, got exit $rc"
  [ ! -s "$OUT" ] || fail "Claude deny wrote stdout, which makes Claude ignore the deny: $(cat "$OUT")"

  rc=0
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"toolName":"Agent"}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "Grok-shaped stdin must deny, got exit $rc"
  jq -e '.decision == "deny" and (.reason | startswith("[subagent-dispatch]"))' "$OUT" >/dev/null 2>&1 \
    || fail "default deny mode must write a Grok decision object on stdout: $(cat "$OUT")"

  rc=0
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "Bash through stdin must allow, got exit $rc"
  [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "stdin allow wrote output"
  pass "both stdin transports classify correctly and Claude's deny keeps stdout empty"
}

test_malformed_transport_fails_open() {
  local rc payload
  for payload in '{not-json' '' '{}' '{"tool_name":null}'; do
    rc=0
    : > "$OUT"; : > "$ERR"
    printf '%s' "$payload" \
      | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
        "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
    [ "$rc" -eq 0 ] || fail "malformed transport must fail open, payload '$payload' gave exit $rc"
    [ ! -s "$OUT" ] || fail "fail-open path wrote stdout for payload '$payload'"
  done
  pass "malformed, empty, and tool-name-less payloads fail open rather than blocking every tool call"
}

test_missing_jq_stdin_transport_fails_open() {
  local fakebin="$TMP_ROOT/no-jq-bin" bash_bin cat_bin rc=0
  bash_bin=$(command -v bash) || fail "test needs bash to simulate the hook shebang"
  cat_bin=$(command -v cat) || fail "test needs cat to feed stdin without jq"
  mkdir -p "$fakebin"
  ln -sf "$bash_bin" "$fakebin/bash"
  ln -sf "$cat_bin" "$fakebin/cat"
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Agent"}' \
    | env PATH="$fakebin" FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "missing jq transport must fail open, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "missing jq fail-open path wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "missing jq fail-open path wrote stderr: $(cat "$ERR")"
  pass "missing jq for stdin transport fails open rather than denying every tool call"
}

# ---------------------------------------------------------------------------
# In-session subagent setting (config/subagents, config/subagents-off).
# ---------------------------------------------------------------------------

# A PreToolUse payload shaped as Claude Code 2.1.352 delivers it for the
# parent's own Agent call: tool_input carries description, prompt, model, and
# optionally run_in_background, and the transcript lives under .claude/.
CLAUDE_AGENT_PAYLOAD='{"hook_event_name":"PreToolUse","session_id":"s1","tool_name":"Agent","tool_input":{"description":"probe","prompt":"read the docs","model":"sonnet","run_in_background":true},"transcript_path":"/home/fixture/.claude/projects/p/s1.jsonl","cwd":"/home/fixture"}'

subagents_set() {  # <home> <value>
  mkdir -p "$1/config"
  printf '%s' "$2" > "$1/config/subagents"
}

subagents_clear() {  # <home>
  rm -rf "$1/config"
}

agent_payload_with() {  # <jq filter>
  printf '%s' "$CLAUDE_AGENT_PAYLOAD" | jq -c "$1"
}

# Runs the guard on a stdin payload in <home>. Grok's hook markers are cleared
# so a developer shell cannot change the verdict; a case sets them explicitly.
run_payload_in() {  # <home> <flags> <payload> [env assignments...]
  local home=$1 flags=$2 payload=$3 rc=0
  shift 3
  : > "$OUT"
  : > "$ERR"
  # shellcheck disable=SC2086 # flags is a deliberate word list
  printf '%s' "$payload" \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" "$@" "$CHECK" $flags > "$OUT" 2> "$ERR" || rc=$?
  return "$rc"
}

expect_payload_allow() {  # <label> <home> <flags> <payload> [env...]
  local label=$1 rc=0
  shift
  run_payload_in "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "$label must allow, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$label allow wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label allow wrote stderr: $(cat "$ERR")"
}

expect_payload_deny() {  # <label> <expected message text> <home> <payload> [env...]
  local label=$1 expected=$2 home=$3 payload=$4 rc=0 message
  shift 4
  run_payload_in "$home" --claude "$payload" "$@" || rc=$?
  [ "$rc" -eq 2 ] || fail "$label must deny with exit 2, got $rc"
  [ ! -s "$OUT" ] || fail "$label Claude deny wrote stdout: $(cat "$OUT")"
  message=$(jq -r '.systemMessage' "$ERR" 2>/dev/null) || fail "$label deny is not Claude JSON: $(cat "$ERR")"
  case "$message" in
    "[subagent-dispatch]"*) ;;
    *) fail "$label deny lost its code: $message" ;;
  esac
  case "$message" in
    *"$expected"*) ;;
    *) fail "$label deny must say '$expected': $message" ;;
  esac
}

test_subagents_off_by_default_denies_agent_and_names_the_setting() {
  local message
  subagents_clear "$PRIMARY"
  expect_payload_deny "absent setting" 'in-session subagents are off in this home: config/subagents does not read "on"' \
    "$PRIMARY" "$CLAUDE_AGENT_PAYLOAD"
  message=$(jq -r '.systemMessage' "$ERR")
  case "$message" in
    *'docs/configuration.md "In-session subagents"'*'without the captain'"'"'s word'*'(blocked tool: Agent)'*) ;;
    *) fail "the off deny must point at the setting's owner, keep it the captain's, and name the tool: $message" ;;
  esac
  case "$message" in
    *"$BRIEF_ONLY_ROUTE"*) ;;
    *) fail "the off deny must still name the fleet dispatch path for durable work: $message" ;;
  esac
  pass "with no setting the subagent tool stays denied, and the deny names the setting and the fleet path"
}

test_subagents_on_allows_claude_agent_calls() {
  local payload
  subagents_set "$PRIMARY" $'on\n'
  expect_payload_allow "setting on" "$PRIMARY" --claude "$CLAUDE_AGENT_PAYLOAD"
  subagents_set "$PRIMARY" $'  on \n\n'
  expect_payload_allow "setting on with surrounding whitespace" "$PRIMARY" --claude "$CLAUDE_AGENT_PAYLOAD"
  for payload in \
    "$(agent_payload_with 'del(.tool_input.run_in_background)')" \
    "$(agent_payload_with '.tool_input.isolation = null')" \
    "$(agent_payload_with '.tool_input.subagent_type = "fork"')" \
    "$(agent_payload_with '.agent_id = "a1" | .agent_type = "general-purpose"')"; do
    expect_payload_allow "setting on, payload $payload" "$PRIMARY" --claude "$payload"
  done
  subagents_clear "$PRIMARY"
  pass "with config/subagents on, Claude's Agent tool runs in a supervisor home"
}

test_subagents_setting_is_off_for_every_other_value() {
  local value
  for value in '' $'off\n' $'ON\n' $'yes\n' $'1\n' $'true\n' $'on off\n' $'on\noff\n'; do
    subagents_set "$PRIMARY" "$value"
    expect_payload_deny "setting value '$value'" 'config/subagents does not read "on"' \
      "$PRIMARY" "$CLAUDE_AGENT_PAYLOAD"
  done
  subagents_clear "$PRIMARY"
  mkdir -p "$PRIMARY/config/subagents"
  expect_payload_deny "setting path is a directory" 'config/subagents does not read "on"' \
    "$PRIMARY" "$CLAUDE_AGENT_PAYLOAD"
  subagents_clear "$PRIMARY"
  pass "only an exact on turns the setting on; every other value keeps the deny"
}

test_home_opt_out_wins_over_the_setting() {
  subagents_set "$PRIMARY" $'on\n'
  : > "$PRIMARY/config/subagents-off"
  expect_payload_deny "home opt-out" 'this home opts out with config/subagents-off' \
    "$PRIMARY" "$CLAUDE_AGENT_PAYLOAD"
  rm -f "$PRIMARY/config/subagents-off"
  ln -s "$PRIMARY/config/no-such-target" "$PRIMARY/config/subagents-off"
  expect_payload_deny "dangling opt-out link" 'this home opts out with config/subagents-off' \
    "$PRIMARY" "$CLAUDE_AGENT_PAYLOAD"
  rm -f "$PRIMARY/config/subagents-off"
  expect_payload_allow "opt-out removed" "$PRIMARY" --claude "$CLAUDE_AGENT_PAYLOAD"
  subagents_clear "$PRIMARY"
  pass "a home's config/subagents-off turns the feature off whatever config/subagents says"
}

test_subagents_on_still_denies_isolation() {
  local filter
  subagents_set "$PRIMARY" $'on\n'
  for filter in '.tool_input.isolation = "worktree"' '.tool_input.isolation = "remote"' \
                '.tool_input.isolation = "sandbox"' '.tool_input.isolation = true' \
                '.tool_input.isolation = {"kind":"worktree"}'; do
    expect_payload_deny "isolation ($filter)" 'a supervisor'"'"'s subagent must stay inside this session' \
      "$PRIMARY" "$(agent_payload_with "$filter")"
  done
  subagents_clear "$PRIMARY"
  pass "worktree, remote, and unknown isolation stay denied while the setting is on"
}

test_subagents_on_keeps_every_other_delegation_tool_denied() {
  local tool payload
  subagents_set "$PRIMARY" $'on\n'
  for tool in Task Workflow RemoteTrigger Monitor ScheduleWakeup SendMessage ListAgents \
              EnterWorktree ExitWorktree CronCreate CronDelete AgentPool SubagentCreate \
              SpawnWorker BackgroundAgent; do
    payload=$(agent_payload_with ".tool_name = \"$tool\"")
    expect_payload_deny "setting on, tool $tool" "(blocked tool: $tool, delegation-shaped" \
      "$PRIMARY" "$payload"
  done
  expect_deny "setting on, CLI transport carries no tool input" Agent
  subagents_clear "$PRIMARY"
  pass "the setting releases only the Agent tool; every other delegation-shaped tool keeps the deny"
}

test_subagents_allowance_is_claude_delivered_only() {
  local rc
  subagents_set "$PRIMARY" $'on\n'
  expect_payload_deny "Grok hook event marker" "(blocked tool: Agent, delegation-shaped" \
    "$PRIMARY" "$CLAUDE_AGENT_PAYLOAD" GROK_HOOK_EVENT=PreToolUse
  expect_payload_deny "Grok agent marker" "(blocked tool: Agent, delegation-shaped" \
    "$PRIMARY" "$CLAUDE_AGENT_PAYLOAD" GROK_AGENT=1
  expect_payload_deny "Cursor-delivered payload" "(blocked tool: Agent, delegation-shaped" \
    "$PRIMARY" "$(agent_payload_with '.cursor_version = "2026.08.11"')"
  expect_payload_deny "pi-code-delivered payload" "(blocked tool: Agent, delegation-shaped" \
    "$PRIMARY" "$(agent_payload_with '.transcript_path = "/home/fixture/.pi/sessions/s1.jsonl"')"

  rc=0
  run_payload_in "$PRIMARY" '' '{"toolName":"Agent"}' || rc=$?
  [ "$rc" -eq 2 ] || fail "Grok-shaped default-mode stdin must still deny Agent, got exit $rc"
  jq -e '.decision == "deny"' "$OUT" >/dev/null 2>&1 || fail "Grok deny object missing: $(cat "$OUT")"

  rc=0
  run_payload_in "$PRIMARY" --agy '{"toolCall":{"name":"Agent"}}' || rc=$?
  [ "$rc" -eq 0 ] || fail "--agy deny exits 0 with a decision object, got exit $rc"
  jq -e '.decision == "deny"' "$OUT" >/dev/null 2>&1 || fail "--agy must still deny Agent: $(cat "$OUT")"
  subagents_clear "$PRIMARY"
  pass "the allowance applies only to a payload Claude Code itself delivered"
}

test_crewmate_worktree_is_unchanged_by_the_setting() {
  # A crewmate runs this script from its own linked task worktree with FM_HOME
  # pointing at the supervising home. Neither that home's setting nor its
  # opt-out may change anything there: the guard stays inert.
  local child="$TMP_ROOT/child-setting" tool setup
  git -C "$PRIMARY" worktree add -q -b fixture-child-setting "$child"
  mkdir -p "$child/bin" "$child/state"
  printf '# fixture\n' > "$child/AGENTS.md"
  for setup in on opt-out absent; do
    subagents_clear "$PRIMARY"
    case "$setup" in
      on) subagents_set "$PRIMARY" $'on\n' ;;
      opt-out) subagents_set "$PRIMARY" $'on\n'; : > "$PRIMARY/config/subagents-off" ;;
    esac
    for tool in Agent Workflow EnterWorktree; do
      : > "$OUT"; : > "$ERR"
      agent_payload_with ".tool_name = \"$tool\" | .tool_input.isolation = \"worktree\"" \
        | env -u GROK_AGENT -u GROK_HOOK_EVENT FM_ROOT_OVERRIDE="$child" FM_HOME="$PRIMARY" \
          FM_STATE_OVERRIDE="$PRIMARY/state" "$CHECK" --claude > "$OUT" 2> "$ERR" \
        || fail "crewmate worktree ($setup, $tool) must stay inert: $(cat "$ERR")"
      [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "crewmate worktree ($setup, $tool) wrote output"
    done
  done
  subagents_clear "$PRIMARY"
  pass "a crewmate task worktree keeps every delegation tool whatever the supervising home's setting says"
}

test_secondmate_home_reads_its_own_setting() {
  local second="$TMP_ROOT/second-setting"
  git -C "$PRIMARY" worktree add -q -b fixture-second-setting "$second"
  mkdir -p "$second/bin" "$second/state"
  printf '# fixture\n' > "$second/AGENTS.md"
  printf 'sm-fixture\n' > "$second/.fm-secondmate-home"
  expect_payload_deny "secondmate without setting" 'config/subagents does not read "on"' \
    "$second" "$CLAUDE_AGENT_PAYLOAD"
  subagents_set "$second" $'on\n'
  expect_payload_allow "secondmate with inherited setting" "$second" --claude "$CLAUDE_AGENT_PAYLOAD"
  : > "$second/config/subagents-off"
  expect_payload_deny "secondmate opt-out" 'this home opts out with config/subagents-off' \
    "$second" "$CLAUDE_AGENT_PAYLOAD"
  pass "a secondmate home follows its own copy of the setting and its own opt-out"
}

test_guard_denies_every_currently_known_delegation_tool
test_guard_denies_hypothetical_future_tools
test_guard_allows_ordinary_and_observe_only_tools
test_guard_allows_session_local_todo_tools
test_plan_only_exclusion_is_exact_name
test_guard_never_classifies_mcp_tools
test_deny_message_defers_to_intake_classification
test_escape_hatch_allows_deliberate_use
test_task_worktree_and_non_firstmate_repo_are_inert
test_secondmate_home_is_in_scope
test_stdin_transports_and_output_shapes
test_malformed_transport_fails_open
test_missing_jq_stdin_transport_fails_open
test_subagents_off_by_default_denies_agent_and_names_the_setting
test_subagents_on_allows_claude_agent_calls
test_subagents_setting_is_off_for_every_other_value
test_home_opt_out_wins_over_the_setting
test_subagents_on_still_denies_isolation
test_subagents_on_keeps_every_other_delegation_tool_denied
test_subagents_allowance_is_claude_delivered_only
test_crewmate_worktree_is_unchanged_by_the_setting
test_secondmate_home_reads_its_own_setting
