#!/bin/bash
# Unit tests for the model and the reader, then a full app build.
# The real-agent gate is separate: python3 tests/live-probe.py
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$HERE/.build/unit-tests"
HOOK="$HERE/hooks/agent-stat-hook.sh"

mkdir -p "$HERE/.build"
# Tests and probes log through the app code. Keep that out of the real log.
export AGENT_STAT_LOG="$HERE/.build/test.log"

# Guard every deployed script before anything else. One implementation, in a
# script, because the commit hook runs the same rule.
echo "deployed script guards"
bash "$HERE/scripts/guard-hooks.sh"

# What the hook writes, driven with a payload instead of an agent. A subagent tool
# call must leave no record: those were most of the file on a busy machine and the
# panel drops them anyway. A subagent start must leave one, because that is what
# keeps its parent's row fresh, and a parent event must still land.
PROBE="$(mktemp -d)"
mkdir -p "$PROBE/hosts"
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"p1","agent_id":"a1","cwd":"/w","tool_name":"Bash"}' \
    | AGENT_STAT_DIR="$PROBE" AGENT_HOOK_AGENT_PID=1 "$HOOK" claude
if [ -n "$(ls -A "$PROBE/hosts" 2>/dev/null)" ]; then
    echo "  FAIL: the hook wrote a record for a subagent tool call"
    rm -r "$PROBE"
    exit 1
fi
printf '%s' '{"hook_event_name":"SubagentStart","session_id":"p1","agent_id":"a1","cwd":"/w"}' \
    | AGENT_STAT_DIR="$PROBE" AGENT_HOOK_AGENT_PID=1 "$HOOK" claude
printf '%s' '{"hook_event_name":"SessionStart","session_id":"p1","cwd":"/w","session_title":"Builder Workshop"}' \
    | AGENT_STAT_DIR="$PROBE" AGENT_HOOK_AGENT_PID=1 "$HOOK" claude
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"p1","cwd":"/w","tool_name":"Bash"}' \
    | AGENT_STAT_DIR="$PROBE" AGENT_HOOK_AGENT_PID=1 "$HOOK" claude
grep -q '"title":"Builder Workshop"' "$PROBE"/hosts/*.jsonl 2>/dev/null || {
    echo "  FAIL: the hook dropped the name Claude Code gives the session"
    exit 1
}
grep -q '"event":"SubagentStart"' "$PROBE"/hosts/*.jsonl 2>/dev/null || {
    echo "  FAIL: the hook dropped a subagent start"
    rm -r "$PROBE"
    exit 1
}
grep -q '"session":"p1"' "$PROBE"/hosts/*.jsonl 2>/dev/null || {
    echo "  FAIL: the hook dropped a parent event"
    rm -r "$PROBE"
    exit 1
}
awk 'END { exit !(NR == 3) }' "$PROBE"/hosts/*.jsonl || {
    echo "  FAIL: expected three records, a session start, a subagent start and a parent event"
    rm -r "$PROBE"
    exit 1
}
echo "  hook: names its session, keeps a subagent start, drops a subagent tool call"
rm -r "$PROBE"

# The tty rides on the ps call that already reads agent_start, and it is the exact
# handle a click uses to find its tab. A process with no terminal must record no
# tty at all: "??" would travel into the record and match nothing, or worse, match
# a tab whose read failed.
PROBE="$(mktemp -d)"
mkdir -p "$PROBE/hosts"
printf '%s' '{"hook_event_name":"SessionStart","session_id":"t1","cwd":"/w"}' \
    | AGENT_STAT_DIR="$PROBE" AGENT_HOOK_AGENT_PID=1 "$HOOK" claude
grep -q '"tty":null' "$PROBE"/hosts/*.jsonl 2>/dev/null || {
    echo "  FAIL: a process with no terminal recorded a tty"
    cat "$PROBE"/hosts/*.jsonl
    rm -r "$PROBE"
    exit 1
}
# The other half needs a process with a terminal, so the test starts its own on a
# new pseudo terminal. Borrowing the first process with a tty raced: a short-lived
# one, such as a polling ssh, could exit between the ps that chose it and the ps
# in the hook, and the hook then rightly recorded no tty. Measured at 24 of 150.
# Owning the process also runs this half where no terminal is open.
TTY_PIDFILE="$PROBE/tty-holder.pid"
# shellcheck disable=SC2016 # $$ must expand in the child shell, not here.
script -q /dev/null /bin/sh -c 'echo $$ > "$0"; exec sleep 30' "$TTY_PIDFILE" \
    </dev/null >/dev/null 2>&1 &
TTY_SCRIPT=$!
for _ in $(seq 100); do
    [ -s "$TTY_PIDFILE" ] && break
    sleep 0.05
done
WITH_TTY=$(cat "$TTY_PIDFILE" 2>/dev/null || true)
EXPECTED_TTY=$(ps -o tty= -p "${WITH_TTY:-0}" 2>/dev/null | tr -d ' ' || true)
stop_tty_holder() {
    kill "$TTY_SCRIPT" ${WITH_TTY:+"$WITH_TTY"} 2>/dev/null || true
    wait "$TTY_SCRIPT" 2>/dev/null || true
}
case "$EXPECTED_TTY" in
    ''|'??')
        echo "  FAIL: could not start a process on its own pseudo terminal"
        stop_tty_holder
        rm -r "$PROBE"
        exit 1
        ;;
esac
printf '%s' '{"hook_event_name":"SessionStart","session_id":"t2","cwd":"/w"}' \
    | AGENT_STAT_DIR="$PROBE" AGENT_HOOK_AGENT_PID="$WITH_TTY" "$HOOK" claude
stop_tty_holder
grep -q "\"tty\":\"/dev/$EXPECTED_TTY\"" "$PROBE"/hosts/*.jsonl 2>/dev/null || {
    echo "  FAIL: a process on /dev/$EXPECTED_TTY did not record that tty"
    cat "$PROBE"/hosts/*.jsonl
    rm -r "$PROBE"
    exit 1
}
echo "  hook: records the tty of a session that has one, and none when it does not"
rm -r "$PROBE"
echo

swiftc -o "$BIN" \
    "$HERE/tests/main.swift" \
    "$HERE/tests/watcher.swift" \
    "$HERE/tests/matching.swift" \
    "$HERE/tests/navigation.swift" \
    "$HERE/tests/icon.swift" \
    "$HERE/tests/failure.swift" \
    "$HERE/tests/subagents.swift" \
    "$HERE/tests/transport.swift" \
    "$HERE/tests/titles.swift" \
    "$HERE/tests/review-regressions.swift" \
    "$HERE/tests/start-sources.swift" \
    "$HERE/src/PanelModel.swift" \
    "$HERE/src/CodexTitles.swift" \
    "$HERE/src/FileStamp.swift" \
    "$HERE/src/Record.swift" \
    "$HERE/src/Session.swift" \
    "$HERE/src/SessionStore.swift" \
    "$HERE/src/Liveness.swift" \
    "$HERE/src/EventReader.swift" \
    "$HERE/src/Placement.swift" \
    "$HERE/src/Routes.swift" \
    "$HERE/src/StatusIcon.swift" \
    "$HERE/src/TickClock.swift" \
    "$HERE/src/EventWatcher.swift" \
    "$HERE/src/StatusMenu.swift" \
    "$HERE/src/LoginItem.swift" \
    "$HERE/src/PanelMemory.swift" \
    "$HERE/src/Jump.swift" \
    "$HERE/src/CommandRunner.swift" \
    "$HERE/src/JumpRemote.swift" \
    "$HERE/src/JumpAttach.swift" \
    "$HERE/src/JumpLocal.swift" \
    "$HERE/src/JumpQueue.swift" \
    "$HERE/src/TmuxTargeting.swift" \
    "$HERE/src/Paths.swift" \
    "$HERE/src/RemoteCache.swift"

"$BIN"
python3 "$HERE/tests/tmux-jump-probe.py"
python3 "$HERE/tests/navigation-actions-probe.py"
python3 -m unittest discover -s "$HERE/tests" -p 'test_*.py'
python3 "$HERE/tests/stream-lifecycle-probe.py" --quick
if command -v cargo >/dev/null 2>&1; then
    cargo test --locked --manifest-path "$HERE/tmux/Cargo.toml" --bin agent-stat-tmux --quiet
    cargo test --locked --manifest-path "$HERE/tmux/Cargo.toml" --test remote_install --quiet
    if command -v tmux >/dev/null 2>&1; then
        cargo test --locked --manifest-path "$HERE/tmux/Cargo.toml" --test native --quiet -- --test-threads=2
    else
        echo "SKIP: terminal integration checks require tmux"
    fi
else
    echo "SKIP: optional terminal checks require Cargo"
fi

echo
echo "building the app"
"$HERE/build.sh"
