// NSMBW Builder: a window around build_nsmbw_apple.sh, for people who don't use Terminal.
// The app brings this repository's source and the build tools, but no game files. It builds
// the macOS app, and the iPhone/iPad app, on the user's Mac from the user's own disc.
// Packaged by projects/nsmbw/tools/package_builder_macos.sh.
import AppKit
import SwiftUI
import UniformTypeIdentifiers

let german = Locale.preferredLanguages.first?.hasPrefix("de") ?? false
func L(_ en: String, _ de: String) -> String { german ? de : en }

struct Disc {
    let url: URL
    let title: String
    let supported: Bool

    /// Reads the disc ID and revision straight from the image; extraction checks them again.
    init?(_ url: URL) {
        let offsets: [String: UInt64] = ["iso": 0, "wbfs": 0x200, "rvz": 0x58]
        guard let offset = offsets[url.pathExtension.lowercased()],
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: offset)) != nil,
              let head = try? file.read(upToCount: 8), head.count == 8 else { return nil }
        self.url = url
        let id = String(decoding: head.prefix(6), as: UTF8.self), revision = head[7]
        let region = ["SMNE01": "USA", "SMNP01": "PAL", "SMNJ01": "Japan", "SMNK01": "Korea", "SMNW01": "Taiwan"][id]
        guard let region else {
            title = L("This is not New Super Mario Bros. Wii.", "Das ist nicht New Super Mario Bros. Wii.")
            supported = false
            return
        }
        switch (id, revision) {
        case ("SMNE01", 2):
            title = L("USA disc, revision 2", "USA-Disc, Revision 2")
            supported = true
        case ("SMNP01", 1):
            title = L("PAL disc, revision 1. Nobody has tried this version on Mac or iPhone yet.",
                      "PAL-Disc, Revision 1. Diese Version hat auf Mac und iPhone noch niemand ausprobiert.")
            supported = true
        default:
            title = L("\(region) disc, revision \(revision): not supported. You need USA revision 2 (or PAL revision 1, untested).",
                      "\(region)-Disc, Revision \(revision): nicht unterstützt. Nötig ist USA Revision 2 (oder PAL Revision 1, ungetestet).")
            supported = false
        }
    }
}

struct Device: Hashable { let id: String; let name: String }

enum Phase: Equatable { case idle, running, done, failed(String) }

/// Runs a program and hands over its output line by line. Everything else happens on the main actor.
final class Runner {
    private let process = Process()

    func start(_ path: String, _ arguments: [String], environment: [String: String]?, directory: URL?,
               line: @escaping @MainActor (String) -> Void, end: @escaping @MainActor (Int32) -> Void) throws {
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.currentDirectoryURL = directory
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let process = process
        Thread.detachNewThread {
            var rest = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                rest.append(chunk)
                while let newline = rest.firstIndex(of: 10) {
                    let text = String(decoding: rest[rest.startIndex..<newline], as: UTF8.self)
                    rest.removeSubrange(rest.startIndex...newline)
                    DispatchQueue.main.async { MainActor.assumeIsolated { line(text) } }
                }
            }
            process.waitUntilExit()
            let status = process.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { end(status) } }
        }
    }

    /// The build is a tree of programs (script, ninja, compilers), so every one of them is stopped.
    func stop() {
        guard process.isRunning else { return }
        func children(of pid: pid_t) -> [pid_t] {
            var pids = [pid_t](repeating: 0, count: 512)
            let count = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
            return count > 0 ? Array(pids.prefix(Int(count))) : []
        }
        var all = [process.processIdentifier], next = 0
        while next < all.count { all += children(of: all[next]); next += 1 }
        all.forEach { kill($0, SIGTERM) }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var disc: Disc?
    @Published var forMac = true
    @Published var forPhone = false { didSet { if forPhone { refreshPhone() } } }
    @Published var phase = Phase.idle
    @Published var step = ""
    @Published var progress: Double?
    @Published var log: [String] = []
    @Published var hasTools = false
    @Published var hasXcode = true
    @Published var teams: [String] = []
    @Published var devices: [Device] = []
    @Published var team = ""
    @Published var device = ""
    @Published var checkingPhone = false

    private var runner: Runner?
    private var stopped = false
    private var startWhenReady = false  // --start: build without a click, for tests
    private var error = ""

    // The version is part of the folder name: a newer builder starts from its own source.
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    private var support: URL {
        // NSMBW_BUILDER_DIR and NSMBW_BUILDER_APPS keep a test run out of the user's folders.
        if let path = ProcessInfo.processInfo.environment["NSMBW_BUILDER_DIR"] { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/NSMBW Builder")
    }
    private var work: URL { support.appending(path: version) }
    private var source: URL { work.appending(path: "source") }
    private var tools: URL { work.appending(path: "tools") }
    private var script: URL { source.appending(path: "build_nsmbw_apple.sh") }
    var logFile: URL { support.appending(path: "build.log") }
    var macApp: URL {
        let folder = ProcessInfo.processInfo.environment["NSMBW_BUILDER_APPS"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")
        return folder.appending(path: "NSMBWCompiled.app")
    }

    init() {
        checkTools()
        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "--disc"), i + 1 < arguments.count {
            disc = Disc(URL(fileURLWithPath: arguments[i + 1]))
        }
        startWhenReady = arguments.contains("--start")
        // didSet does not run inside init, so look for the device here.
        if arguments.contains("--iphone") { forPhone = true; refreshPhone() }
        else if startWhenReady { build() }
    }

    var canBuild: Bool {
        guard phase != .running, disc?.supported == true, hasTools, forMac || forPhone else { return false }
        return !forPhone || (hasXcode && !team.isEmpty && !device.isEmpty)
    }

    private var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(tools.path)/cmake/bin:\(tools.path):/usr/bin:/bin:/usr/sbin:/sbin"
        env["NSMBW_TRANSLATOR"] = "\(tools.path)/translator/Translator.Cli"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    func checkTools() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        hasTools = (try? process.run()) != nil && { process.waitUntilExit(); return process.terminationStatus == 0 }()
    }

    /// Unpacks the source and the tools once per version.
    private func unpack() throws {
        let files = FileManager.default
        let marker = work.appending(path: "ready")
        if files.fileExists(atPath: marker.path) { return }
        if files.fileExists(atPath: work.path) { try files.removeItem(at: work) }
        for (archive, target) in [("source", source), ("tools", tools)] {
            guard let file = Bundle.main.url(forResource: archive, withExtension: "tar.gz") else {
                throw CocoaError(.fileNoSuchFile)
            }
            try files.createDirectory(at: target, withIntermediateDirectories: true)
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xzf", file.path, "-C", target.path]
            try tar.run()
            tar.waitUntilExit()
            guard tar.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        files.createFile(atPath: marker.path, contents: nil)
    }

    func refreshPhone() {
        guard !checkingPhone, phase != .running else { return }
        do { try unpack() } catch { phase = .failed(error.localizedDescription); return }
        checkingPhone = true
        var lines: [String] = []
        let runner = Runner()
        self.runner = runner
        do {
            try runner.start(script.path, ["--list"], environment: environment, directory: source,
                             line: { lines.append($0) }, end: { _ in
                self.checkingPhone = false
                self.hasXcode = !lines.contains("no-xcode")
                self.teams = lines.filter { $0.hasPrefix("team ") }.map { String($0.dropFirst(5)) }
                self.devices = lines.filter { $0.hasPrefix("device ") }.map {
                    let parts = $0.split(separator: " ", maxSplits: 2).map(String.init)
                    return Device(id: parts[1], name: parts.count > 2 ? parts[2] : parts[1])
                }
                if !self.teams.contains(self.team) { self.team = self.teams.first ?? "" }
                if !self.devices.contains(where: { $0.id == self.device }) { self.device = self.devices.first?.id ?? "" }
                if self.startWhenReady { self.startWhenReady = false; if self.canBuild { self.build() } }
            })
        } catch {
            checkingPhone = false
            phase = .failed(error.localizedDescription)
        }
    }

    func build() {
        guard let disc, disc.supported else { return }
        log = []; error = ""; progress = nil; stopped = false
        step = L("Preparing", "Vorbereiten")
        phase = .running
        do {
            try unpack()
            var arguments = [script.path, disc.url.path]
            if forPhone { arguments += [forMac ? "--iphone" : "--iphone-only", "--team", team, "--device", device] }
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
            let file = try FileHandle(forWritingTo: logFile)
            let runner = Runner()
            self.runner = runner
            // caffeinate: the Mac must not fall asleep during the build.
            try runner.start("/usr/bin/caffeinate", ["-i"] + arguments, environment: environment, directory: source,
                             line: { self.read($0); try? file.write(contentsOf: Data(($0 + "\n").utf8)) },
                             end: { status in try? file.close(); self.finish(status) })
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func cancel() { stopped = true; runner?.stop() }

    private static let steps = [
        "Fetching the community address map": "Adresskarte der Community laden",
        "Fetching nodtool": "Disc-Werkzeug laden",
        "Extracting the disc": "Disc entpacken",
        "Translating the game code": "Spielcode übersetzen",
        "Building the macOS app": "Mac-App bauen",
        "Building the iPhone/iPad app": "iPhone-App bauen",
        "Done": "Fertig",
    ]

    private func read(_ line: String) {
        log.append(line)
        if log.count > 400 { log.removeFirst(log.count - 400) }
        if line.hasPrefix("==> ") {
            let name = String(line.dropFirst(4))
            step = L(name, Self.steps[name] ?? name)
            progress = nil
        } else if line.hasPrefix("["), let end = line.firstIndex(of: "]") {  // ninja: [12/1164] ...
            let parts = line[line.index(after: line.startIndex)..<end].split(separator: "/").compactMap { Double($0) }
            if parts.count == 2, parts[1] > 0 { progress = parts[0] / parts[1] }
        } else if line.contains("error:") || line.hasPrefix("Build stopped:") {
            error = line
        }
    }

    private func finish(_ status: Int32) {
        progress = nil
        guard status == 0 else {
            phase = stopped ? .idle : .failed(error.isEmpty ? L("The build stopped (code \(status)).", "Der Bau wurde abgebrochen (Code \(status)).") : error)
            return
        }
        if forMac {
            let built = source.appending(path: "dist-mac/NSMBWCompiled.app"), files = FileManager.default
            do {
                try files.createDirectory(at: macApp.deletingLastPathComponent(), withIntermediateDirectories: true)
                if files.fileExists(atPath: macApp.path) { _ = try files.replaceItemAt(macApp, withItemAt: built) }
                else { try files.copyItem(at: built, to: macApp) }
            } catch { phase = .failed(error.localizedDescription); return }
        }
        phase = .done
    }

    func play() {
        let options = NSWorkspace.OpenConfiguration()
        if let disc { options.arguments = ["--disc", disc.url.path] }  // imported once, then reused
        NSWorkspace.shared.openApplication(at: macApp, configuration: options)
    }

    func deleteBuildFiles() {
        guard phase != .running else { return }
        try? FileManager.default.removeItem(at: work)
    }
}

struct DiscBox: View {
    @ObservedObject var model: Model
    @State private var targeted = false

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 6) {
                Image(systemName: "opticaldisc").font(.system(size: 34)).foregroundStyle(.secondary)
                if let disc = model.disc {
                    Text(disc.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                    Label(disc.title, systemImage: disc.supported ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(disc.supported ? .green : .red).font(.callout)
                } else {
                    Text(L("Drop your disc image here, or click to choose", "Disc-Image hierher ziehen oder klicken")).font(.headline)
                    Text(".rvz, .iso, .wbfs").foregroundStyle(.secondary).font(.callout)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 110).padding(8)
            .background(RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(targeted ? 0.9 : 0.4)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6])).foregroundStyle(targeted ? Color.accentColor : .secondary.opacity(0.5)))
        }
        .buttonStyle(.plain)
        .dropDestination(for: URL.self) { urls, _ in take(urls.first) } isTargeted: { targeted = $0 }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["rvz", "iso", "wbfs"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { _ = take(panel.url) }
    }

    private func take(_ url: URL?) -> Bool {
        guard let url, let disc = Disc(url) else { return false }
        model.disc = disc
        return true
    }
}

struct Hint: View {
    let text: String
    var body: some View {
        Label { Text(.init(text)).fixedSize(horizontal: false, vertical: true) } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }.font(.callout)
    }
}

struct PhoneBox: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.checkingPhone {
                HStack { ProgressView().controlSize(.small); Text(L("Looking for Xcode and your device…", "Suche Xcode und dein Gerät…")) }
            } else {
                if !model.hasXcode {
                    Hint(text: L("Install [Xcode](https://apps.apple.com/app/xcode/id497799835), open it once and let it install iOS support.",
                                 "[Xcode](https://apps.apple.com/app/xcode/id497799835) installieren, einmal öffnen und die iOS-Unterstützung mit installieren."))
                } else {
                    if model.teams.isEmpty {
                        Hint(text: L("In Xcode > Settings > Accounts, add your Apple ID (a free one works). Then: Manage Certificates > + > Apple Development.",
                                     "In Xcode > Settings > Accounts deine Apple-ID hinzufügen (kostenlose reicht). Dann: Manage Certificates > + > Apple Development."))
                    } else if model.teams.count > 1 {
                        Picker(L("Apple team", "Apple-Team"), selection: $model.team) { ForEach(model.teams, id: \.self) { Text($0) } }
                    }
                    if model.devices.isEmpty {
                        Hint(text: L("Connect the iPhone or iPad by cable, unlock it and tap Trust. Then turn on Settings > Privacy & Security > Developer Mode on it.",
                                     "iPhone oder iPad per Kabel verbinden, entsperren und „Vertrauen“ tippen. Dann dort Einstellungen > Datenschutz & Sicherheit > Entwicklermodus einschalten."))
                    } else {
                        Picker(L("Install on", "Installieren auf"), selection: $model.device) { ForEach(model.devices, id: \.id) { Text($0.name) } }
                    }
                }
                Button(L("Check again", "Neu prüfen")) { model.refreshPhone() }.controlSize(.small)
            }
        }
        .padding(.leading, 20)
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var showLog = false
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DiscBox(model: model).disabled(model.phase == .running)

            VStack(alignment: .leading, spacing: 8) {
                Toggle(L("For this Mac", "Für diesen Mac"), isOn: $model.forMac)
                Toggle(L("For iPhone or iPad", "Für iPhone oder iPad"), isOn: $model.forPhone)
                if model.forPhone { PhoneBox(model: model) }
            }
            .disabled(model.phase == .running)

            if !model.hasTools {
                Hint(text: L("Apple's free command line tools are missing.", "Apples kostenlose Kommandozeilen-Werkzeuge fehlen."))
                HStack {
                    Button(L("Install…", "Installieren…")) {
                        _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/xcode-select"), arguments: ["--install"])
                    }
                    Button(L("Check again", "Neu prüfen")) { model.checkTools() }
                }
            }

            status

            HStack {
                Text(L("This app contains no game files. What it builds does: keep it on your own devices and don't share it.",
                       "Diese App enthält keine Spieldateien. Das gebaute Spiel schon: nur auf eigenen Geräten nutzen, nicht weitergeben."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if model.phase == .running {
                    Button(L("Cancel", "Abbrechen"), role: .cancel) { model.cancel() }
                } else {
                    Button(L("Build", "Bauen")) { model.build() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!model.canBuild)
                }
            }
        }
        .padding(20).frame(width: 520)
        .confirmationDialog(L("Delete the build files?", "Baudateien löschen?"), isPresented: $confirmDelete) {
            Button(L("Delete", "Löschen"), role: .destructive) { model.deleteBuildFiles() }
        } message: {
            Text(L("This frees about 4 GB. The finished game stays; the next build takes longer again.",
                   "Das macht etwa 4 GB frei. Das fertige Spiel bleibt; der nächste Bau dauert wieder länger."))
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.cancel() }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .idle: EmptyView()
        case .running:
            VStack(alignment: .leading, spacing: 6) {
                Text(model.step).font(.headline)
                if let progress = model.progress { ProgressView(value: progress) } else { ProgressView().progressViewStyle(.linear) }
                Text(L("The first build takes 7 minutes on an M5 Pro, longer on older Macs. You can keep using the Mac.",
                       "Der erste Bau dauert 7 Minuten auf einem M5 Pro, auf älteren Macs länger. Der Mac bleibt nutzbar.")).font(.caption).foregroundStyle(.secondary)
                details
            }
        case .done:
            VStack(alignment: .leading, spacing: 8) {
                Label(L("Done", "Fertig"), systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green)
                if model.forPhone {
                    Text(L("The game is on your device. If it won't open: Settings > General > VPN & Device Management > trust your Apple ID. With a free Apple ID, build again after 7 days; your save stays.",
                           "Das Spiel ist auf deinem Gerät. Falls es nicht öffnet: Einstellungen > Allgemein > VPN und Geräteverwaltung > deiner Apple-ID vertrauen. Mit kostenloser Apple-ID nach 7 Tagen neu bauen; der Spielstand bleibt."))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if model.forMac {
                        Button(L("Play", "Spielen")) { model.play() }
                        Button(L("Show in Finder", "Im Finder zeigen")) { NSWorkspace.shared.activateFileViewerSelecting([model.macApp]) }
                    }
                    Button(L("Delete build files…", "Baudateien löschen…")) { confirmDelete = true }
                }
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 6) {
                Label(L("That didn't work", "Das hat nicht geklappt"), systemImage: "xmark.octagon.fill").font(.headline).foregroundStyle(.red)
                Text(reason).font(.callout).textSelection(.enabled).lineLimit(6)
                Button(L("Show the full log", "Ganzes Protokoll zeigen")) { NSWorkspace.shared.activateFileViewerSelecting([model.logFile]) }.controlSize(.small)
            }
        }
    }

    private var details: some View {
        DisclosureGroup(L("Details", "Details"), isExpanded: $showLog) {
            ScrollView {
                Text(model.log.suffix(60).joined(separator: "\n"))
                    .font(.system(size: 10, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(height: 140).defaultScrollAnchor(.bottom)
        }.font(.callout)
    }
}

@main
struct BuilderApp: App {
    var body: some Scene {
        Window("NSMBW Builder", id: "main") { ContentView() }
            .windowResizability(.contentSize)
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}
