import AppKit
import ClaudeTopKit
import XCTest

@testable import Culprit

@MainActor
final class ReadingTests: CulpritTestCase {
    func testProcessFacts() throws {
        let folder = try scratch.folder("work")
        let child = try Child(in: folder)
        XCTAssertEqual(ProcInfo.cwd(child.pid), folder.path)
        XCTAssertEqual(ProcInfo.executablePath(child.pid), "/bin/sleep")
        XCTAssertLessThan(
            abs(try XCTUnwrap(ProcInfo.startTime(child.pid)).timeIntervalSinceNow), 60)
        XCTAssertNil(ProcInfo.cwd(nobody))
        XCTAssertNil(ProcInfo.executablePath(nobody))
        XCTAssertNil(ProcInfo.startTime(nobody))
        XCTAssertNil(ProcInfo.readable(""))
    }

    func testAppBundleIsTheOutermostOne() {
        XCTAssertEqual(
            ProcInfo.appBundle(
                ofExecutable: "/A/T3.app/Contents/Frameworks/H.app/Contents/MacOS/H"),
            "/A/T3.app")
        XCTAssertEqual(ProcInfo.appBundle(ofExecutable: "/A/T3.app"), "/A/T3.app")
        XCTAssertNil(ProcInfo.appBundle(ofExecutable: "/bin/sleep"))
    }

    func testGitLocation() throws {
        try scratch.file("repo/.git/HEAD", "ref: refs/heads/main\n")
        let inside = try scratch.folder("repo/a/b")
        let repo = try XCTUnwrap(GitLocation.find(from: inside.path))
        XCTAssertEqual(repo.repo, "repo")
        XCTAssertEqual(repo.root, scratch.url.path + "/repo")
        XCTAssertEqual(repo.branch, "main")
        XCTAssertTrue(repo.isDefaultBranch)
        XCTAssertFalse(repo.isLinkedWorktree)

        try scratch.file("repo/.git/HEAD", "0123456789abcdef\n")
        XCTAssertEqual(GitLocation.find(from: inside.path)?.branch, "0123456")
        try scratch.file("repo/.git/HEAD", "ref: refs/heads/master\n")
        XCTAssertEqual(GitLocation.find(from: inside.path)?.isDefaultBranch, true)
        try FileManager.default.removeItem(at: scratch.url.appendingPathComponent("repo/.git/HEAD"))
        XCTAssertNil(GitLocation.find(from: inside.path)?.branch)
    }

    func testLinkedWorktrees() throws {
        try scratch.file("repo/.git/worktrees/t3-1/HEAD", "ref: refs/heads/fix/x\n")
        try scratch.file(
            "t3-1/.git", "gitdir: \(scratch.url.path)/repo/.git/worktrees/t3-1\n")
        try scratch.file("t3-2/.git", "gitdir: ../repo/.git/worktrees/t3-1\n")
        for name in ["t3-1", "t3-2"] {
            let found = try XCTUnwrap(
                GitLocation.find(from: scratch.url.appendingPathComponent(name).path))
            XCTAssertEqual(found.repo, "repo")
            XCTAssertEqual(found.branch, "fix/x")
            XCTAssertTrue(found.isLinkedWorktree)
        }
        // A submodule also has a `.git` file, but is a repository of its own.
        try scratch.file("sub/.git", "gitdir: /nowhere/.git/modules/sub")
        XCTAssertEqual(
            GitLocation.find(from: scratch.url.appendingPathComponent("sub").path)?.repo, "sub")
        try scratch.file("odd/.git", "nothing useful")
        XCTAssertNil(GitLocation.find(from: scratch.url.appendingPathComponent("odd").path))
    }

    func testGitSearchStops() {
        XCTAssertNil(GitLocation.find(from: "/nowhere"))
        XCTAssertNil(
            GitLocation.find(from: "/" + (0..<30).map { "d\($0)" }.joined(separator: "/")))
    }

    func testShortPaths() {
        XCTAssertEqual(PathFormat.short("/r/apps/web", relativeTo: "/r"), "apps/web")
        XCTAssertEqual(PathFormat.short("/other", relativeTo: "/r"), "/other")
        XCTAssertEqual(PathFormat.short(PathFormat.home + "/x"), "~/x")
        XCTAssertEqual(PathFormat.short("/a/b/c/d/e"), "…/c/d/e")
    }

    func testBundleCacheFollowsThePid() throws {
        // A bundled app of our own, so the test does not depend on what is running.
        let bundle = scratch.url.appendingPathComponent("Fake.app")
        _ = try scratch.folder("Fake.app/Contents/MacOS")
        let binary = bundle.appendingPathComponent("Contents/MacOS/Fake")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)
        let child = try Child(binary.path)
        let cache = BundleCache()
        XCTAssertEqual(cache.lookup(child.sample()).bundle, bundle.path)
        XCTAssertEqual(cache.lookup(child.sample()).executable, binary.path)
        // The same pid with another start time is another process.
        XCTAssertEqual(cache.lookup(fakeProcess(child.pid)).bundle, bundle.path)
        let sample = fakeProcess(child.pid)
        child.end()
        XCTAssertEqual(cache.lookup(sample).bundle, bundle.path, "Cached")
        cache.prune(keeping: [])
        XCTAssertNil(cache.lookup(sample).bundle, "Forgotten")
    }

    func testMachineReaderAsksTheInstalledTools() throws {
        // These come first in PATH and answer, so the real docker and claude are never run.
        for (name, answer) in [
            ("docker", ""),
            ("claude", #"[{"pid": 4242, "cwd": "/tmp", "sessionId": "abc", "startedAt": 0}]"#),
        ] {
            let tool = try scratch.file("bin/\(name)", "#!/bin/sh\necho '\(answer)'\n")
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", scratch.url.path + "/bin:" + path, 1)
        defer { setenv("PATH", path, 1) }
        XCTAssertEqual(MachineReader.claudeBinaries.first, scratch.url.path + "/bin/claude")
        let cache = scratch.url.appendingPathComponent("roster.json")
        let sample = MachineReader(rosterCache: cache).read()
        XCTAssertEqual(sample.sessions.map(\.sessionID), ["abc"])
        XCTAssertTrue(sample.dockerAnswered)
        XCTAssertTrue(sample.processes.contains { $0.pid == getpid() })
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
    }
}

@MainActor
final class PanelBuilderTests: CulpritTestCase {
    private func build(
        _ groups: [AttributionGroup], _ sample: RawSample, cpu: [Int32: Double] = [:],
        system: SystemCPU? = nil
    ) -> PanelData {
        PanelBuilder.build(
            snapshot: Snapshot(machine: sample.machine, groups: groups, systemCPU: system),
            sample: sample, cpu: cpu, bundles: BundleCache())
    }
    private func group(
        _ key: AttributionKey, cpu: Double? = nil, pids: [Int32] = [], containers: [String] = [],
        root: Int32? = nil, kinds: [ProcessKind] = [], oldest: Date? = nil
    ) -> AttributionGroup {
        AttributionGroup(
            key: key, label: "label", tier: .envStamp, cpuPercent: cpu, rssBytes: 1, pids: pids,
            containerIDs: containers, oldestProcessStartedAt: oldest, sessionPID: root,
            breakdown: kinds)
    }
    private func kind(_ name: String, _ count: Int = 1, cpu: Double? = nil) -> ProcessKind {
        ProcessKind(name: name, count: count, cpuPercent: cpu, rssBytes: 1, pids: [])
    }

    func testHeader() {
        let sample = reading([fakeProcess(nobody)])
        let header = build(
            [group(.session(uuid: "a"), cpu: 150), group(.session(uuid: "b"))], sample,
            system: SystemCPU(userPercent: 40, systemPercent: 10)
        ).header
        XCTAssertEqual(header.busyPercent, 50)
        XCTAssertEqual(header.busyCores, 4)
        XCTAssertEqual(header.agentCores, 1.5)
        XCTAssertEqual(header.unaccountedCores, 2.5)
        XCTAssertEqual(header.hiddenProcesses, 5)
        XCTAssertNil(build([], sample).header.unaccountedCores)
        XCTAssertTrue(build([], sample).canStop)
        XCTAssertFalse(build([], reading(source: .unavailable)).canStop)
    }

    func testAgentTitles() throws {
        try scratch.file("repo/.git/HEAD", "ref: refs/heads/feature\n")
        let repo = scratch.url.path + "/repo"
        func row(_ cwd: String?, prompt: String? = nil) -> PanelData.AgentRow {
            build(
                [group(.session(uuid: "s"), root: nobody)],
                reading(sessions: cwd.map { [session(nobody, cwd: $0, prompt: prompt)] } ?? [])
            ).agents[0]
        }
        XCTAssertEqual(row(repo, prompt: "hi").title, "repo")
        XCTAssertEqual(row(repo, prompt: "hi").subtitle, "feature")
        try scratch.file("repo/.git/HEAD", "ref: refs/heads/main\n")
        XCTAssertEqual(row(repo, prompt: "hi").subtitle, "“hi”")
        XCTAssertNil(row(repo, prompt: "").subtitle)
        XCTAssertNil(row(repo).subtitle)
        XCTAssertEqual(row("/nowhere/plain").title, "plain")
        XCTAssertEqual(row("/nowhere/plain").folder, "/nowhere/plain")
        XCTAssertEqual(row(nil).title, "label")
        XCTAssertNil(row(nil).appBundle)
        XCTAssertNil(
            build([group(.session(uuid: "s"))], reading()).agents[0].folder, "No root process")
    }

    func testAgentFoldersAndDetail() throws {
        let base = try scratch.folder("repo")
        try scratch.file("repo/.git/HEAD", "ref: refs/heads/main\n")
        let web = try scratch.folder("repo/apps/web")
        let root = try Child(in: base)
        let hot = try Child(in: web)
        let hot2 = try Child(in: web)
        let sample = reading(
            [root.sample(), hot.sample(), hot2.sample(), fakeProcess(nobody)],
            sessions: [session(root.pid, cwd: base.path)])
        func row(_ cpu: [Int32: Double], _ kinds: [ProcessKind]) -> PanelData.AgentRow {
            build(
                [
                    group(
                        .session(uuid: "live"), cpu: 1,
                        pids: [root.pid, hot.pid, hot2.pid, nobody, nobody + 1], root: root.pid,
                        kinds: kinds)
                ], sample, cpu: cpu
            ).agents[0]
        }
        let busy = row([hot.pid: 80, hot2.pid: 40], [kind("vitest", 2, cpu: 120), kind("git")])
        XCTAssertEqual(busy.paths.first?.display, "apps/web")
        XCTAssertEqual(busy.paths.first?.names, "2× sleep")
        XCTAssertEqual(busy.paths.first?.cpu, 120)
        XCTAssertEqual(Set(busy.paths.map(\.display)), ["apps/web", ".", "unknown folder"])
        XCTAssertEqual(Set(busy.paths.map(\.id)), [web.path, base.path, ""])
        XCTAssertEqual(busy.detail, "apps/web · 2× vitest")
        let mixed = build(
            [group(.session(uuid: "live"), pids: [hot.pid, hot2.pid], root: root.pid)],
            reading(
                [hot.sample(command: "/bin/git gc"), hot2.sample()] + [hot.sample()],
                sessions: [session(root.pid, cwd: base.path), session(root.pid, cwd: "/")])
        ).agents[0]
        XCTAssertEqual(mixed.title, "repo", "The first of two rows with one pid wins")
        XCTAssertEqual(
            Set(try XCTUnwrap(mixed.paths.first).names.components(separatedBy: ", ")),
            ["git", "sleep"])
        XCTAssertEqual(row([:], [kind("git", cpu: 0)]).detail, "git")
        XCTAssertEqual(row([hot.pid: 5], []).detail, "apps/web")
        XCTAssertEqual(row([root.pid: 5], [kind("node")]).detail, "node", "Already in the repo")
        XCTAssertEqual(row([nobody: 5], [kind("node")]).detail, "node", "Folder unknown")
        XCTAssertNil(row([:], []).detail)
    }

    func testHostAppIsTheNearestBundledAncestor() throws {
        _ = try scratch.folder("Host.app/Contents/MacOS")
        let binary = scratch.url.appendingPathComponent("Host.app/Contents/MacOS/Host")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)
        let host = try Child(binary.path)
        func app(_ processes: [ProcessSample]) -> String? {
            build([group(.session(uuid: "s"), root: nobody)], reading(processes)).agents[0]
                .appBundle
        }
        XCTAssertEqual(
            app([fakeProcess(nobody, parent: host.pid), host.sample()]),
            scratch.url.path + "/Host.app")
        XCTAssertNil(app([fakeProcess(nobody, parent: 1)]))
        // The walk gives up on a chain that never ends.
        XCTAssertNil(app((0..<40).map { fakeProcess(nobody + $0, parent: nobody + $0 + 1) }))
    }

    func testLeftovers() throws {
        let folder = try scratch.folder("left")
        let child = try Child(in: folder)
        let atRoot = try Child(in: URL(fileURLWithPath: "/"))
        let sample = reading([child.sample(), atRoot.sample()])
        func row(_ group: AttributionGroup) -> PanelData.LeftoverRow {
            build([group], sample).leftovers[0]
        }
        let lost = AttributionKey.orphan(repo: "", worktree: "session-1")
        let named = row(
            group(
                .orphan(repo: "repo", worktree: "wt"), pids: [child.pid], containers: ["c"],
                kinds: [kind("a", 2), kind("b"), kind("c"), kind("d")],
                oldest: sample.machine.capturedAt.addingTimeInterval(-90)))
        XCTAssertEqual(named.title, "repo · wt")
        XCTAssertEqual(named.detail, "2× a, b, c")
        XCTAssertEqual(named.containers, 1)
        XCTAssertEqual(try XCTUnwrap(named.age), 90, accuracy: 0.01)
        XCTAssertEqual(
            row(group(lost, pids: [child.pid])).title, PathFormat.short(folder.path))
        XCTAssertEqual(row(group(lost, pids: [atRoot.pid], kinds: [kind("vite")])).title, "vite")
        XCTAssertEqual(row(group(lost)).title, "label")
        XCTAssertNil(row(group(lost)).detail)
        XCTAssertNil(row(group(lost)).age)
        XCTAssertEqual(row(group(lost, containers: ["c"])).detail, "containers only")
    }

    func testOtherAppsAreGroupedByBundle() throws {
        _ = try scratch.folder("Fake.app/Contents/MacOS")
        let binary = scratch.url.appendingPathComponent("Fake.app/Contents/MacOS/Fake")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)
        let helpers = [try Child(binary.path), try Child(binary.path)]
        let names = [
            "com.apple.Virtualization.VirtualMachine", "com.apple", "longname.of.thing",
            "WindowServer",
        ]
        let others = names.enumerated().map {
            fakeProcess(nobody + Int32($0.offset), rss: UInt64($0.offset), command: $0.element)
        }
        let rows = build(
            [
                group(
                    .system(family: .other),
                    pids: helpers.map(\.pid) + others.map(\.pid) + [nobody + 99])
            ],
            reading(helpers.map { $0.sample() } + others),
            cpu: [helpers[0].pid: 30, helpers[1].pid: 20, nobody + 3: 10]
        ).apps
        XCTAssertEqual(
            rows.map(\.name),
            ["Fake", "WindowServer", "longname.of.thing", "com.apple", "VirtualMachine"])
        XCTAssertEqual(rows[0].count, 2)
        XCTAssertEqual(rows[0].cpu, 50)
        XCTAssertEqual(rows[0].appBundle, scratch.url.path + "/Fake.app")
        XCTAssertEqual(rows[1].id, "proc:WindowServer")
    }
}
