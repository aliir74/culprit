import AppKit
import SwiftUI

@main
struct CulpritApp: App {
    private let model = Model.shared
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Sampling starts at launch rather than when the panel first opens, so the sparklines
/// already have history the first time you look.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model = Model.shared
    var arguments = CommandLine.arguments
    private(set) var snapshot: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count {
            let path = arguments[index + 1]
            snapshot = Task { [model] in
                await Snapshotter.run(to: path, model: model)
                NSApp.terminate(nil)
            }
        } else {
            model.start()
        }
    }

    /// Nothing Culprit paused may outlive it. A crash skips this, which is what the
    /// record on disk and the resume at launch are for.
    func applicationWillTerminate(_ notification: Notification) {
        guard !arguments.contains("--snapshot") else { return }
        model.resumeAllNow()
    }
}

/// `Culprit --snapshot out.png`: take a few readings, render the panel to a PNG, and exit.
/// Every menu bar style goes to `out-menubar.png`, on a light and a dark bar.
/// Used to check the UI without clicking the menu bar.
@MainActor
enum Snapshotter {
    static func run(to path: String, model: Model, pause: Duration = .seconds(1)) async {
        model.showRecordedPauses()
        // Several readings, so the menu bar graph has a line to draw.
        for _ in 0..<6 {
            await model.refresh()
            try? await Task.sleep(for: pause)
        }
        let view = PanelView(model: model, flat: true)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, .dark)
        write(view, to: path)
        let strip = HStack(spacing: 0) {
            ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(IndicatorStyle.allCases) { style in
                        HStack {
                            Text(style.title).frame(width: 100, alignment: .leading)
                            MenuBarLabel(model: model, style: style)
                        }
                    }
                }
                .padding(12)
                .background(scheme == .dark ? Color(white: 0.15) : Color(white: 0.92))
                .environment(\.colorScheme, scheme)
                .foregroundStyle(scheme == .dark ? .white : .black)
            }
        }
        let base = URL(fileURLWithPath: path).deletingPathExtension().path
        write(strip, to: base + "-menubar.png")
    }

    private static func write(_ view: some View, to path: String) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
            let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
}
