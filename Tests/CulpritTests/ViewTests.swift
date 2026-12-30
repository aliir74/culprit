import AppKit
import ClaudeTopKit
import SwiftUI
import XCTest

@testable import Culprit

@MainActor
final class ViewTests: CulpritTestCase {
    private func agent(
        _ id: String = "a", subtitle: String? = "main", detail: String? = "apps/web · 2× vitest",
        cpu: Double? = 60, app: String? = nil, paths: [PanelData.PathLine] = []
    ) -> PanelData.AgentRow {
        PanelData.AgentRow(
            id: id, key: .session(uuid: id), title: "repo", subtitle: subtitle, detail: detail,
            cpu: cpu, rss: 200 << 20, appBundle: app, folder: "/r", paths: paths)
    }
    private func path(_ path: String) -> PanelData.PathLine {
        PanelData.PathLine(path: path, display: path, cpu: 12, rss: 1, names: "node")
    }
    private func header(
        busy: Double? = 50, cores: Double? = 4, count: Int = 8, queued: Double = 3,
        unaccounted: Double? = 1
    ) -> PanelData.Header {
        PanelData.Header(
            busyPercent: busy, busyCores: cores, cpuCount: count, queuedThreads: queued,
            memUsed: 8 << 30, memTotal: 16 << 30, agentCores: 1.5, unaccountedCores: unaccounted,
            hiddenProcesses: 5, totalProcesses: 10)
    }

    // MARK: formatting

    func testFigures() {
        XCTAssertEqual(
            [nil, 0, 4.25, 9.99, 10.4, 239].map(Fmt.cpu),
            ["—", "0%", "4.2%", "10.0%", "10%", "239%"])
        XCTAssertEqual(Fmt.mem(200 << 20), "200M")
        XCTAssertEqual(Fmt.mem(1536 << 20), "1.5G")
        XCTAssertEqual(Fmt.gb(8 << 30), "8.0 GB")
        XCTAssertEqual([5, 120, 7200, 200_000].map(Fmt.age), ["1m", "2m", "2h", "2d"])
        XCTAssertEqual(
            [nil, 10, 50, 150].map(Fmt.rowColor), [.secondary, .primary, .orange, .red])
    }

    func testSeverity() {
        XCTAssertEqual(header(busy: nil).severity, .secondary)
        XCTAssertEqual(header(busy: 40).severity, .green)
        XCTAssertEqual(header(busy: 60).severity, .orange)
        XCTAssertEqual(header(busy: 90).severity, .red)
        XCTAssertEqual(header(busy: 40, queued: 17).severity, .red, "A long queue is overload")
    }

    // MARK: menu bar

    func testMenuBarStyles() async {
        let start = Date()
        let model = model(
            Script(
                (1...4).map { step in
                    let step = Double(step)
                    return reading(
                        [fakeProcess(nobody, cpuTime: step)], sessions: [session(nobody)],
                        at: start.addingTimeInterval(step),
                        ticks: CPUTicks(
                            user: UInt64(step) * 90, system: 0, idle: UInt64(step) * 10, nice: 0))
                }))
        // Keep one label mounted, just as MenuBarExtra does between samples.
        let bar = Stage(MenuBarLabel(model: model))
        defer { bar.close() }
        await bar.settle()
        let waiting = bar.pixels()
        let unknown = picture(MenuBarLabel(model: model))
        await model.refresh()
        XCTAssertEqual(picture(MenuBarLabel(model: model)), unknown, "Still nothing to show")
        for _ in 0..<3 { await model.refresh() }
        await bar.settle()
        let sampled = bar.pixels()
        XCTAssertNotEqual(sampled, waiting)
        let drawn = Set(
            IndicatorStyle.allCases.map { picture(MenuBarLabel(model: model, style: $0)) })
        XCTAssertEqual(drawn.count, IndicatorStyle.allCases.count)
        XCTAssertFalse(drawn.contains(unknown))
        XCTAssertEqual(Set(IndicatorStyle.allCases.map(\.title)).count, 5)
        XCTAssertEqual(Set(IndicatorStyle.allCases.map(\.id)).count, 5)
        model.indicator = .ring
        await bar.settle()
        XCTAssertNotEqual(bar.pixels(), sampled)
        XCTAssertEqual(
            picture(MenuBarLabel(model: model)), picture(MenuBarLabel(model: model, style: .ring)))
    }

    func testBusiestAppStyleWithAQuietMachine() async {
        let start = Date()
        let model = model(
            Script(
                (1...4).map { step in
                    let step = Double(step)
                    return reading(
                        at: start.addingTimeInterval(step),
                        ticks: CPUTicks(
                            user: UInt64(step), system: 0, idle: UInt64(step) * 9, nice: 0))
                }))
        await model.refresh()
        await model.refresh()
        XCTAssertNil(model.busiestAppIcon)
        XCTAssertEqual(
            picture(MenuBarLabel(model: model, style: .culprit)),
            picture(Image(systemName: "magnifyingglass")))
    }

    func testMenuBarPictures() {
        XCTAssertNotEqual(
            picture(MenuBarLabel.picture(Color.red.frame(width: 9, height: 9), scale: nil)),
            picture(MenuBarLabel.picture(EmptyView())), "An empty drawing falls back to a symbol")
        XCTAssertNotEqual(
            picture(CoreColumns(busyCores: 4, cpuCount: 8, color: .red)),
            picture(CoreColumns(busyCores: 16, cpuCount: 32, color: .red)), "At most 16 columns")
        XCTAssertNotEqual(
            picture(LoadGraph(values: [10], color: .red)),
            picture(LoadGraph(values: [10, 90], color: .red)))
        XCTAssertNotEqual(
            picture(LoadRing(busy: 50, color: .red, overloaded: true)),
            picture(LoadRing(busy: 50, color: .red, overloaded: false)))
    }

    // MARK: panel pieces

    func testHeaderAndSections() {
        XCTAssertNotEqual(
            picture(HeaderView(header: header()).frame(width: 380)),
            picture(
                HeaderView(header: header(busy: nil, cores: nil, unaccounted: nil))
                    .frame(width: 380)))
        XCTAssertTrue(HeaderView(header: header()).explanation.contains("1.0 busy cores"))
        XCTAssertFalse(
            HeaderView(header: header(unaccounted: nil)).explanation.contains("busy cores"))
        XCTAssertNotEqual(
            picture(SectionTitle(title: "A", trailing: nil).frame(width: 200)),
            picture(SectionTitle(title: "A", trailing: "CPU").frame(width: 200)))
        XCTAssertNotEqual(
            picture(Sparkline(values: [1, 80]).frame(width: 44, height: 16)),
            picture(Sparkline(values: [1, 80], dimmed: true).frame(width: 44, height: 16)))
        XCTAssertNotEqual(
            picture(Sparkline(values: nil).frame(width: 44, height: 16)),
            picture(Sparkline(values: [1, 80]).frame(width: 44, height: 16)))
    }

    func testIcons() {
        let finder = "/System/Library/CoreServices/Finder.app"
        XCTAssertNil(IconCache.icon(for: "/nowhere.app"))
        XCTAssertNotNil(IconCache.icon(for: finder))
        XCTAssertTrue(IconCache.icon(for: finder) === IconCache.icon(for: finder))
        XCTAssertNotEqual(
            picture(AppIcon(bundle: finder, fallback: "terminal")),
            picture(AppIcon(bundle: "/nowhere.app", fallback: "terminal")))
    }

    func testHoverShadesTheRow() {
        let row = Color.clear.frame(width: 50, height: 20)
        XCTAssertNotEqual(
            picture(row.modifier(HoverHighlight(hovering: true))),
            picture(row.modifier(HoverHighlight())))
        var value = false
        Binding(get: { value }, set: { value = $0 }).set(true)
        XCTAssertTrue(value)
    }

    private final class FakeFinder: FolderOpener {
        var opened = [String]()
        func selectFile(_ fullPath: String?, inFileViewerRootedAtPath rootFullPath: String) -> Bool
        {
            opened.append(rootFullPath)
            return true
        }
    }

    private func row(
        _ row: PanelData.AgentRow, expanded: Bool = false, paused: Bool = false, busy: Bool = false,
        canPause: Bool = true, finder: FakeFinder? = nil, togglePause: @escaping () -> Void = {},
        toggle: @escaping () -> Void = {}
    ) -> some View {
        AgentRowView(
            row: row, history: [1, 60], expanded: expanded, paused: paused, busy: busy,
            canPause: canPause, finder: finder ?? FakeFinder(), togglePause: togglePause,
            toggle: toggle
        ).frame(width: 380)
    }

    func testAgentRowStates() async {
        let plain = row(agent())
        let states: [Data] = [
            picture(plain),
            picture(row(agent(subtitle: nil))),
            picture(row(agent(detail: nil))),
            picture(row(agent(detail: nil), paused: true)),
            picture(row(agent(), paused: true)),
            picture(row(agent(paths: [path("/r/web")]), expanded: true)),
            picture(row(agent(cpu: nil))),
        ]
        XCTAssertEqual(Set(states).count, states.count, "Every state looks different")
        for view in [row(agent(), busy: true), row(agent(), canPause: false)] {
            let stage = Stage(view)
            XCTAssertGreaterThan(stage.size.height, 0)
            stage.close()
        }
    }

    func testAgentRowClicks() async {
        var pauses = 0
        var toggles = 0
        let finder = FakeFinder()
        let stage = Stage(
            row(
                agent(paths: [path(""), path("/"), path("/r/web")]), expanded: true, finder: finder,
                togglePause: { pauses += 1 }, toggle: { toggles += 1 }))
        await stage.click(x: -25, y: 20)
        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(toggles, 0, "Pausing does not open the row")
        await stage.click("the row", x: 120) { toggles == 1 }
        await stage.click("a folder", x: 60, from: 40) { !finder.opened.isEmpty }
        XCTAssertEqual(finder.opened, ["/r/web"], "Unknown folders and / stay closed")
        stage.close()

        var blocked = 0
        let off = Stage(row(agent(), canPause: false, togglePause: { blocked += 1 }))
        for y in stride(from: CGFloat(4), to: 40, by: 6) { await off.click(x: -25, y: y) }
        XCTAssertEqual(blocked, 0)
        off.close()
        let frozen = Stage(
            row(agent(), paused: true, canPause: false, togglePause: { blocked += 1 }))
        await frozen.click("resume without a session list", x: -25) { blocked == 1 }
        frozen.close()
    }

    func testAppRow() {
        func row(_ count: Int) -> Data {
            picture(
                AppRowView(
                    row: PanelData.AppRow(
                        id: "a", name: "Chrome", appBundle: nil, cpu: 3, rss: 1, count: count)
                ).frame(width: 380))
        }
        XCTAssertNotEqual(row(1), row(28))
    }

    // MARK: leftovers

    private func leftover(_ id: String, detail: String? = "node", age: Double? = 90)
        -> PanelData.LeftoverRow
    {
        PanelData.LeftoverRow(
            id: "\(AttributionKey.orphan(repo: "r", worktree: id))",
            key: .orphan(repo: "r", worktree: id), title: id, detail: detail, cpu: 1, rss: 1 << 20,
            containers: 0, age: age)
    }

    func testLeftoversPanel() async {
        let script = Script(reading())
        let model = model(script)
        let none = Stage(LeftoversView(model: model, rows: [], canStop: true))
        XCTAssertEqual(none.size.height, 0)
        none.close()

        let rows = [leftover("one"), leftover("two", detail: nil, age: nil)]
        let view = LeftoversView(model: model, rows: rows, canStop: true).frame(width: 380)
        let stage = Stage(view)
        let closed = stage.size.height
        await stage.click("the title", x: 60) { stage.size.height > closed }
        let open = stage.size.height
        await stage.click("the title again", x: 60) { stage.size.height < open }

        await stage.click("Clean up", x: -60) { stage.size.height > closed }
        XCTAssertEqual(script.count, 0, "Asks first")
        // Now Cancel and Stop are where Clean up was.
        let asking = stage.pixels()
        await stage.click("Cancel", x: -110) { stage.pixels() != asking }
        XCTAssertEqual(script.count, 0)
        await stage.click("Clean up again", x: -60) { stage.pixels() == asking }
        await stage.click("Stop 2", x: -50) { !model.stopping.isEmpty || script.count > 0 }
        await eventually("both looked for") { model.message == "Nothing left to stop." }
        XCTAssertEqual(script.count, 3, "One reading per group, then a refresh")

        // The button on one row.
        model.message = nil
        await stage.settle()
        await stage.click("stop one", x: -33, from: 44) {
            script.count > 3 || !model.stopping.isEmpty
        }
        await eventually("one looked for") { model.message != nil }
        XCTAssertEqual(script.count, 5)
        stage.close()

        let single = Stage(
            LeftoversView(model: model, rows: [rows[1]], canStop: false).frame(width: 380))
        let before = script.count
        for y in stride(from: CGFloat(4), to: 50, by: 6) { await single.click(x: -60, y: y) }
        XCTAssertEqual(script.count, before, "Off without a session list")
        single.close()
    }

    func testLeftoverBeingStopped() async throws {
        let child = try Child()
        let folder = "/r/r/.claude/worktrees/one"
        let sample = reading(
            [child.sample()], environments: [stamp(child.pid, by: nobody, in: folder)])
        let gate = DispatchSemaphore(value: 0)
        let model = model(Script(sample, gate: gate))
        let stage = Stage(
            LeftoversView(model: model, rows: [leftover("one")], canStop: true).frame(width: 380))
        let closed = stage.size.height
        await stage.click("the title", x: 60) { stage.size.height > closed }
        let idle = stage.pixels()
        let stop = Task { await model.stop([.orphan(repo: "r", worktree: "one")]) }
        await eventually("stopping") { !model.stopping.isEmpty }
        await stage.settle()
        XCTAssertNotEqual(stage.pixels(), idle, "Shows progress")
        gate.signal()
        await stop.value
        stage.close()
    }

    // MARK: whole panel

    private func crowded(sessions: Int, others: Int, root: Child? = nil) -> Script {
        let start = Date()
        let sample = reading(
            (root.map { [$0.sample()] } ?? [])
                + (0..<sessions).map { fakeProcess(nobody + Int32($0)) }
                + (0..<others).map {
                    fakeProcess(nobody + 100 + Int32($0), command: "/bin/other\($0)")
                },
            sessions: (root.map { [session($0.pid, "root")] } ?? [])
                + (0..<sessions).map { session(nobody + Int32($0), "s\($0)") }, at: start)
        return Script(sample)
    }

    func testPanelBeforeTheFirstReading() async {
        let model = model(crowded(sessions: 0, others: 1))
        let stage = Stage(PanelView(model: model))
        let measuring = stage.pixels()
        await model.refresh()
        await stage.settle()
        XCTAssertNotEqual(stage.pixels(), measuring)
        let height = stage.size.height
        model.message = "Something to say"
        await stage.settle()
        XCTAssertGreaterThan(stage.size.height, height)
        stage.close()
    }

    func testPanelShowsMoreAgents() async {
        let model = model(crowded(sessions: 7, others: 1))
        await model.refresh()
        let cut = Stage(PanelView(model: model))
        let all = Stage(PanelView(model: model, flat: true))
        // Rows open on the way down, so close in on the button from below the last one.
        let short = cut.size.height
        XCTAssertGreaterThan(all.size.height, short, "A snapshot shows every session")
        for y in stride(from: short - 60, to: 60, by: -6) {
            await cut.click(x: 60, y: y)
            if cut.size.height > short { break }
        }
        XCTAssertEqual(cut.size.height, all.size.height, accuracy: 1)
        cut.close()
        all.close()
    }

    func testMoreApps() async {
        let model = model(crowded(sessions: 0, others: 8))
        await model.refresh()
        let stage = Stage(PanelView(model: model, flat: true))
        let short = stage.size.height
        await stage.click("More apps", x: 60) { stage.size.height > short }
        let long = stage.size.height
        await stage.click("Show fewer", x: 60) { stage.size.height < long }
        XCTAssertEqual(stage.size.height, short)
        stage.close()
    }

    func testPanelOpensARow() async {
        let model = model(crowded(sessions: 1, others: 1))
        await model.refresh()
        let stage = Stage(PanelView(model: model, flat: true))
        let closed = stage.size.height
        await stage.click("a session", x: 120) { stage.size.height > closed }
        let open = stage.size.height
        await stage.click("the session again", x: 120) { stage.size.height < open }
        stage.close()
    }

    func testPanelPausesAndResumes() async throws {
        let root = try Child()
        let model = model(crowded(sessions: 0, others: 0, root: root))
        await model.refresh()
        let stage = Stage(PanelView(model: model, flat: true))
        await stage.click("pause", x: -25) { !model.pausing.isEmpty || !model.paused.isEmpty }
        await eventually("paused") { model.pausing.isEmpty && !model.paused.isEmpty }
        XCTAssertTrue(root.isStopped)
        await stage.settle()
        await stage.click("resume", x: -25) { !model.pausing.isEmpty || model.paused.isEmpty }
        await eventually("resumed") { model.pausing.isEmpty && model.paused.isEmpty }
        XCTAssertFalse(root.isStopped)
        stage.close()
    }

    func testAPausedSessionIsNeverHidden() async throws {
        let root = try Child()
        // Six busier sessions push the paused one past the first five.
        let start = Date()
        func sample(_ time: Double) -> RawSample {
            reading(
                (0..<6).map { fakeProcess(nobody + Int32($0), cpuTime: time) } + [root.sample()],
                sessions: (0..<6).map { session(nobody + Int32($0), "s\($0)") }
                    + [session(root.pid, "root")], at: start.addingTimeInterval(time))
        }
        let model = model(Script((0..<8).map { sample(Double($0)) }))
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(model.data?.agents.last?.id, "\(AttributionKey.session(uuid: "root"))")
        let stage = Stage(PanelView(model: model))
        let before = stage.size.height
        await model.pause(.session(uuid: "root"))
        await stage.settle()
        XCTAssertGreaterThan(stage.size.height, before)
        stage.close()
        model.resumeAllNow()
    }

    // MARK: settings and app

    func testSettingsMenu() async {
        let model = model(Script(reading()))
        let stage = Stage(
            VStack(alignment: .leading) { SettingsMenu(model: model) }.fixedSize())
        // Straight to the last two controls: a click on a picker would open its menu.
        let height = stage.size.height
        for y in stride(from: height - 4, to: 0, by: -6) {
            await stage.click(x: 20, y: y)
            if app.quits > 0 { break }
        }
        XCTAssertEqual(app.quits, 1)
        for y in stride(from: height - 28, to: 0, by: -4) {
            await stage.click(x: 8, y: y)
            if model.startsAtLogin { break }
        }
        XCTAssertTrue(model.startsAtLogin)
        stage.close()
    }

    func testAppScene() {
        _ = CulpritApp().body
        XCTAssertNil(Model.shared.data, "Building the scene starts nothing")
    }

    func testLaunchAndQuit() async throws {
        let child = try Child()
        let script = Script(reading([child.sample()], sessions: [session(child.pid)]))
        let model = model(script)
        let delegate = AppDelegate()
        let note = Notification(name: NSApplication.didFinishLaunchingNotification)
        delegate.model = model
        delegate.arguments = ["Culprit", "--snapshot"]
        delegate.applicationDidFinishLaunching(note)
        XCTAssertNil(delegate.snapshot, "--snapshot needs a path")
        await eventually("sampling") { script.count > 0 }
        await model.pause(.session(uuid: "live"))
        XCTAssertTrue(child.isStopped)
        delegate.applicationWillTerminate(note)
        XCTAssertTrue(child.isStopped, "A snapshot leaves pauses alone")
        delegate.arguments = ["Culprit"]
        delegate.applicationWillTerminate(note)
        await eventually("resumed at quit") { !child.isStopped }
    }

    func testSnapshot() async throws {
        let model = model(crowded(sessions: 7, others: 8))
        let out = scratch.url.appendingPathComponent("out.png")
        let delegate = AppDelegate()
        delegate.model = model
        delegate.arguments = ["Culprit", "--snapshot", out.path]
        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification))
        await delegate.snapshot?.value
        XCTAssertEqual(app.quits, 1)
        for name in ["out.png", "out-menubar.png"] {
            let image = NSImage(contentsOf: scratch.url.appendingPathComponent(name))
            XCTAssertGreaterThan(try XCTUnwrap(image).size.width, 100, name)
        }
    }
}
