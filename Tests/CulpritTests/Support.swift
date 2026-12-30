import AppKit
import ClaudeTopKit
import ServiceManagement
import SwiftUI
import XCTest

@testable import Culprit

/// Stands in for the shared application, so nothing takes focus and quitting only records.
final class QuietApp: NSApplication {
    var quits = 0
    override func terminate(_ sender: Any?) { quits += 1 }

    static func install() -> QuietApp {
        let app = QuietApp.shared as! QuietApp
        app.setActivationPolicy(.prohibited)
        app.quits = 0
        return app
    }
}

/// A folder that lives as long as one test.
final class Scratch {
    let url: URL
    init() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CulpritTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The kernel reports real paths, and /var is a link to /private/var.
        let real = try XCTUnwrap(realpath(folder.path, nil))
        defer { free(real) }
        url = URL(fileURLWithPath: String(cString: real))
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    func folder(_ path: String) throws -> URL {
        let folder = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    @discardableResult
    func file(_ path: String, _ text: String) throws -> URL {
        let file = url.appendingPathComponent(path)
        _ = try folder((path as NSString).deletingLastPathComponent)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }
}

/// A real process this test started. The only kind of process the tests ever signal.
final class Child {
    let process = Process()
    var pid: Int32 { process.processIdentifier }

    init(
        _ executable: String = "/bin/sleep", _ arguments: [String] = ["600"], in folder: URL? = nil
    )
        throws
    {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        try process.run()
    }
    deinit { end() }

    func end() {
        guard process.isRunning else { return }
        kill(pid, SIGKILL)
        process.waitUntilExit()
    }

    /// `ps` state: T is stopped, S is sleeping.
    var isStopped: Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status == UInt32(SSTOP)
    }

    func sample(cpuTime: TimeInterval = 0, command: String = "/bin/sleep 600") -> ProcessSample {
        fakeProcess(pid, startedAt: ProcInfo.startTime(pid)!, cpuTime: cpuTime, command: command)
    }
}

/// Above macOS's highest pid, so it can never name a real process.
let nobody: Int32 = 9_000_000

func fakeProcess(
    _ pid: Int32, parent: Int32 = 1, startedAt: Date = Date(timeIntervalSince1970: 1_000_000),
    cpuTime: TimeInterval = 0, rss: UInt64 = 1_048_576, command: String = "/bin/sleep 600"
) -> ProcessSample {
    ProcessSample(
        pid: pid, ppid: parent, rssBytes: rss, cpuTime: cpuTime, startedAt: startedAt,
        command: command)
}

func session(_ pid: Int32, _ id: String = "live", cwd: String = "/tmp", prompt: String? = nil)
    -> SessionInfo
{
    SessionInfo(pid: pid, cwd: cwd, sessionID: id, startedAt: Date(), promptPreview: prompt)
}

/// The environment of a process that session `spawner` started.
func stamp(_ pid: Int32, by spawner: Int32, in folder: String? = nil) -> ProcessEnvironment {
    ProcessEnvironment(
        pid: pid, messagingSocket: "/tmp/cc-socks/\(spawner).sock", hostSessionID: nil,
        entrypoint: nil, pwd: folder)
}

func compose(_ id: String, in folder: String) -> ContainerInfo {
    ContainerInfo(
        id: id, name: id, image: "postgres",
        labels: ["com.docker.compose.project.working_dir": folder], cpuPercent: nil, rssBytes: nil)
}

func reading(
    _ processes: [ProcessSample] = [], environments: [ProcessEnvironment] = [],
    containers: [ContainerInfo] = [], sessions: [SessionInfo] = [],
    source: Roster.Source = .live, at time: Date = Date(), ticks: CPUTicks? = nil
) -> RawSample {
    RawSample(
        processes: processes, processesReadAt: time,
        environments: Dictionary(uniqueKeysWithValues: environments.map { ($0.pid, $0) }),
        containers: containers, roster: Roster(sessions: sessions, source: source),
        machine: MachineInfo(
            cpuCount: 8, memTotalBytes: 16 << 30, memUsedBytes: 8 << 30, loadAverage1: 3,
            capturedAt: time, processCount: processes.count + 5, cpuTicks: ticks))
}

/// Hands out prepared readings in order, then repeats the last one.
final class Script: @unchecked Sendable {
    private let lock = NSLock()
    private let readings: [RawSample]
    private let before: @Sendable (Int) -> Void
    private var taken = 0
    var count: Int { lock.withLock { taken } }

    /// `before` runs ahead of each reading, with how many came before it.
    init(_ readings: [RawSample], before: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.readings = readings
        self.before = before
    }
    convenience init(_ readings: RawSample...) { self.init(readings) }
    /// Holds the first reading until `gate` opens, to look at the model in the middle of a job.
    convenience init(_ readings: RawSample..., gate: DispatchSemaphore) {
        self.init(readings, before: { if $0 == 0 { gate.wait() } })
    }

    func next() -> RawSample {
        lock.withLock {
            before(taken)
            taken += 1
            return readings[min(taken, readings.count) - 1]
        }
    }
}

@MainActor
final class FakeLoginItem: LoginItem {
    struct Refused: LocalizedError { var errorDescription: String? { "Refused" } }
    var status = SMAppService.Status.notRegistered
    var refuses = false
    func register() throws {
        if refuses { throw Refused() }
        status = .enabled
    }
    func unregister() throws { status = .notRegistered }
}

@MainActor
func eventually(
    _ what: String, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool
) async {
    let limit = Date().addingTimeInterval(60)
    while !done() {
        guard Date() < limit else {
            return XCTFail("Never happened: \(what)", file: file, line: line)
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Every test gets its own settings, pause record and reap log, and a machine made of
/// prepared readings.
@MainActor
class CulpritTestCase: XCTestCase {
    var app: QuietApp!
    var scratch: Scratch!
    var defaults: UserDefaults!
    var login: FakeLoginItem!
    var pauses: PauseStore { PauseStore(url: scratch.url.appendingPathComponent("state/p.json")) }
    private var suite = ""

    override func setUp() async throws {
        app = QuietApp.install()
        scratch = try Scratch()
        suite = "CulpritTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        login = FakeLoginItem()
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        scratch = nil
    }

    func machine(_ script: Script) -> Machine {
        Machine(
            read: script.next, pauses: pauses, stopContainer: { _ in true },
            reapLog: scratch.url.appendingPathComponent("reap.log"), gracePeriod: 0.05)
    }
    func model(_ machine: Machine) -> Model {
        Model(machine: machine, defaults: defaults, loginItem: login)
    }
    func model(_ script: Script) -> Model { model(machine(script)) }
}

/// Lays a view out in a transparent window far off screen and sends it real clicks.
@MainActor
final class Stage<Content: View> {
    let host: NSHostingView<Content>
    private let window: NSWindow

    init(_ view: Content) {
        host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        window = NSWindow(
            contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
    }
    func close() { window.close() }

    var size: NSSize { host.fittingSize }

    /// Lets SwiftUI apply state changes, then fits the window to the content.
    func settle() async {
        try? await Task.sleep(for: .milliseconds(20))
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(20))
    }

    func click(x: CGFloat, y: CGFloat) async {
        await settle()
        // Window coordinates start at the bottom.
        let point = NSPoint(x: x < 0 ? host.frame.width + x : x, y: host.frame.height - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: 1)!)
        }
        await settle()
    }

    /// Clicks down a column until something happens. A negative `x` counts from the right.
    func click(
        _ what: String, x: CGFloat, from top: CGFloat = 4, file: StaticString = #filePath,
        line: UInt = #line, until done: () -> Bool
    ) async {
        for y in stride(from: top, to: host.frame.height, by: 6) {
            await click(x: x, y: y)
            if done() { return }
        }
        XCTFail("No click reached: \(what)", file: file, line: line)
    }

    func pixels() -> Data { render(host) }
}

@MainActor
func render(_ view: NSView) -> Data {
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    memset(rep.bitmapData!, 0, rep.bytesPerPlane)
    view.cacheDisplay(in: view.bounds, to: rep)
    return Data(bytes: rep.bitmapData!, count: rep.bytesPerPlane)
}

/// A drawing without scroll views or controls, as the menu bar and `--snapshot` see it.
@MainActor
func picture(_ view: some View) -> Data {
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    return renderer.nsImage?.tiffRepresentation ?? Data()
}
