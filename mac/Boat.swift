import SwiftUI

enum KeyInput: Sendable {
    case text(String)        // one or more printable characters
    case enter, backspace, tab, esc
    case ctrl(Character)     // Ctrl + key
    case up, down, left, right
}

protocol Session: AnyObject, Sendable { // Guest Session
    func start()
    func input(_ bytes: [UInt8])
    func resize(cols: Int, rows: Int)
    func shutdown(timeout: TimeInterval)
}

extension Session { func shutdown() { shutdown(timeout: 6) } }

enum Guest { nonisolated(unsafe) static weak var current: (any Session)? }

enum GuestArch: String, CaseIterable, Sendable {

    case riscv = "RISC-V"
    case arm64 = "ARM64"

    static var defaultForPlatform: GuestArch {
        var result = GuestArch.riscv
        #if os(macOS)
        result = .arm64
        #endif
        return result
    }

    static func named(_ name: String) -> GuestArch? {
        let wanted = name.lowercased()
        return allCases.first(where: { arch in
            arch.rawValue.lowercased().replacingOccurrences(of: "-", with: "") ==
                wanted.replacingOccurrences(of: "-", with: "")
        })
    }

}

@MainActor @Observable
final class Console {

    let terminal = Terminal()
    private var engine: (any Session)?

    private(set) var inputSeq = 0
    private(set) var generation = 0

    init() {
        Diag.shared.note("args", Knobs.arguments.dropFirst().joined(separator: " "))
        terminal.feedString("[tug] booting…\r\n")
    }

    func start() {
        if engine == nil {
            let gen = generation
            let stored = GuestArch(rawValue: UserDefaults.standard.string(forKey: "guestArch") ?? "")
            let arch = (gen == 0 ? Knobs.guest : nil) ?? stored ?? .defaultForPlatform
            Diag.shared.note("guest", "start \(arch.rawValue) generation \(gen)")
            terminal.respond = { [weak self] bytes in self?.engine?.input(bytes) }
            let e = makeGuestSession(arch,
                onOutput: { [weak self] bytes in
                    Task { @MainActor in
                        if let s = self, s.generation == gen {
                            Diag.shared.output(bytes)
                            s.terminal.feed(bytes)
                        }
                    }
                },
                onExit: { [weak self] status in
                    Task { @MainActor in
                        Diag.shared.note("guest", "exit status \(status) generation \(gen)")
                        if let s = self, s.generation == gen {
                            s.terminal.feedString("\r\n[tug] guest powered off (status \(status))\r\n")
                        }
                    }
                })
            engine = e
            e.start()
        }
    }

    func restart() {
        Diag.shared.note("guest", "restart from generation \(generation)")
        generation &+= 1
        let old = engine
        engine = nil
        terminal.reset()
        terminal.feedString("[tug] switching backend…\r\n")
        if let old {
            DispatchQueue.global(qos: .userInitiated).async {
                old.shutdown()
                DispatchQueue.main.async { [weak self] in self?.start() }
            }
        } else {
            start()
        }
    }

    /// Feed a key from either keyboard to the guest as terminal bytes.
    func send(_ key: KeyInput) { inputSeq &+= 1; engine?.input(terminal.bytes(for: key)) }

    func setSize(cols: Int, rows: Int) {
        terminal.resize(cols: cols, rows: rows)
        engine?.resize(cols: cols, rows: rows)
    }

    struct GridPoint: Equatable { var row: Int; var col: Int }

    private(set) var selAnchor: GridPoint?
    private(set) var selFocus: GridPoint?

    var selectionRange: (lo: GridPoint, hi: GridPoint)? {
        var result: (lo: GridPoint, hi: GridPoint)? = nil
        if let a = selAnchor, let f = selFocus, a != f {
            let before = a.row < f.row || (a.row == f.row && a.col <= f.col)
            result = before ? (a, f) : (f, a)
        }
        return result
    }

    func selectBegin(_ p: GridPoint) { selAnchor = p; selFocus = p }
    func selectExtend(_ p: GridPoint) { if selAnchor == nil { selAnchor = p }; selFocus = p }
    func selectClear() { selAnchor = nil; selFocus = nil }

    func selectWord(_ p: GridPoint) {
        let cells = terminal.lineCells(p.row)
        func word(_ c: Cell) -> Bool { c.scalar != " " }
        if cells.isEmpty {
            selectClear()
        } else {
            let col = min(p.col, cells.count - 1)
            var s = col
            var e = col
            if word(cells[col]) {
                while s > 0, word(cells[s - 1]) { s -= 1 }
                while e + 1 < cells.count, word(cells[e + 1]) { e += 1 }
            }
            selAnchor = GridPoint(row: p.row, col: s)
            selFocus  = GridPoint(row: p.row, col: e + 1)
        }
    }

    func selectedCols(row r: Int) -> Range<Int>? {
        var result: Range<Int>? = nil
        if let (lo, hi) = selectionRange, r >= lo.row, r <= hi.row {
            let w = terminal.lineCells(r).count
            let s = (r == lo.row) ? lo.col : 0
            let e = (r == hi.row) ? hi.col : w
            if s < e { result = s..<e }
        }
        return result
    }

    func selectedText() -> String {
        var lines: [String] = []
        if let (lo, hi) = selectionRange {
            for r in lo.row...hi.row {
                let cells = terminal.lineCells(r)
                let s = (r == lo.row) ? lo.col : 0
                let e = (r == hi.row) ? hi.col : cells.count
                var line = ""
                for c in max(0, s)..<min(e, cells.count) { line.append(Character(cells[c].scalar)) }
                while line.hasSuffix(" ") { line.removeLast() }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    func copySelection() {
        let s = selectedText()
        if !s.isEmpty { Pasteboard.set(s) }
    }

    func paste() {
        if let s = Pasteboard.string, !s.isEmpty {
            let cr = s.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            inputSeq &+= 1
            engine?.input(Array(cr.utf8))
        }
    }
}

final class TugEngine: Session, @unchecked Sendable {

    private var handle: OpaquePointer?
    private var blobs: [UnsafeMutableBufferPointer<UInt8>] = [] // payload, kept alive
    private var thread: Thread?
    private let finished = DispatchSemaphore(value: 0) // signaled when tug_run returns
    private var didShutdown = false
    private let feeder = DispatchQueue(label: "tug.input")
    private var feedStopped = false
    private var diskPath: UnsafeMutablePointer<CChar>?
    private let cmdline = strdup("console=hvc0 virtio_net.napi_tx=false" + Knobs.beat)
    private let onOutput: @Sendable ([UInt8]) -> Void
    private let onExit: @Sendable (Int32) -> Void

    init(onOutput: @escaping @Sendable ([UInt8]) -> Void,
         onExit:   @escaping @Sendable (Int32) -> Void) {
        self.onOutput = onOutput
        self.onExit = onExit
    }

    func start() {
        if let bios   = loadResource("bios",   "bin"),
           let kernel = loadResource("kernel", "bin"),
           let initrd = loadResource("initrd", "cgz") {
            boot(bios, kernel, initrd)
        } else {
            onOutput(Array("[tug] error: bundled payload missing\r\n".utf8))
        }
    }

    private func boot(_ bios: UnsafeMutableBufferPointer<UInt8>,
                      _ kernel: UnsafeMutableBufferPointer<UInt8>,
                      _ initrd: UnsafeMutableBufferPointer<UInt8>) {
        if let path = DiskStore.dataDiskPath() {
            diskPath = strdup(path)
        } else {
            onOutput(Array("[tug] warning: data disk unavailable — apk won't persist\r\n".utf8))
        }
        var settings = tug_settings()
        settings.ram_mb = 512
        settings.open   = 1
        settings.bios   = UnsafePointer(bios.baseAddress);   settings.bios_len   = Int32(bios.count)
        settings.kernel = UnsafePointer(kernel.baseAddress); settings.kernel_len = Int32(kernel.count)
        settings.initrd = UnsafePointer(initrd.baseAddress); settings.initrd_len = Int32(initrd.count)
        settings.disk_path = UnsafePointer(diskPath)
        settings.cmdline = UnsafePointer(cmdline)
        var host = tug_host()
        host.ctx = Unmanaged.passUnretained(self).toOpaque()
        host.console_out = { ctx, data, len in
            if let ctx, let data, len > 0 {
                let me = Unmanaged<TugEngine>.fromOpaque(ctx).takeUnretainedValue()
                me.onOutput(Array(UnsafeBufferPointer(start: data, count: Int(len))))
            }
        }
        host.exited = { ctx, status in
            if let ctx {
                let me = Unmanaged<TugEngine>.fromOpaque(ctx).takeUnretainedValue()
                me.onExit(status)
            }
        }
        handle = withUnsafePointer(to: &settings) { sp in
            withUnsafePointer(to: &host) { hp in tug_new(sp, hp) }
        }
        if handle != nil {
            run()
        } else {
            onOutput(Array("[tug] error: tug_new failed\r\n".utf8))
        }
    }

    private func run() {
        Guest.current = self
        let t = Thread { [weak self] in
            if let self, let h = self.handle {
                _ = tug_run(h)
                self.finished.signal()
            }
        }
        t.name = "tug-run"
        t.stackSize = 8 << 20
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    func input(_ bytes: [UInt8]) {
        if let h = handle, !bytes.isEmpty {
            feeder.async { [weak self] in self?.fed(h, bytes) }
        }
    }

    private func fed(_ h: OpaquePointer, _ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count && !feedStopped {
            let took = bytes.withUnsafeBufferPointer { buffer in
                Int(tug_input(h, buffer.baseAddress! + offset,
                              Int32(buffer.count - offset)))
            }
            offset += took
            if took == 0 { usleep(5_000) }
        }
    }

    func shutdown(timeout: TimeInterval = 6) {
        if let h = handle, !didShutdown {
            didShutdown = true
            tug_power_button(h)
            let ended = finished.wait(timeout: .now() + timeout) == .success ||
                        stopEnded(h)
            if ended {
                feedStopped = true
                feeder.sync {}
                tug_free(h)
                handle = nil
                free(diskPath)
                diskPath = nil
                for blob in blobs { blob.deallocate() }
                blobs = []
            }
        }
    }

    private func stopEnded(_ h: OpaquePointer) -> Bool {
        tug_stop(h)
        return finished.wait(timeout: .now() + 1.5) == .success
    }

    func resize(cols: Int, rows: Int) {
        if let h = handle { tug_resize(h, Int32(cols), Int32(rows)) }
    }

    func stop() { if let h = handle { tug_stop(h) } }

    private func loadResource(_ name: String, _ ext: String) -> UnsafeMutableBufferPointer<UInt8>? {
        var result: UnsafeMutableBufferPointer<UInt8>? = nil
        if let url = Bundle.main.url(forResource: name, withExtension: ext),
           let data = try? Data(contentsOf: url) {
            let buf = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: data.count)
            _ = data.copyBytes(to: buf)
            blobs.append(buf)
            result = buf
        }
        return result
    }
}

enum DiskStore {

    private struct Bad: Error {}

    static func dataDiskPath(resource: String = "data",
                             filename: String = "tug-data.img") -> String? {
        let fm = FileManager.default
        var result: String? = nil
        if let docs = try? fm.url(for: .documentDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true) {
            let dst = docs.appendingPathComponent(filename)
            if fm.fileExists(atPath: dst.path) {
                result = dst.path
            } else if let src = Bundle.main.url(forResource: resource, withExtension: "sparse") {
                do {
                    try expand(from: src, to: dst)
                    result = dst.path
                } catch {
                    try? fm.removeItem(at: dst)
                }
            }
        }
        return result
    }

    private static func u64(_ data: Data, at i: Int) -> UInt64? {
        var result: UInt64? = nil
        if i + 8 <= data.count {
            var v: UInt64 = 0
            for k in 0..<8 { v |= UInt64(data[i + k]) << (8 * k) }
            result = v
        }
        return result
    }

    private static func extent(_ data: Data, at i: Int) -> (offset: UInt64, length: Int)? {
        var result: (offset: UInt64, length: Int)? = nil
        if let off = u64(data, at: i), let len = u64(data, at: i + 8),
           len <= UInt64(data.count - i - 16) {
            result = (off, Int(len))
        }
        return result
    }

    private static func wrote(_ data: Data, from start: Int, length: Int,
                              to fd: Int32, at offset: UInt64) -> Bool {
        data.withUnsafeBytes { raw in
            pwrite(fd, raw.baseAddress!.advanced(by: start), length, off_t(offset)) == length
        }
    }

    private static func extentsEnd(_ data: Data, from start: Int, to fd: Int32) -> Int {
        var i = start
        var next = extent(data, at: i)
        while let found = next,
              wrote(data, from: i + 16, length: found.length, to: fd, at: found.offset) {
            i += 16 + found.length
            next = extent(data, at: i)
        }
        return i
    }

    static func expand(from src: URL, to dst: URL) throws {
        let data = try Data(contentsOf: src, options: .mappedIfSafe)
        var end = -1
        if let total = u64(data, at: 8), data[0..<8].elementsEqual("TUGSPRS1".utf8) {
            let fd = open(dst.path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
            if fd >= 0 {
                if ftruncate(fd, off_t(total)) == 0 { end = extentsEnd(data, from: 16, to: fd) }
                close(fd)
            }
        }
        if end != data.count { throw Bad() }
    }
}

enum Term {
    static let bg = Color(red: 0.043, green: 0.055, blue: 0.078) // near-black ink
    static let fg = Color(red: 0.84,  green: 0.88,  blue: 0.98)
    static let selection = Color(red: 0.20, green: 0.42, blue: 0.78) // drag-select highlight
    static let fontSize: CGFloat = 13
}

struct TerminalView: View {

    let console: Console

    @FocusState private var focused: Bool
    @AppStorage("guestArch") private var guestArch = GuestArch.defaultForPlatform.rawValue

    var body: some View {
        TerminalScreenView(console: console, focused: focused) { cols, rows in
            console.setSize(cols: cols, rows: rows)
        }
        .padding(4)
        .background(Term.bg)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true; console.start() }
        .onChange(of: guestArch) { _, _ in console.restart() }
        .task { await Script.run(console) }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onKeyPress(phases: [.down, .repeat]) { press in handle(press) }
    }

    private func clipboard(_ characters: String) -> KeyPress.Result {
        var result = KeyPress.Result.ignored
        if characters == "c" && console.selectionRange != nil {
            console.copySelection()
            result = .handled
        } else if characters == "v" {
            console.paste()
            result = .handled
        }
        return result
    }

    private func special(_ key: KeyEquivalent) -> KeyInput? {
        let keys: [(KeyEquivalent, KeyInput)] = [
            (.return, .enter), (.delete, .backspace), (.tab, .tab),
            (.escape, .esc), (.upArrow, .up), (.downArrow, .down),
            (.leftArrow, .left), (.rightArrow, .right)]
        return keys.first(where: { pair in pair.0 == key })?.1
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        var result = KeyPress.Result.handled
        if press.modifiers.contains(.command) {
            result = clipboard(press.characters)
        } else if let key = special(press.key) {
            console.send(key)
        } else if press.modifiers.contains(.control), let c = press.characters.first {
            console.send(.ctrl(c))
        } else if !press.characters.isEmpty {
            console.send(.text(press.characters))
        } else {
            result = .ignored
        }
        return result
    }
}

enum KeyKind: Sendable {
    case char
    case mod(Mod)
    case special(KeyInput)
    case fn                      // F-keys: present for completeness, reserved
}

enum Mod: Sendable { case shift, ctrl, alt, caps }

struct KKey: Identifiable, Sendable {
    let id = UUID()
    let kind: KeyKind
    let cap: String              // unshifted label / character
    let shiftCap: String         // shifted label / character
    let weight: CGFloat          // relative width within its row

    static func c(_ lower: String, _ upper: String, _ w: CGFloat = 1) -> KKey {
        KKey(kind: .char, cap: lower, shiftCap: upper, weight: w)
    }
    static func k(_ label: String, _ input: KeyInput, _ w: CGFloat = 1) -> KKey {
        KKey(kind: .special(input), cap: label, shiftCap: label, weight: w)
    }
    static func m(_ label: String, _ mod: Mod, _ w: CGFloat = 1) -> KKey {
        KKey(kind: .mod(mod), cap: label, shiftCap: label, weight: w)
    }
    static func fn(_ label: String, _ w: CGFloat = 1) -> KKey {
        KKey(kind: .fn, cap: label, shiftCap: label, weight: w)
    }
}

enum KB {
    static let rows: [[KKey]] = [
        [.k("esc", .esc, 1.3)] + (1...12).map { number in KKey.fn("F\(number)") },
        [.c("`","~"), .c("1","!"), .c("2","@"), .c("3","#"), .c("4","$"), .c("5","%"),
         .c("6","^"), .c("7","&"), .c("8","*"), .c("9","("), .c("0",")"), .c("-","_"),
         .c("=","+"), .k("⌫", .backspace, 1.8)],
        [.k("⇥", .tab, 1.5), .c("q","Q"), .c("w","W"), .c("e","E"), .c("r","R"), .c("t","T"),
         .c("y","Y"), .c("u","U"), .c("i","I"), .c("o","O"), .c("p","P"), .c("[","{"),
         .c("]","}"), .c("\\","|", 1.5)],
        [.m("⇪", .caps, 1.8), .c("a","A"), .c("s","S"), .c("d","D"), .c("f","F"), .c("g","G"),
         .c("h","H"), .c("j","J"), .c("k","K"), .c("l","L"), .c(";",":"), .c("'","\""),
         .k("⏎", .enter, 2.0)],
        [.m("⇧", .shift, 2.3), .c("z","Z"), .c("x","X"), .c("c","C"), .c("v","V"), .c("b","B"),
         .c("n","N"), .c("m","M"), .c(",","<"), .c(".",">"), .c("/","?"), .m("⇧", .shift, 2.3)],
        [.m("⌃", .ctrl, 1.4), .m("⌥", .alt, 1.2), .k(" ", .text(" "), 6.0),
         .m("⌃", .ctrl, 1.4), .k("←", .left), .k("↑", .up), .k("↓", .down), .k("→", .right)],
    ]
}

struct SoftKeyboardView: View {

    let console: Console
    @State private var shift = false
    @State private var caps  = false
    @State private var ctrl  = false
    @State private var alt   = false

    var body: some View {
        VStack(spacing: 5) {
            ForEach(KB.rows.indices, id: \.self) { r in
                KeyRow(keys: KB.rows[r], upper: shift || caps,
                       active: { key in active(for: key) }, tap: tap)
            }
        }
        .padding(6)
        .background(.regularMaterial)
    }

    private func active(for key: KKey) -> Bool {
        switch key.kind {
        case .mod(.shift): return shift
        case .mod(.caps):  return caps
        case .mod(.ctrl):  return ctrl
        case .mod(.alt):   return alt
        default:           return false
        }
    }

    private func tap(_ key: KKey) {
        switch key.kind {
        case .mod(let m):
            switch m {
            case .shift: shift.toggle()
            case .caps:  caps.toggle()
            case .ctrl:  ctrl.toggle()
            case .alt:   alt.toggle()
            }
        case .special(let input):
            console.send(input); shift = false; ctrl = false
        case .fn:
            break // reserved for the tug bridge
        case .char:
            let isLetter = key.cap.first?.isLetter ?? false
            let upper = isLetter ? (caps != shift) : shift
            let out = upper ? key.shiftCap : key.cap
            if ctrl, let ch = out.first { console.send(.ctrl(ch)) }
            else { console.send(.text(out)) }
            shift = false; ctrl = false  // one-shot modifiers (caps is sticky)
        }
    }
}

struct KeyRow: View {

    let keys: [KKey]
    let upper: Bool
    let active: (KKey) -> Bool
    let tap: (KKey) -> Void

    var body: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 5
            let total = keys.reduce(0) { sum, key in sum + key.weight }
            let unit = (geo.size.width - spacing * CGFloat(keys.count - 1)) / max(total, 1)
            HStack(spacing: spacing) {
                ForEach(keys) { key in
                    KeyButton(key: key, upper: upper, active: active(key)) { tap(key) }
                        .frame(width: max(unit * key.weight, 1))
                }
            }
        }
        .frame(height: 42)
    }
}

struct KeyButton: View {

    let key: KKey
    let upper: Bool
    let active: Bool
    let action: () -> Void

    private var label: String {
        var result = key.cap
        if case .char = key.kind, upper { result = key.shiftCap }
        return result
    }

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? Color.white : Color.primary)
        .background(active ? Color.accentColor : Color.primary.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}
