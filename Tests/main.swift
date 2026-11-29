import Foundation
import QuartzCore

// Invariants of the T3 status port in Sources/Store.swift. Run with ./test.sh.

var failures = 0
func check(_ ok: Bool, _ name: String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL \(name) (line \(line))") }
}

let now = ISO8601DateFormatter().date(from: "2026-10-31T12:00:00Z")!
func at(_ minutes: Int) -> String {
    ISO8601DateFormatter().string(from: now.addingTimeInterval(Double(minutes) * 60))
}

func thread(_ fields: [String: Any] = [:]) -> AgentThread {
    var json: [String: Any] = [
        "id": "t", "projectId": "p", "title": "T", "status": "completed",
        "latestRunId": "run:1", "activeProviderThreadId": "pt:1",
        "latestRunCompletedAt": at(-5), "lastVisitedAt": at(-10),
        "lineage": ["relationshipToParent": NSNull()], "settledOverride": NSNull(),
        "archivedAt": NSNull(), "pendingRuntimeRequest": NSNull(), "pendingBackgroundTasks": [],
    ]
    for (k, v) in fields { json[k] = v }
    return AgentThread(json)!
}

// Done: completed after the last visit.
check(thread().isUnseenDone(now: now), "completed after visit is done")
check(!thread(["lastVisitedAt": at(-1)]).isUnseenDone(now: now), "visited after completion is not done")
check(!thread(["lastVisitedAt": NSNull()]).isUnseenDone(now: now), "never-opened completion is not done")
check(!thread(["lineage": ["relationshipToParent": "subagent"]]).isUnseenDone(now: now), "subagent is not done")
check(!thread(["settledOverride": "settled"]).isUnseenDone(now: now), "settled is not done")
check(thread(["settledOverride": "active"]).isUnseenDone(now: now), "unsettled is done")

// Failures.
check(thread(["status": "failed", "lastVisitedAt": NSNull()]).isUnseenDone(now: now), "never-opened failure is done")
check(!thread(["status": "failed", "lastVisitedAt": at(-1)]).isUnseenDone(now: now), "seen failure is not done")
check(thread(["status": "failed", "pendingBackgroundTasks": [["kind": "subagent", "awaited": false]]]).isUnseenDone(now: now),
      "failure ignores background hold")

// Running and waiting.
let approval = ["kind": "approval", "id": "r", "createdAt": at(-1)]
check(thread(["status": "running", "latestRunCompletedAt": NSNull()]).isRunning, "running")
check(thread(["status": "queued"]).isRunning, "queued is working")
check(thread(["status": "completed", "activityRunStatus": "running"]).isRunning, "activityRunStatus wins")
check(!thread(["status": "running", "blockedOnThreadWait": true]).isRunning, "blocked parent is waiting")
let parked = thread(["pendingBackgroundTasks": [["kind": "command", "awaited": true]]])
check(!parked.isRunning && !parked.isUnseenDone(now: now), "awaited background work parks at waiting")
check(thread(["pendingBackgroundTasks": [["kind": "command", "awaited": false]]]).isUnseenDone(now: now),
      "unawaited command does not hold")
check(thread(["lineage": ["relationshipToParent": "subagent"], "status": "running"]).isRunning, "running subagent counts")
check(thread(["status": "running", "blockedOnThreadWait": true]).isWaiting(now: now), "blocked parent counts as waiting")
check(parked.isWaiting(now: now), "parked thread counts as waiting")
check(!thread(["status": "running"]).isWaiting(now: now), "running is not waiting")
check(!thread(["status": "running", "blockedOnThreadWait": true, "lineage": ["relationshipToParent": "subagent"]]).isWaiting(now: now),
      "waiting subagent is not counted")
check(!thread().isWaiting(now: now), "done is not waiting")
check(!thread(["status": "running", "blockedOnThreadWait": true, "pendingRuntimeRequest": approval]).isWaiting(now: now),
      "approval outranks waiting")
// A subagent's live request rolls up to its parent, so the blocked parent needs you, not waits.
MainActor.assumeIsolated {
    let store = Store()
    var first = true
    let parent: [String: Any] = ["id": "p1", "status": "running", "latestRunId": "r", "blockedOnThreadWait": true]
    var child: [String: Any] = ["id": "c1", "status": "running", "latestRunId": "r", "activityRunStatus": "running",
                                "lineage": ["relationshipToParent": "subagent", "parentThreadId": "p1"],
                                "pendingRuntimeRequest": approval]
    store.apply(["kind": "snapshot", "snapshot": ["threads": [parent, child]]], firstSnapshot: &first)
    check(store.waitingCount == 0 && store.runningCount == 0, "subagent approval lifts parent out of waiting")
    child["creationSource"] = "provider"
    store.apply(["kind": "thread.updated", "location": "active", "thread": child], firstSnapshot: &first)
    check(store.waitingCount == 1, "provider-native subagent request does not roll up")
    child["creationSource"] = NSNull(); child["activityRunStatus"] = NSNull()
    store.apply(["kind": "thread.updated", "location": "active", "thread": child], firstSnapshot: &first)
    check(store.waitingCount == 1, "ended subagent run does not roll up")
}
check(!thread(["status": "running", "blockedOnThreadWait": true, "settledOverride": "settled"]).isWaiting(now: now),
      "settled is not waiting")
check(!thread(["status": "running", "blockedOnThreadWait": true, "snoozedUntil": at(30), "snoozedAt": at(-20)]).isWaiting(now: now),
      "snoozed is not waiting")

// Requests outrank working and done.
check(!thread(["status": "running", "pendingRuntimeRequest": approval]).isRunning, "approval is not running")
check(!thread(["pendingRuntimeRequest": approval]).isUnseenDone(now: now), "approval is not done")
check(thread(["pendingRuntimeRequest": ["kind": "auth_refresh"]]).isUnseenDone(now: now), "auth refresh still done")
check(thread(["status": "running", "pendingRuntimeRequest": ["kind": "user_input", "blocking": false]]).isRunning,
      "non-blocking question while working stays working")
check(!thread(["status": "running", "pendingRuntimeRequest": ["kind": "user_input"]]).isRunning,
      "blocking question is input")
check(!thread(["pendingGuestMessageCount": 2]).isUnseenDone(now: now), "guest request is not done")

// Snooze.
check(!thread(["snoozedUntil": at(30), "snoozedAt": at(-20)]).isUnseenDone(now: now), "snoozed is hidden")
check(thread(["snoozedUntil": at(-1), "snoozedAt": at(-20)]).isUnseenDone(now: now), "expired snooze is done")
check(thread(["status": "failed", "snoozedUntil": at(30), "snoozedAt": at(-20), "lastVisitedAt": NSNull()]).isUnseenDone(now: now),
      "failure after snoozing wakes it")
check(!thread(["status": "failed", "snoozedUntil": at(30), "snoozedAt": at(-1), "lastVisitedAt": NSNull()]).isUnseenDone(now: now),
      "failure before snoozing stays snoozed")

// Woke: a snooze ended after your last visit (SidebarThreadRow isWoke).
check(thread(["snoozedUntil": at(-1), "snoozedAt": at(-20)]).isWoke(now: now), "woke after the visit")
check(thread(["snoozedUntil": at(-1), "snoozedAt": at(-20), "lastVisitedAt": NSNull()]).isWoke(now: now), "woke, never opened")
check(!thread(["snoozedUntil": at(-1), "snoozedAt": at(-20), "lastVisitedAt": at(0)]).isWoke(now: now), "visited since waking")
check(!thread(["snoozedUntil": at(30), "snoozedAt": at(-20)]).isWoke(now: now), "still snoozed is not woke")
check(!thread(["snoozedUntil": at(-1), "snoozedAt": at(-20), "settledOverride": "settled"]).isWoke(now: now), "settled is not woke")
check(!thread(["status": "running", "snoozedUntil": at(-1), "snoozedAt": at(-20)]).isWoke(now: now), "woken at work is running")
check(!thread(["status": "failed", "snoozedUntil": at(30), "snoozedAt": at(-20), "lastVisitedAt": at(-10)]).isWoke(now: now),
      "a failure after snoozing shows as failed, not woke")
check(thread(["status": "failed", "snoozedUntil": at(30), "snoozedAt": at(-20), "lastVisitedAt": NSNull()]).isUnseenDone(now: now),
      "a failure after snoozing stays in done")
check(thread(["snoozedUntil": at(30), "snoozedAt": at(-30), "lastVisitedAt": at(-20), "updatedAt": at(-2),
              "pendingRuntimeRequest": ["kind": "auth_refresh"]]).isWoke(now: now),
      "a request wakes it at the runtime's last update")
check(thread(["status": "failed", "snoozedUntil": at(30), "snoozedAt": at(-20)]).wokeAt(now: now)
      == ISO8601DateFormatter().date(from: at(-5)), "a failure wakes it at the failure")
check(!thread().isWoke(now: now), "never snoozed is not woke")
check(!thread(["latestRunId": NSNull(), "activeProviderThreadId": NSNull(), "latestRunCompletedAt": NSNull()]).isRead(now: now),
      "a thread that never ran is not read")

// Read: finished, seen, and still active.
check(thread(["lastVisitedAt": at(-1)]).isRead(now: now), "seen completion is read")
check(thread(["status": "failed", "lastVisitedAt": at(-1)]).isRead(now: now), "seen failure is read")
check(!thread().isRead(now: now), "unseen completion is done, not read")
check(!thread(["lastVisitedAt": at(-1), "settledOverride": "settled"]).isRead(now: now), "settled is not read")
check(!thread(["lastVisitedAt": at(-1), "archivedAt": at(-1)]).isRead(now: now), "archived is not read")
check(!thread(["lastVisitedAt": at(-1), "snoozedUntil": at(30), "snoozedAt": at(-1)]).isRead(now: now), "snoozed is not read")
check(!thread(["status": "running", "lastVisitedAt": at(-1)]).isRead(now: now), "running is not read")
check(!thread(["lastVisitedAt": at(-1), "lineage": ["relationshipToParent": "subagent"]]).isRead(now: now), "subagent is not read")
check(!thread(["lastVisitedAt": at(-1), "lineage": ["relationshipToParent": NSNull(), "sideChat": true]]).isRead(now: now),
      "side chat is not read")
check(!thread(["lineage": ["relationshipToParent": NSNull(), "sideChat": true]]).isUnseenDone(now: now), "side chat is not done")
check(!thread(["lastVisitedAt": at(-1), "pinnedAt": at(-60)]).isRead(now: now), "pinned is not read")
check(thread(["pinnedAt": at(-60)]).isUnseenDone(now: now), "pinned still shows done")
check(!thread(["lastVisitedAt": at(-30), "snoozedUntil": at(-1), "snoozedAt": at(-20)]).isRead(now: now), "woke is not read")
MainActor.assumeIsolated {
    let store = Store()
    var first = true
    let threads: [[String: Any]] = [
        ["id": "w", "status": "completed", "latestRunId": "r", "latestRunCompletedAt": at(-30), "lastVisitedAt": at(-25),
         "snoozedUntil": at(-1), "snoozedAt": at(-20)],
        ["id": "d", "status": "completed", "latestRunId": "r", "latestRunCompletedAt": at(-5), "lastVisitedAt": at(-10)],
        ["id": "r", "status": "completed", "latestRunId": "r", "latestRunCompletedAt": at(-5), "lastVisitedAt": at(-1)],
    ]
    store.apply(["kind": "snapshot", "snapshot": ["threads": threads]], firstSnapshot: &first)
    check(store.woke.map(\.id) == ["w"] && store.done.map(\.id) == ["d"] && store.read.map(\.id) == ["r"],
          "store splits woke, done, and read")
    check(store.finished.map(\.id) == ["w", "d", "r"], "list shows woke, then done, then read")
}
MainActor.assumeIsolated {
    // A task delegated from a thread on another watched server shows under its parent.
    let store = Store()
    var a = true, b = true
    let task: [String: Any] = ["id": "task", "status": "completed", "latestRunId": "r", "latestRunCompletedAt": at(-5),
                               "lastVisitedAt": at(-1), "delegatedFrom": ["environmentId": "envA", "threadId": "parent", "title": "P"]]
    store.apply(["kind": "snapshot", "snapshot": ["threads": [task]]], firstSnapshot: &b, source: 1)
    store.environments = [0: "envA", 1: "envB"]
    check(store.read.map(\.id) == ["task"], "a task whose parent isn't listed stays listed")
    store.apply(["kind": "snapshot", "snapshot": ["threads": [["id": "parent", "status": "running", "latestRunId": "r"]]]],
                firstSnapshot: &a, source: 0)
    check(store.read.isEmpty && store.runningCount == 1, "a task under a listed parent isn't read")
    let woke = (0..<4).map { i -> [String: Any] in
        ["id": "w\(i)", "status": "completed", "latestRunId": "r", "latestRunCompletedAt": at(-30), "lastVisitedAt": at(-25),
         "snoozedUntil": at(-1), "snoozedAt": at(-20)]
    }
    var c = true
    store.apply(["kind": "snapshot", "snapshot": ["threads": woke]], firstSnapshot: &c, source: 1)
    check(store.woke.map(\.id) == ["w0", "w1", "w2", "w3"], "woke ties keep a stable order")
}

// Stream handling.
MainActor.assumeIsolated {
    let store = Store()
    var first = true
    let t: [String: Any] = ["id": "a", "projectId": "p", "title": "A", "status": "completed", "latestRunId": "r",
                            "latestRunCompletedAt": at(-5), "lastVisitedAt": at(-10)]
    store.apply(["kind": "snapshot", "snapshot": ["threads": [t], "projects": [["id": "p", "title": "proj"]]]], firstSnapshot: &first)
    check(store.done.count == 1 && store.projectName("p") == "proj", "snapshot loads")
    store.apply(["kind": "snapshot", "snapshot": ["threads": [], "projects": [["id": "p", "title": "renamed"]]]], firstSnapshot: &first)
    check(store.done.count == 1 && store.projectName("p") == "renamed", "enrichment snapshot keeps threads")
    var visited = t; visited["lastVisitedAt"] = at(0)
    store.apply(["kind": "thread.updated", "location": "active", "thread": visited], firstSnapshot: &first)
    check(store.done.isEmpty, "visit clears done")
    store.apply(["kind": "thread.updated", "location": "active", "thread": t], firstSnapshot: &first)
    store.apply(["kind": "thread.updated", "location": "archive", "thread": t], firstSnapshot: &first)
    check(store.done.isEmpty, "archived update removes")
    store.apply(["kind": "thread.updated", "location": "active", "thread": t], firstSnapshot: &first)
    store.apply(["kind": "thread.removed", "location": "active", "threadId": "a"], firstSnapshot: &first)
    check(store.done.isEmpty, "removal removes")
    var blocked = t; blocked["status"] = "running"; blocked["blockedOnThreadWait"] = true
    store.apply(["kind": "thread.updated", "location": "active", "thread": blocked], firstSnapshot: &first)
    check(store.waitingCount == 1 && store.runningCount == 0 && store.done.isEmpty, "store counts waiting")
}

// Several servers: counted together, each keeps its own threads, a dropped one fades out.
MainActor.assumeIsolated {
    let store = Store()
    var firstA = true, firstB = true
    let run: [String: Any] = ["id": "same-id", "status": "running", "latestRunId": "r"]
    let fin: [String: Any] = ["id": "f", "projectId": "p", "title": "F", "status": "completed", "latestRunId": "r",
                              "latestRunCompletedAt": at(-5), "lastVisitedAt": at(-10)]
    store.apply(["kind": "snapshot", "snapshot": ["threads": [run]]], firstSnapshot: &firstA, source: 0)
    store.apply(["kind": "snapshot", "snapshot": ["threads": [run, fin]]], firstSnapshot: &firstB, source: 1)
    store.setConnected(0, true); store.setConnected(1, true)
    check(store.runningCount == 2 && store.done.count == 1, "servers add up, same id on each counts twice")
    check(store.done.first?.source == 1, "done thread knows its server")
    store.apply(["kind": "thread.removed", "threadId": "same-id"], firstSnapshot: &firstA, source: 0)
    check(store.runningCount == 1, "removal stays on its server")
    store.apply(["kind": "snapshot", "snapshot": ["threads": [run]]], firstSnapshot: &firstA, source: 0)
    store.setConnected(1, false)
    check(store.runningCount == 2 && store.connected, "a server that just dropped still counts")
    store.staleAfter = 0.05
    Thread.sleep(forTimeInterval: 0.1)
    store.setConnected(0, false) // server 1 is past its grace by now; server 0 just dropped
    check(store.runningCount == 1 && !store.connected, "with none connected, what last counted shows")
    store.setConnected(0, true)
    check(store.runningCount == 1 && store.done.isEmpty, "a server already stale stays out after an outage")
    store.environments = [0: "env", 1: "env"]
    store.setConnected(1, true)
    check(store.runningCount == 1, "one server configured twice counts once")
}
MainActor.assumeIsolated {
    // Both drop (sleep), one is back first (wake): the other gets a fresh grace.
    let store = Store()
    var a = true, b = true
    let run: [String: Any] = ["id": "r", "status": "running", "latestRunId": "r"]
    store.apply(["kind": "snapshot", "snapshot": ["threads": [run]]], firstSnapshot: &a, source: 0)
    store.apply(["kind": "snapshot", "snapshot": ["threads": [run]]], firstSnapshot: &b, source: 1)
    store.setConnected(0, true); store.setConnected(1, true)
    store.staleAfter = 0.05
    store.setConnected(0, false); store.setConnected(1, false)
    check(store.runningCount == 2, "outage shows the last known state")
    Thread.sleep(forTimeInterval: 0.1) // asleep longer than the grace
    store.setConnected(1, true)
    check(store.runningCount == 2, "the slower server keeps counting after a wake")
}

// Wing figures: every agent while ten fit, else ten split across the groups.
check(WingLayout.slots([3, 2, 4]) == [3, 2, 4], "ten or fewer all show")
check(WingLayout.slots([10, 0, 0]) == [10, 0, 0], "ten in one group all show")
check(WingLayout.slots([12, 0, 0]) == [10, 0, 0], "one group caps at ten")
check(WingLayout.slots([20, 1, 0]) == [9, 1, 0], "small group keeps its figure")
check(WingLayout.slots([8, 2, 3]) == [7, 1, 2], "overflow goes to the most left out")
check(WingLayout.slots([9999, 9999, 9999]) == [4, 3, 3], "ties favour earlier groups")
check(WingLayout.slots([0, 0, 0]) == [0, 0, 0], "nothing shows nothing")
let crowded = WingLayout(style: .critters, running: 12, waiting: 0, done: 1)
check(crowded.items.filter { if case .more = $0.item { return false }; return true }.count == 10, "layout draws ten figures")
check(crowded.items.contains { $0.item == .more(3, .running) }, "layout counts the rest")

// With a notch, the wing takes as many figures as fit the room left of it.
let roomy = WingLayout.fitting(style: .critters, running: 30, waiting: 0, done: 2, maxWidth: 600)
check(roomy.width <= 600, "fitted wing stays inside its room")
check(roomy.items.filter { if case .more = $0.item { return false }; return true }.count > 25, "a wide room shows far more than ten")
let all = WingLayout.fitting(style: .equalizer, running: 40, waiting: 3, done: 5, maxWidth: 600)
check(!all.items.contains { if case .more = $0.item { return true }; return false }, "everything that fits shows without a +N")
let tight = WingLayout.fitting(style: .critters, running: 20, waiting: 0, done: 0, maxWidth: 100)
check(tight.width <= 100 && tight.items.contains { if case .more = $0.item { return true }; return false }, "a tight room overflows to +N")
check(WingLayout.fitting(style: .critters, running: 0, waiting: 0, done: 0, maxWidth: 500).width == 0, "nothing to fit is empty")
let five = WingLayout(style: .critters, running: 1, waiting: 1, woke: 1, done: 1, read: 1)
check(five.items.map(\.item) == [.runner, .waiter, .waker, .sleeper, .dozer], "groups run running, waiting, woke, done, read")
let readHeavy = WingLayout(style: .critters, running: 6, waiting: 0, done: 1, read: 40)
check(readHeavy.items.filter { $0.item == .runner }.count == 6 && readHeavy.items.filter { $0.item == .dozer }.count == 3,
      "read figures get only what the others leave")
let readOnly = WingLayout(style: .critters, running: 12, waiting: 0, done: 0, read: 5)
check(readOnly.items.filter { $0.item == .dozer }.count == 1 && readOnly.items.contains { $0.item == .more(4, .read) },
      "read keeps one figure when the rest is full")

MainActor.assumeIsolated {
    // The same server configured twice: its figures keep their keys when the other copy takes over.
    let store = Store()
    var a = true, b = true
    let run: [String: Any] = ["id": "r", "status": "running", "latestRunId": "r"]
    let finished: [String: Any] = ["id": "d", "status": "completed", "latestRunId": "d",
                                   "latestRunCompletedAt": at(-5), "lastVisitedAt": at(-10)]
    store.apply(["kind": "snapshot", "snapshot": ["threads": [run, finished]]], firstSnapshot: &a, source: 0)
    store.apply(["kind": "snapshot", "snapshot": ["threads": [run, finished]]], firstSnapshot: &b, source: 1)
    store.environments = [0: "env", 1: "env"]
    store.setConnected(0, true); store.setConnected(1, true)
    let before = store.wingKeys
    store.setConnected(0, false)
    check(store.wingKeys == before && before.running.count == 1 && before.done.count == 1,
          "a reconnect keeps a doubled server's figures")
}

// The animator follows each thread's figure from update to update.
MainActor.assumeIsolated {
    let animator = WingAnimator(live: false)
    let root = CALayer()
    root.bounds = CGRect(x: 0, y: 0, width: 200, height: 32)
    @MainActor func show(_ k: WingKeys, at time: CFTimeInterval) {
        let layout = WingLayout(style: .critters, running: k.running.count, waiting: k.waiting.count, woke: k.woke.count,
                                done: k.done.count, read: k.read.count)
        animator.update(root: root, layout: layout, keys: k, height: 32, now: time)
    }
    show(WingKeys(running: ["a", "b"]), at: 0)
    let before = animator.positions
    show(WingKeys(running: ["a", "b", "c"]), at: 1)
    let after = animator.positions
    check(after["a"] == before["a"] && after["b"] == before["b"], "a newcomer doesn't shift the others")
    check(after["c"]! < after["a"]! && after["c"]! < after["b"]!, "newcomers join on the left")
    show(WingKeys(running: ["a", "c"], done: ["b"]), at: 2)
    check(animator.positions["b"]! > animator.positions["a"]!, "a finished agent moves over to done")
    show(WingKeys(), at: 3)
    check(animator.positions.isEmpty, "nothing left shows nothing")
    animator.sweep(now: 10)
    check(animator.layerCount == 0, "exits are cleared once over")
    show(WingKeys(running: (0..<14).map { "r\($0)" }), at: 20)
    check(animator.positions.count == 10 && animator.layerCount == 11, "ten figures and a +N")
    show(WingKeys(running: (0..<14).map { "r\($0)" }, done: ["r0"]), at: 30)
    check(Set(animator.positions.keys).count == animator.positions.count, "one figure per thread")
}

// Traits: each one's stepped tracks hold a value per key time, in order, in every group that has it.
do {
    func walk(_ layer: CALayer, _ name: String) -> Int {
        var count = 0
        for key in layer.animationKeys() ?? [] where key == "gag" {
            guard let group = layer.animation(forKey: key) as? CAAnimationGroup else { continue }
            count += 1
            for case let k as CAKeyframeAnimation in group.animations ?? [] {
                let times = (k.keyTimes ?? []).map(\.doubleValue)
                check(times.count == (k.values?.count ?? 0) + 1, "\(name) \(k.keyPath ?? "") has a value per step")
                check(times.first == 0 && times.last == 1 && zip(times, times.dropFirst()).allSatisfy { $0 <= $1 },
                      "\(name) \(k.keyPath ?? "") key times run 0 to 1 in order")
            }
        }
        return count + (layer.sublayers ?? []).reduce(0) { $0 + walk($1, name) }
    }
    let items: [WingLayout.Item] = [.runner, .waiter, .waker, .sleeper, .dozer]
    let plain = walk(WingLayout.figure(.runner, x: 0, height: 32, index: 0), "plain")
    var everywhere = Set<WingLayout.Gag>()
    for item in items {
        for gag in WingLayout.gags(for: item.group) {
            everywhere.insert(gag)
            WingLayout.forcedTraits = ["t": gag]
            let layers = WingLayout.figure(item, x: 0, height: 32, index: 1, key: "t")
            let sublayers = { (l: CALayer) -> Int in
                func n(_ l: CALayer) -> Int { 1 + (l.sublayers ?? []).reduce(0) { $0 + n($1) } }
                return n(l)
            }
            check(sublayers(layers) > sublayers(WingLayout.figure(item, x: 0, height: 32, index: 1)), "\(gag) adds props")
            _ = walk(layers, "\(gag) as \(item.group)")
        }
    }
    WingLayout.forcedTraits = [:]
    check(plain == 0, "no key, no trait")
    check((0..<200).allSatisfy { WingLayout.trait(for: .running, key: "thread-\($0)") == nil }, "traits are off by default")
    WingLayout.traitsOn = true
    check(everywhere == Set(WingLayout.Gag.allCases), "every trait shows up somewhere")
    let keys = (0..<2000).map { "thread-\($0)" }
    let characters = keys.filter { WingLayout.trait(for: .running, key: $0) != nil }
    check((140...260).contains(characters.count), "about one in ten are characters (\(characters.count))")
    check(keys.allSatisfy { (WingLayout.trait(for: .running, key: $0) == nil) == (WingLayout.trait(for: .done, key: $0) == nil) },
          "a character has a trait in every group")
    check(Set(characters.compactMap { WingLayout.trait(for: .waiting, key: $0) }).count == WingLayout.gags(for: .waiting).count,
          "every waiting trait gets picked")
    check(WingLayout.trait(for: .running, key: "thread-7") == WingLayout.trait(for: .running, key: "thread-7"), "stable")
    check(walk(WingLayout.figure(.bar, x: 0, height: 32, index: 0, key: characters[0]), "bar") == 0, "bars have no traits")
}

print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
