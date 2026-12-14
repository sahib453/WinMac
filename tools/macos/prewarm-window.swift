import AppKit
import Darwin

// This process only observes the log. Closing it leaves the offline build running.
final class Prewarm: NSObject, NSWindowDelegate {
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 174),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    let stage = NSTextField(labelWithString: "Reading shader pack")
    let percent = NSTextField(labelWithString: "")
    let counts = NSTextField(labelWithString: "Checking the local cache…")
    let detail = NSTextField(labelWithString: "The first run can take a while.")
    let bar = NSProgressIndicator()
    let file: FileHandle
    let parent: pid_t
    var pending = Data()
    var finished = false
    let pattern = try! NSRegularExpression(pattern: #"(\d+) of (\d+) (containers|pipelines to make)"#)

    init(file: FileHandle, parent: pid_t) {
        self.file = file
        self.parent = parent
        super.init()
        panel.title = "WinMac • Metal preparation"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        let content = panel.contentView!
        let heading = NSStackView(views: [stage, NSView(), percent])
        stage.font = .systemFont(ofSize: 19, weight: .semibold)
        percent.font = .monospacedDigitSystemFont(ofSize: 16, weight: .medium)
        percent.textColor = .controlAccentColor
        counts.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 12)
        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        let stack = NSStackView(views: [heading, bar, counts, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func update(_ line: String) {
        if line.hasPrefix("WINMAC_END ") {
            finished = true
            let ok = line == "WINMAC_END 0"
            stage.stringValue = ok ? "Preparation finished" : "Preparation failed"
            percent.stringValue = ""
            bar.isHidden = true
            counts.stringValue = ok ? "Metal cache saved" : "See the launch log for details."
            detail.stringValue = ""
            if ok { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) } }
            return
        }
        if line.contains(": shader pack, ") {
            stage.stringValue = "Matching pipeline states"
            percent.stringValue = ""
            counts.stringValue = "Reading graphics and compute records…"
            bar.isIndeterminate = true
            bar.startAnimation(nil)
        }
        let text = line as NSString
        guard let m = pattern.firstMatch(in: line, range: NSRange(location: 0, length: text.length)),
              let done = Int(text.substring(with: m.range(at: 1))),
              let total = Int(text.substring(with: m.range(at: 2))), total > 0 else { return }
        let shader = text.substring(with: m.range(at: 3)) == "containers"
        stage.stringValue = shader ? "Preparing shaders" : "Building Metal pipelines"
        let value = Double(done) / Double(total) * 100
        percent.stringValue = "\(Int(value))%"
        counts.stringValue = "\(done.formatted()) of \(total.formatted())   ·   \((total - done).formatted()) left"
        detail.stringValue = shader ? "Step 1 of 2   ·   Checking and translating shaders" :
            (done == total ? "Saving the Metal archive…" : "Step 2 of 2   ·   Checking and compiling pipeline states")
        bar.stopAnimation(nil)
        bar.isIndeterminate = false
        bar.doubleValue = value
        bar.setAccessibilityLabel(stage.stringValue)
    }

    func poll() {
        guard !finished else { return }
        pending.append(file.readDataToEndOfFile())
        while let end = pending.firstIndex(of: 10) {
            update(String(decoding: pending[..<end], as: UTF8.self))
            pending.removeSubrange(...end)
        }
        if !finished && kill(parent, 0) != 0 && errno == ESRCH { NSApp.terminate(nil) }
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}

guard CommandLine.arguments.count == 3, let file = FileHandle(forReadingAtPath: CommandLine.arguments[1]),
      let parent = pid_t(CommandLine.arguments[2]), parent > 0 else { exit(2) }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let observer = Prewarm(file: file, parent: parent)
observer.poll()
Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in observer.poll() }
app.activate(ignoringOtherApps: true)
app.run()
