// A small window, plus a menu bar icon. Runs bridge/server.mjs in the background.
import AppKit
import SwiftUI

@MainActor final class Mirror: ObservableObject {
    static let shared = Mirror()
    enum State { case off, connecting, on, failed }
    @Published var state = State.off
    @Published var detail = "Ready"
    @Published var secondScreen = UserDefaults.standard.object(forKey: "secondScreen") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(secondScreen, forKey: "secondScreen")
            if process != nil { stop(); start() }
        }
    }
    enum Feel: String, CaseIterable { case auto, quick, smooth }
    @Published var feel = Feel(rawValue: UserDefaults.standard.string(forKey: "feel") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(feel.rawValue, forKey: "feel"); tell("feel " + feel.rawValue) }
    }
    @Published var address = UserDefaults.standard.string(forKey: "address") ?? "" {
        didSet { UserDefaults.standard.set(address, forKey: "address") }
    }
    @Published var filmMode = true
    @Published var needsPermission = false
    private var input: Pipe?
    private var process: Process?
    private var awake: NSObjectProtocol?
    private var tail = ""
    private var log: FileHandle?
    private let home = Bundle.main.resourceURL!.appendingPathComponent("mirror")

    func start() {
        guard process == nil else { return }
        address = address.trimmingCharacters(in: .whitespaces)
        guard address.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil else { return fail("Enter the TV's address, for example 192.168.1.50.") }
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            needsPermission = true
            fail("Mac Mirror needs permission to show your screen.")
            return
        }
        // Replace a mirror left over from an earlier run.
        let clear = Process()
        clear.executableURL = URL(fileURLWithPath: "/bin/zsh")
        clear.arguments = ["-c", "for p in $(lsof -nP -t -iTCP:8788 -sTCP:LISTEN); do ps -p $p -o command= | grep -q 'node server.mjs' && kill $p; done; sleep 1"]
        needsPermission = false
        filmMode = true
        state = .connecting
        detail = "Connecting to the LG…"
        clear.terminationHandler = { _ in Task { @MainActor in self.launch() } }
        do { try clear.run() } catch { fail("Could not start.") }
    }

    private func launch() {
        guard process == nil, state == .connecting else { return }
        let p = Process(), output = Pipe()
        p.executableURL = home.appendingPathComponent("node")
        p.arguments = ["server.mjs"]
        p.currentDirectoryURL = home
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = home.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        env["SECOND_SCREEN"] = secondScreen ? "1" : nil
        env["TV"] = address
        let input = Pipe()
        p.standardInput = input
        self.input = input
        env["CONTROL"] = "1"
        env["FEEL"] = feel.rawValue
        p.environment = env
        p.standardOutput = output
        p.standardError = output
        tail = ""
        // The latest session only: timings and connection messages, no screen content.
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Mac Mirror.log")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        log = try? FileHandle(forWritingTo: file)
        output.fileHandleForReading.readabilityHandler = { h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            if text.isEmpty { h.readabilityHandler = nil; return }
            Task { @MainActor in self.read(text) }
        }
        p.terminationHandler = { ended in Task { @MainActor in self.ended(ended) } }
        do { try p.run() } catch { return fail("Could not start.") }
        process = p
        awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Mirroring to the LG")
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
            if self.process === p, self.state == .connecting { self.detail = "The LG has not answered. Is it on?" }
        }
    }

    private func tell(_ line: String) {
        guard process?.isRunning == true else { return }
        try? input?.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    private func read(_ text: String) {
        if let q = text.range(of: "Quick mode", options: .backwards)?.lowerBound { filmMode = (text.range(of: "Smooth mode", options: .backwards)?.lowerBound).map { $0 > q } ?? false }
        else if text.contains("Smooth mode") { filmMode = true }
        log?.write(Data(text.utf8))
        tail = String((tail + text).suffix(2000))
        if text.contains("TV status decoded") {
            state = .on
            detail = secondScreen ? "LG is a second screen" : "Mirroring your Mac"
        } else if text.contains("TV status restart") {
            state = .connecting
            detail = "Reconnecting…"
        }
    }

    private func ended(_ p: Process) {
        guard p === process else { return }
        process = nil
        release()
        if tail.contains("EADDRINUSE") { fail("Another mirror is still running.") }
        else { state = .off; detail = "The LG disconnected" }
    }

    private func fail(_ message: String) { state = .failed; detail = message }
    private func release() {
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
    }

    // The mirror restores the Mac's sound as it exits, so let it finish.
    func stop() {
        let p = process
        process = nil
        p?.terminate()
        let limit = Date() + 3
        while p?.isRunning == true, Date() < limit { usleep(20_000) }
        release()
        state = .off
        detail = "Stopped"
    }
}

struct Panel: View {
    @ObservedObject var mirror = Mirror.shared
    var running: Bool { mirror.state == .on || mirror.state == .connecting }
    var color: Color {
        switch mirror.state { case .on: .green; case .connecting: .orange; case .failed: .red; case .off: .secondary }
    }
    var title: String {
        switch mirror.state { case .on: "Connected"; case .connecting: "Connecting"; case .failed: "Needs attention"; case .off: "Not connected" }
    }
    var hint: String {
        switch mirror.feel {
        case .auto: mirror.state == .on ? (mirror.filmMode ? "Now: smooth, for video" : "Now: quick, for the mouse and typing") : "Switches by itself while you work or watch"
        case .quick: "Shortest delay. Video may look less smooth."
        case .smooth: "Best for films. About 1.5 seconds behind."
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Circle().fill(color).frame(width: 9, height: 9)
                        Text(title).font(.title3.weight(.semibold))
                    }
                    Text(mirror.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if mirror.needsPermission {
                Button("Open Screen Recording Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
                Text("Turn on Mac Mirror, then quit and reopen it.").font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("TV address").font(.headline)
                TextField("192.168.1.50", text: $mirror.address).textFieldStyle(.roundedBorder).disabled(running)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("TV shows").font(.headline)
                Picker("TV shows", selection: $mirror.secondScreen) {
                    Text("Second screen").tag(true)
                    Text("Copy of this Mac").tag(false)
                }.pickerStyle(.segmented).labelsHidden()
                Text(mirror.secondScreen ? "Sharpest. Drag windows onto it." : "Shows what is on this Mac, a little softer.").font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Response").font(.headline)
                Picker("Response", selection: $mirror.feel) {
                    Text("Automatic").tag(Mirror.Feel.auto)
                    Text("Quick").tag(Mirror.Feel.quick)
                    Text("Smooth").tag(Mirror.Feel.smooth)
                }.pickerStyle(.segmented).labelsHidden()
                Text(hint).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Arrange Screens…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!) }
                Spacer()
                if running { Button("Disconnect") { mirror.stop() } }
                else { Button("Connect") { mirror.start() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) }
            }.controlSize(.large)
        }.padding(20).frame(width: 360)
    }
}

struct MenuItems: View {
    @ObservedObject var mirror = Mirror.shared
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Text(mirror.detail)
        if mirror.state == .on || mirror.state == .connecting { Button("Disconnect") { mirror.stop() } } else { Button("Connect") { mirror.start() } }
        Button("Open Mac Mirror") { openWindow(id: "main"); NSApp.activate() }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) { if !Mirror.shared.address.isEmpty { Mirror.shared.start() } }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ n: Notification) { Mirror.shared.stop() }
}

@main struct MacMirrorApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @ObservedObject var mirror = Mirror.shared
    var body: some Scene {
        Window("Mac Mirror", id: "main") { Panel() }.windowResizability(.contentSize)
        MenuBarExtra { MenuItems() } label: { Image(systemName: mirror.state == .on ? "tv.fill" : "tv") }
    }
}
