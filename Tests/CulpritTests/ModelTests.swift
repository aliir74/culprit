import AppKit
import ClaudeTopKit
import XCTest

@testable import Culprit

private struct WeakModel { weak var value: Model? }

@MainActor
final class ModelTests: CulpritTestCase {
    private let live = AttributionKey.session(uuid: "live")
    private var liveID: String { "\(live)" }

    // MARK: sampling

    func testRefreshBuildsHistory() async {
        let start = Date()
        let script = Script(
            (1...31).map { step in
                let step = Double(step)
                return reading(
                    [
                        fakeProcess(nobody, cpuTime: step),
                        fakeProcess(getpid(), cpuTime: step / 2),
                    ],
                    sessions: [session(nobody)], at: start.addingTimeInterval(step),
                    ticks: CPUTicks(
                        user: UInt64(step) * 60, system: 0, idle: UInt64(step) * 40, nice: 0)
                )
            })
        let model = model(script)
        XCTAssertNil(model.data)
        XCTAssertNil(model.busiestAppIcon)
        XCTAssertEqual(model.severity, .secondary)
        await model.refresh()
        XCTAssertEqual(model.machineHistory, [], "One reading has nothing to compare with")
        for _ in 0..<30 { await model.refresh() }
        XCTAssertEqual(model.history[liveID]?.count, 24)
        XCTAssertEqual(model.history[liveID]?.last ?? 0, 100, accuracy: 0.1)
        XCTAssertEqual(model.machineHistory.count, 24)
        XCTAssertEqual(model.data?.header.busyPercent ?? 0, 60, accuracy: 0.1)
        XCTAssertEqual(model.ownCPU ?? 0, 50, accuracy: 0.1)
        XCTAssertEqual(model.severity, .orange)
    }

    func testOnlyOneRefreshAtATime() async {
        let script = Script(reading())
        let model = model(script)
        async let first: Void = model.refresh()
        async let second: Void = model.refresh()
        _ = await (first, second)
        XCTAssertEqual(script.count, 1)
    }

    func testUnknownCPUReadsAsZeroInTheSparkline() async {
        let model = model(Script(reading([fakeProcess(nobody)], sessions: [session(nobody)])))
        await model.refresh()
        XCTAssertEqual(model.history[liveID]?.count, 1)
        XCTAssertEqual(model.history[liveID]?.first, 0)
    }

    func testStartSamplesUntilTheModelGoesAway() async throws {
        defaults.set(0.01, forKey: "interval")
        let child = try Child()
        kill(child.pid, SIGSTOP)
        await eventually("child stopped") { child.isStopped }
        XCTAssertTrue(
            pauses.save([
                "old": [
                    PausedProcess(
                        pid: child.pid, startedAt: try XCTUnwrap(ProcInfo.startTime(child.pid)))
                ]
            ]))
        let script = Script(reading())
        var model: Model? = model(script)
        model?.start()
        model?.start()
        XCTAssertTrue(pauses.load().isEmpty, "A previous run's pauses are undone at launch")
        await eventually("child resumed") { !child.isStopped }
        await eventually("three readings") { script.count >= 3 }
        let released = WeakModel(value: model)
        model = nil
        await eventually("model released") { released.value == nil }
    }

    // MARK: settings

    func testSettingsPersist() {
        let first = model(Script(reading()))
        XCTAssertEqual(first.interval, 3)
        XCTAssertEqual(first.indicator, .cores)
        first.interval = 10
        first.indicator = .ring
        let second = model(Script(reading()))
        XCTAssertEqual(second.interval, 10)
        XCTAssertEqual(second.indicator, .ring)
        defaults.set("unknown", forKey: "indicator")
        XCTAssertEqual(model(Script(reading())).indicator, .cores)
    }

    func testLoginItem() {
        let model = model(Script(reading()))
        XCTAssertFalse(model.startsAtLogin)
        model.setStartsAtLogin(true)
        XCTAssertTrue(model.startsAtLogin)
        model.setStartsAtLogin(false)
        XCTAssertFalse(model.startsAtLogin)
        XCTAssertNil(model.message)
        login.refuses = true
        model.setStartsAtLogin(true)
        XCTAssertEqual(model.message, "Login item: Refused. Install into /Applications first.")
    }

    func testDefaultsPointAtTheRealMachine() {
        // Built, never used: reading or signalling through these would touch this Mac.
        let machine = Machine()
        XCTAssertEqual(machine.pauses.url, PauseStore.standard.url)
        XCTAssertTrue(machine.pauses.url.path.hasSuffix("Application Support/Culprit/paused.json"))
        XCTAssertEqual(machine.gracePeriod, 5)
        XCTAssertNil(Model.shared.data)
    }

    // MARK: pausing

    func testPauseAndResumeAWholeSession() async throws {
        let root = try Child()
        let tool = try Child()
        let late = try Child()
        let other = try Child()
        func sample(_ children: [Child]) -> RawSample {
            reading(
                children.map { $0.sample() } + [fakeProcess(getpid())],
                environments: children.map { stamp($0.pid, by: root.pid) }
                    + [stamp(getpid(), by: root.pid)],
                sessions: [session(root.pid), session(other.pid, "other")])
        }
        // `late` was forked between the first reading and the stop. `other` is a session of
        // its own that this one started, and Culprit itself sits in the group too.
        let model = model(
            Script(sample([root, tool, other]), sample([root, tool, late, other])))
        await model.pause(live)
        XCTAssertNil(model.message)
        XCTAssertEqual(model.paused[liveID]?.map(\.pid), [root.pid, tool.pid, late.pid])
        XCTAssertEqual(pauses.load()[liveID]?.count, 3)
        await eventually("all stopped") { [root, tool, late].allSatisfy(\.isStopped) }
        XCTAssertFalse(other.isStopped, "Another session keeps running")
        let recorded = model.paused
        await model.pause(live)
        XCTAssertEqual(model.paused, recorded, "Already paused")

        await model.resume(live)
        await eventually("all running") { ![root, tool, late].contains(where: \.isStopped) }
        XCTAssertTrue(model.paused.isEmpty)
        XCTAssertTrue(pauses.load().isEmpty)
    }

    func testResumeWithoutARecordAndWithoutASession() async throws {
        let root = try Child()
        kill(root.pid, SIGSTOP)
        await eventually("stopped") { root.isStopped }
        let running = model(Script(reading([root.sample()], sessions: [session(root.pid)])))
        await running.resume(live)
        await eventually("resumed") { !root.isStopped }
        let ended = model(Script(reading()))
        await ended.resume(live)
        XCTAssertNil(ended.message)
    }

    func testOnePauseOrResumeAtATime() async throws {
        let root = try Child()
        let gate = DispatchSemaphore(value: 0)
        let model = model(
            Script(reading([root.sample()], sessions: [session(root.pid)]), gate: gate))
        let pause = Task { await model.pause(live) }
        await eventually("pausing") { !model.pausing.isEmpty }
        await model.pause(live)
        await model.resume(live)
        gate.signal()
        await pause.value
        XCTAssertEqual(model.paused.count, 1)
        XCTAssertTrue(model.pausing.isEmpty)
        model.resumeAllNow()
        await eventually("resumed") { !root.isStopped }
        XCTAssertTrue(model.paused.isEmpty && pauses.load().isEmpty)
    }

    func testPauseRefusals() async throws {
        let cases: [(RawSample, String)] = [
            (
                reading(source: .unavailable),
                "The session list could not be read, so pausing is off."
            ),
            (reading(), "That session has ended."),
            (reading([fakeProcess(getpid())], sessions: [session(getpid())]), "Nothing to pause."),
            (
                reading([fakeProcess(nobody)], sessions: [session(nobody)]), "Nothing to pause."
            ),
        ]
        for (sample, message) in cases {
            let model = model(Script(sample))
            await model.pause(live)
            XCTAssertEqual(model.message, message)
            XCTAssertTrue(model.paused.isEmpty)
            XCTAssertTrue(pauses.load().isEmpty)
        }
    }

    func testASessionThatEndsWhilePausingStaysRecorded() async throws {
        let root = try Child()
        let model = model(
            Script(
                reading([root.sample(), fakeProcess(root.pid)], sessions: [session(root.pid)]),
                reading()))
        await model.pause(live)
        XCTAssertEqual(model.paused[liveID]?.map(\.pid), [root.pid])
        XCTAssertEqual(pauses.load().count, 1, "The next launch can still resume it")
        model.resumeAllNow()
        await eventually("resumed") { !root.isStopped }
    }

    func testNothingIsPausedWithoutARecordOnDisk() async throws {
        // A file where the folder should be.
        try scratch.file("state", "")
        let root = try Child()
        let model = model(Script(reading([root.sample()], sessions: [session(root.pid)])))
        await model.pause(live)
        XCTAssertEqual(
            model.message, "Could not record the pause on disk, so nothing was paused.")
        XCTAssertTrue(model.paused.isEmpty)
        XCTAssertFalse(root.isStopped)
    }

    func testLateProcessesNeedARecordToo() async throws {
        let root = try Child()
        let late = try Child()
        let state = scratch.url.appendingPathComponent("state")
        func sample(_ children: [Child]) -> RawSample {
            reading(
                children.map { $0.sample() },
                environments: children.map { stamp($0.pid, by: root.pid) },
                sessions: [session(root.pid)])
        }
        let model = model(
            Script(
                [sample([root]), sample([root, late])],
                before: { taken in
                    // The disk stops accepting the record between the two readings.
                    guard taken == 1 else { return }
                    try? FileManager.default.removeItem(at: state)
                    try? "".write(to: state, atomically: true, encoding: .utf8)
                }))
        await model.pause(live)
        XCTAssertTrue(root.isStopped)
        XCTAssertFalse(late.isStopped)
        model.resumeAllNow()
    }

    func testAPauseEndsWithItsSession() async throws {
        let root = try Child()
        let tool = try Child()
        let sample = reading(
            [root.sample(), tool.sample()], environments: [stamp(tool.pid, by: root.pid)],
            sessions: [session(root.pid)])
        let model = model(Script(sample))
        await model.pause(live)
        await eventually("stopped") { tool.isStopped }
        root.end()
        await model.refresh()
        XCTAssertTrue(model.paused.isEmpty)
        await eventually("what it left behind runs again") { !tool.isStopped }
        XCTAssertTrue(pauses.load().isEmpty)
    }

    func testASnapshotNeverTouchesAnotherCulpritsPauses() async throws {
        let gone = PausedProcess(pid: nobody, startedAt: Date())
        XCTAssertTrue(pauses.save(["gone": [gone], "empty": []]))
        let model = model(Script(reading()))
        model.showRecordedPauses()
        XCTAssertEqual(model.paused.count, 2)
        await model.refresh()
        XCTAssertTrue(model.paused.isEmpty)
        XCTAssertEqual(pauses.load().count, 2, "The record belongs to the running app")
    }

    func testPauseStore() throws {
        XCTAssertTrue(pauses.load().isEmpty)
        pauses.recover()
        XCTAssertTrue(pauses.save([:]))
        try scratch.file("state/p.json", "not json")
        XCTAssertTrue(pauses.load().isEmpty)
        let child = try Child()
        let started = try XCTUnwrap(ProcInfo.startTime(child.pid))
        XCTAssertEqual(
            PauseStore.resume([
                PausedProcess(pid: child.pid, startedAt: started),
                PausedProcess(pid: child.pid, startedAt: started.addingTimeInterval(1)),
                PausedProcess(pid: nobody, startedAt: started),
            ]), 1, "A recycled pid is never signalled")
    }

    // MARK: leftovers

    private let left = AttributionKey.orphan(repo: "repo", worktree: "wt")
    private let worktree = "/r/repo/.claude/worktrees/wt"

    func testStopLeftovers() async throws {
        let child = try Child()
        let folder = worktree
        // The process table can list one pid twice while it changes. The first one counts.
        let sample = reading(
            [child.sample(), fakeProcess(child.pid)],
            environments: [stamp(child.pid, by: nobody, in: folder)],
            containers: [compose("db", in: folder)])
        let gate = DispatchSemaphore(value: 0)
        let model = model(Script(sample, reading(), gate: gate))
        let task = Task { await model.stop([left]) }
        await eventually("shown as stopping") { model.stopping == ["\(left)"] }
        gate.signal()
        await task.value
        XCTAssertTrue(model.stopping.isEmpty)
        XCTAssertNil(model.message)
        await eventually("terminated") { !child.process.isRunning }
        XCTAssertEqual(child.process.terminationStatus, SIGTERM)
        let log = try String(
            contentsOf: scratch.url.appendingPathComponent("reap.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("SIGTERM pid=\(child.pid)") && log.contains("container=db"))
    }

    func testStopReportsWhatWouldNotStop() async throws {
        // Ignores the polite signal, and this machine refuses the other one.
        let child = try Child("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 0.05; done"])
        try await Task.sleep(for: .milliseconds(300))
        let sample = reading(
            [child.sample()], environments: [stamp(child.pid, by: nobody, in: worktree)],
            containers: [compose("db", in: worktree)])
        var machine = machine(Script(sample))
        machine.signal = { pid, signal in signal == SIGKILL ? -1 : kill(pid, signal) }
        machine.stopContainer = { _ in false }
        let model = model(machine)
        await model.stop([left])
        XCTAssertEqual(
            model.message, "1 process(es) would not stop; 1 container(s) would not stop.")
        XCTAssertTrue(child.process.isRunning)
    }

    func testStopSparesLiveWork() async throws {
        let paused = try Child()
        let recycled = try Child()
        let sample = reading(
            [
                paused.sample(), fakeProcess(recycled.pid), fakeProcess(nobody + 1),
                fakeProcess(getpid()),
            ],
            environments: [paused.pid, recycled.pid, nobody + 1, getpid()].map {
                stamp($0, by: nobody, in: worktree)
            },
            containers: [compose("db", in: worktree)],
            sessions: [session(nobody + 5, cwd: worktree)])
        var machine = machine(Script(sample))
        machine.stopContainer = { _ in
            XCTFail("A live session uses this container")
            return true
        }
        XCTAssertTrue(
            pauses.save([
                "held": [
                    PausedProcess(pid: paused.pid, startedAt: paused.sample().startedAt)
                ]
            ]))
        let model = model(machine)
        model.showRecordedPauses()
        await model.stop([left])
        XCTAssertEqual(
            model.message, "Kept 1 container(s) a live session in the same worktree uses.")
        XCTAssertTrue(paused.process.isRunning)
        XCTAssertTrue(recycled.process.isRunning, "Same pid, different process")
    }

    func testStopWithNothingLeft() async {
        let gone = model(Script(reading()))
        await gone.stop([left])
        XCTAssertEqual(gone.message, "Nothing left to stop.")

        let folder = worktree
        let onlyCulprit = model(
            Script(
                reading(
                    [fakeProcess(getpid())], environments: [stamp(getpid(), by: nobody, in: folder)]
                )))
        await onlyCulprit.stop([left])
        XCTAssertEqual(onlyCulprit.message, "Nothing left to stop.", "Culprit never stops itself")

        let blind = model(Script(reading(source: .unavailable)))
        await blind.stop([left])
        XCTAssertEqual(
            blind.message,
            "The session list could not be read, so live sessions could look abandoned.")
    }

    func testWorktreeOfAPath() {
        XCTAssertEqual(Model.worktree(of: worktree + "/apps"), "repo/wt")
        XCTAssertNil(Model.worktree(of: "/r/repo"))
    }

    // MARK: menu bar icon

    func testBusiestAppIcon() async throws {
        let start = Date()
        let app = try scratch.folder("Busy.app/Contents/MacOS")
        let binary = app.appendingPathComponent("Busy")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)
        let bundled = try Child(binary.path)
        func icon(agent: Double, app: Double) async -> NSImage? {
            func at(_ time: Double) -> RawSample {
                reading(
                    [
                        fakeProcess(nobody, cpuTime: time * agent / 100),
                        fakeProcess(nobody + 1, cpuTime: 0),
                        bundled.sample(cpuTime: time * app / 100),
                        fakeProcess(nobody + 2, cpuTime: time * app / 200),
                    ],
                    sessions: [session(nobody), session(nobody + 1, "idle")],
                    at: start.addingTimeInterval(time))
            }
            let first = at(0)
            let second = at(10)
            let model = model(Script(first, second))
            await model.refresh()
            await model.refresh()
            return model.busiestAppIcon
        }
        let quiet = await icon(agent: 10, app: 10)
        XCTAssertNil(quiet)
        let agent = await icon(agent: 60, app: 200)
        XCTAssertEqual(
            agent?.tiffRepresentation,
            NSWorkspace.shared.icon(for: .applicationBundle).tiffRepresentation, "No bundle")
        let other = await icon(agent: 10, app: 200)
        XCTAssertEqual(other?.size, NSSize(width: 20, height: 20), "The app's own icon")
    }
}
