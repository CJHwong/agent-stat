import Foundation

/// A subagent stop that never arrives must not keep a row working forever.
func testLostSubagentStops() {
    print("lost subagent stops")
    // A subagent lives inside its parent process. A new process means the old
    // subagents are gone, even though no stop was ever recorded for them.
    let restarted = SessionStore(localHost: HOST)
    restarted.apply(decode(#"{"ts":100,"event":"UserPromptSubmit","session":"r","agent_pid":7}"#), host: HOST)
    restarted.apply(decode(#"{"ts":101,"event":"SubagentStart","session":"r","agent_id":"lost"}"#), host: HOST)
    restarted.apply(decode(#"{"ts":102,"event":"StopFailure","session":"r","agent_pid":7}"#), host: HOST)
    restarted.apply(decode(#"{"ts":900,"event":"UserPromptSubmit","session":"r","agent_pid":8}"#), host: HOST)
    restarted.apply(decode(#"{"ts":910,"event":"Stop","session":"r","agent_pid":8,"message":"m"}"#), host: HOST)
    let relaunched = restarted.sessions[SessionKey(host: HOST, id: "r")]!
    checkEqual(relaunched.liveSubagents.count, 0, "a new process drops the old subagents")
    checkEqual(relaunched.isBusy, false, "so the finished turn waits on you")

    // A cancelled subagent sends no stop. When the parent reports work long
    // after the start, the start no longer counts.
    let cancelled = SessionStore(localHost: HOST)
    cancelled.apply(decode(#"{"ts":1000,"event":"UserPromptSubmit","session":"c","agent_pid":7}"#), host: HOST)
    cancelled.apply(decode(#"{"ts":1001,"event":"SubagentStart","session":"c","agent_id":"gone"}"#), host: HOST)
    cancelled.apply(decode(#"{"ts":1010,"event":"Stop","session":"c","agent_pid":7,"message":"m"}"#), host: HOST)
    checkEqual(cancelled.sessions[SessionKey(host: HOST, id: "c")]!.isBusy, true,
               "a recent start still counts")
    cancelled.apply(decode(#"{"ts":9000,"event":"UserPromptSubmit","session":"c","agent_pid":7}"#), host: HOST)
    cancelled.apply(decode(#"{"ts":9010,"event":"Stop","session":"c","agent_pid":7,"message":"m"}"#), host: HOST)
    checkEqual(cancelled.sessions[SessionKey(host: HOST, id: "c")]!.isBusy, false,
               "a start two hours older than the parent's work no longer counts")

    // A teammate stops and starts again on every message, so each start
    // renews it. Compaction re-fires SessionStart in the same process and
    // must keep it.
    let team = SessionStore(localHost: HOST)
    team.apply(decode(#"{"ts":1000,"event":"UserPromptSubmit","session":"t","agent_pid":7}"#), host: HOST)
    team.apply(decode(#"{"ts":1001,"event":"SubagentStart","session":"t","agent_id":"mate"}"#), host: HOST)
    team.apply(decode(#"{"ts":7000,"event":"SubagentStop","session":"t","agent_id":"mate"}"#), host: HOST)
    team.apply(decode(#"{"ts":7000,"event":"SubagentStart","session":"t","agent_id":"mate"}"#), host: HOST)
    team.apply(decode(#"{"ts":7100,"event":"SessionStart","session":"t","agent_pid":7,"source":"compact"}"#),
               host: HOST)
    team.apply(decode(#"{"ts":9000,"event":"Stop","session":"t","agent_pid":7,"message":"m"}"#), host: HOST)
    checkEqual(team.sessions[SessionKey(host: HOST, id: "t")]!.isBusy, true,
               "a renewed teammate survives compaction and still counts")
}

/// A cancelled subagent under a parent that goes quiet sends nothing more, so
/// no record can expire it. The clock has to.
@MainActor
func testQuietParentSubagentsExpire() {
    print("quiet parent subagents expire")
    let store = SessionStore(localHost: HOST)
    let key = SessionKey(host: HOST, id: "q")
    store.apply(decode(#"{"ts":1000,"event":"UserPromptSubmit","session":"q","agent_pid":7}"#), host: HOST)
    store.apply(decode(#"{"ts":1001,"event":"SubagentStart","session":"q","agent_id":"cancelled"}"#), host: HOST)
    store.apply(decode(#"{"ts":1038,"event":"Stop","session":"q","agent_pid":7,"message":"m"}"#), host: HOST)
    store.reapLocal(now: 1040) { _, _ in true }

    let early = 1001 + Session.subagentLimit - 1
    checkEqual(store.attentionCount(now: early), 0, "a start under the limit still keeps the row working")
    checkEqual(store.visible(now: early).first?.isBusy, true, "and the row reads as busy")

    let late = 1001 + Session.subagentLimit
    let model = PanelModel()
    model.update(from: store.visible(now: early), now: early, eventsDirectory: URL(fileURLWithPath: "/unused"),
                 attention: store.attentionCount(now: early), acknowledged: { _ in false })
    checkEqual(model.groups[0].rows[0].accent, .green, "the panel draws it green before the limit")
    let result = model.update(from: store.visible(now: late), now: late,
                              eventsDirectory: URL(fileURLWithPath: "/unused"),
                              attention: store.attentionCount(now: late), acknowledged: { _ in false })
    let row = model.groups[0].rows[0]
    checkEqual(result.content, true, "the limit passing alone redraws the panel")
    checkEqual(row.accent, .red, "with no new record, the finished turn waits on you")
    check(!row.detail.contains("subagent"), "and the row no longer counts the subagent")
    checkEqual(store.attentionCount(now: late), 1, "so the badge counts it")
    checkEqual(store.sessions[key]!.liveSubagents.count, 0, "the start is forgotten")

    // A stop that arrives after the start was forgotten changes nothing.
    store.apply(decode(#"{"ts":9000,"event":"SubagentStop","session":"q","agent_id":"cancelled"}"#), host: HOST)
    checkEqual(store.sessions[key]!.isBusy, false, "a late stop leaves the row as it was")
}
