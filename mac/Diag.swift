import Foundation

enum Knobs {

    static let arguments = ProcessInfo.processInfo.arguments

    static func values(_ name: String) -> [String] {
        var out: [String] = []
        var i = 1
        while i < arguments.count {
            if arguments[i] == "--" + name && i + 1 < arguments.count {
                out.append(arguments[i + 1])
                i += 1
            }
            i += 1
        }
        return out
    }

    static func value(_ name: String) -> String? { values(name).last }

    static func on(_ name: String) -> Bool {
        arguments.contains("--" + name)
    }

    static var guest: GuestArch? {
        var result: GuestArch? = nil
        if let name = value("guest") { result = GuestArch.named(name) }
        return result
    }

    static var beat: String {
        value("beat").map { seconds in " tug.beat=" + seconds } ?? ""
    }

    static var waitLimit: Double {
        Double(value("wait-timeout") ?? "") ?? 900
    }

}

final class Diag: @unchecked Sendable {

    static let shared = Diag()

    private let lock = NSLock()
    private let started = Date()
    private var log: Int32 = -1
    private var transcript: Int32 = -1

    private init() {
        if Knobs.on("diag") || !Knobs.values("script").isEmpty {
            let folder = Diag.folder()
            log = Diag.opened(folder.appendingPathComponent("diag.log"))
            transcript = Diag.opened(
                folder.appendingPathComponent("transcript.log"))
        }
    }

    static func folder() -> URL {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let name = Bundle.main.bundleIdentifier ?? "boat"
        let folder = caches.appendingPathComponent(name)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func opened(_ url: URL) -> Int32 {
        let fm = FileManager.default
        let stem = url.deletingPathExtension().lastPathComponent
        let old = url.deletingLastPathComponent()
            .appendingPathComponent(stem + ".previous.log")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: url, to: old)
        return open(url.path, O_CREAT | O_WRONLY | O_TRUNC | O_APPEND, 0o644)
    }

    func note(_ category: String, _ text: String,
              file: StaticString = #fileID, line: UInt = #line) {
        let t = String(format: "%.3f", Date().timeIntervalSince(started))
        let place = "\("\(file)".split(separator: "/").last ?? ""):\(line)"
        emit(log, Array("[\(category)] t=\(t) \(place) \(text)\n".utf8))
    }

    func output(_ bytes: [UInt8]) {
        emit(transcript, bytes)
        let text = String(decoding: bytes, as: UTF8.self)
        for piece in text.components(separatedBy: "\u{1b}]7777;").dropFirst() {
            let beat = piece.prefix(while: { c in c != "\u{07}" })
            note("beat", String(beat))
        }
    }

    private func emit(_ fd: Int32, _ bytes: [UInt8]) {
        if fd >= 0 {
            lock.lock()
            _ = bytes.withUnsafeBufferPointer { buffer in
                Darwin.write(fd, buffer.baseAddress, buffer.count)
            }
            lock.unlock()
        }
    }

}

@MainActor
enum Script {

    static func run(_ console: Console) async {
        let steps = Knobs.values("script")
        for (n, step) in steps.enumerated() {
            Diag.shared.note("script", "\(n + 1) \(step.debugDescription)")
            let outcome = await perform(step, console)
            Diag.shared.note("script", "\(n + 1) \(outcome)")
        }
        if !steps.isEmpty { Diag.shared.note("script", "done") }
    }

    private static func perform(_ step: String,
                                _ console: Console) async -> String {
        let parts = step.split(separator: ":", maxSplits: 1)
            .map { part in String(part) }
        let arg = parts.count > 1 ? parts[1] : ""
        var result = "ok"
        switch parts.first ?? "" {
        case "line":     console.send(.text(arg)); console.send(.enter)
        case "type":     console.send(.text(arg))
        case "key":      result = pressed(arg, console)
        case "wait":     try? await Task.sleep(for: .seconds(Double(arg) ?? 1))
            result = "waited \(arg) s"
        case "wait-for": result = await waited(for: arg, console)
        case "paste":    Pasteboard.set(arg); console.paste()
        case "select":   result = selected(arg, console)
        case "word":     result = worded(arg, console)
        case "copy":     result = copied(console)
        case "window":   result = AppWindow.resize(arg)
        case "switch":   result = await switched(arg, console)
        case "dump":     result = dumped(console.terminal)
        case "quit":     AppWindow.quit()
        default:         result = "unknown step"
        }
        return result
    }

    private static func key(_ name: String) -> KeyInput? {
        let keys: [String: KeyInput] = [
            "enter": .enter, "tab": .tab, "esc": .esc,
            "backspace": .backspace, "up": .up, "down": .down,
            "left": .left, "right": .right]
        var result = keys[name]
        if result == nil, name.hasPrefix("ctrl-"),
           let c = name.dropFirst(5).first {
            result = .ctrl(c)
        }
        return result
    }

    private static func pressed(_ name: String, _ console: Console) -> String {
        var result = "unknown key"
        if let input = key(name) {
            console.send(input)
            result = "ok"
        }
        return result
    }

    static func text(_ terminal: Terminal, from first: Int) -> String {
        var lines: [String] = []
        let count = terminal.totalLines
        for r in min(max(0, first), count)..<count {
            var line = ""
            for cell in terminal.lineCells(r) {
                line.unicodeScalars.append(cell.scalar)
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func waited(for text: String,
                               _ console: Console) async -> String {
        var first = console.terminal.scrollback.count + console.terminal.cursorRow
        let limit = Date().addingTimeInterval(Knobs.waitLimit)
        let start = Date()
        var found = Script.text(console.terminal, from: first).contains(text)
        while !found && Date() < limit {
            try? await Task.sleep(for: .milliseconds(200))
            if console.terminal.totalLines <= first { first = 0 }
            found = Script.text(console.terminal, from: first).contains(text)
        }
        let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
        return (found ? "found" : "timeout") + " in \(seconds) s"
    }

    private static func numbers(_ text: String) -> [Int] {
        text.split(separator: ",").compactMap { part in
            Int(part.trimmingCharacters(in: .whitespaces))
        }
    }

    private static func selected(_ arg: String, _ console: Console) -> String {
        let n = numbers(arg)
        var result = "want row,col,row,col"
        if n.count == 4 {
            let top = console.terminal.scrollback.count
            console.selectBegin(Console.GridPoint(row: top + n[0], col: n[1]))
            console.selectExtend(Console.GridPoint(row: top + n[2], col: n[3]))
            result = "selected \(console.selectedText().debugDescription)"
        }
        return result
    }

    private static func worded(_ arg: String, _ console: Console) -> String {
        let n = numbers(arg)
        var result = "want row,col"
        if n.count == 2 {
            let top = console.terminal.scrollback.count
            console.selectWord(Console.GridPoint(row: top + n[0], col: n[1]))
            result = "selected \(console.selectedText().debugDescription)"
        }
        return result
    }

    private static func copied(_ console: Console) -> String {
        console.copySelection()
        return "pasteboard \((Pasteboard.string ?? "").debugDescription)"
    }

    private static func restarted(_ console: Console,
                                  after generation: Int) async -> Bool {
        let limit = Date().addingTimeInterval(10)
        while console.generation == generation && Date() < limit {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return console.generation != generation
    }

    private static func switched(_ name: String,
                                 _ console: Console) async -> String {
        var result = "unknown guest"
        let defaults = UserDefaults.standard
        let generation = console.generation
        if let arch = GuestArch.named(name),
           defaults.string(forKey: "guestArch") == arch.rawValue {
            console.restart()
            result = "restart, guestArch already \(arch.rawValue)"
        } else if let arch = GuestArch.named(name) {
            defaults.set(arch.rawValue, forKey: "guestArch")
            result = "guestArch \(arch.rawValue)"
        }
        let done = await restarted(console, after: generation)
        return result + (done ? ", restarted" : ", no restart in 10 s")
    }

    private static func dumped(_ terminal: Terminal) -> String {
        let top = terminal.scrollback.count
        for r in 0..<terminal.rows {
            var line = ""
            for cell in terminal.lineCells(top + r) {
                line.unicodeScalars.append(cell.scalar)
            }
            while line.hasSuffix(" ") { line.removeLast() }
            Diag.shared.note("screen", "\(r) |\(line)|")
        }
        return "\(terminal.cols)x\(terminal.rows) cursor " +
               "\(terminal.cursorRow),\(terminal.cursorCol)"
    }

}
