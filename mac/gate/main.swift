import Foundation

let esc = "\u{1b}"
let csi = esc + "["

@MainActor func cells(_ row: [Cell]) -> String {
    var text = ""
    var attrs = ""
    for cell in row {
        text.unicodeScalars.append(cell.scalar)
        attrs += cell.attrs == CellAttrs() ? "." : "<\(cell.attrs)>"
    }
    return text + "|" + attrs
}

@MainActor func dump(_ terminal: Terminal) -> String {
    var lines: [String] = []
    for row in 0..<terminal.totalLines {
        lines.append(cells(terminal.lineCells(row)))
    }
    lines.append("cursor \(terminal.cursorRow) \(terminal.cursorCol)" +
                 " visible \(terminal.cursorVisible) alt \(terminal.onAlt)" +
                 " size \(terminal.cols)x\(terminal.rows)" +
                 " scrollback \(terminal.scrollback.count)")
    return lines.joined(separator: "\n")
}

@MainActor func scene(_ name: String, cols: Int = 12, rows: Int = 5,
                      _ steps: [String]) {
    let terminal = Terminal(cols: cols, rows: rows)
    var replies: [UInt8] = []
    terminal.respond = { bytes in replies += bytes }
    for step in steps {
        if step.hasPrefix("resize ") {
            let size = step.split(separator: " ").compactMap { part in
                Int(part)
            }
            terminal.resize(cols: size[0], rows: size[1])
        } else if step == "reset" {
            terminal.reset()
        } else {
            terminal.feedString(step)
        }
        print("== \(name): \(step.debugDescription)")
        print(dump(terminal))
    }
    print("replies \(replies)")
    let keys: [KeyInput] = [.text("a"), .enter, .backspace, .tab, .esc,
                            .up, .down, .left, .right, .ctrl("c"),
                            .ctrl("["), .ctrl("1")]
    print("keys \(keys.map { key in terminal.bytes(for: key) })")
}

struct Dice {
    var state: UInt64
    mutating func roll(_ sides: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(sides))
    }
}

@MainActor func fuzz(seed: UInt64, count: Int) {
    let pieces = ["a", "bc", " ", "\r", "\n", "\t", "\u{8}", "é", "漢",
                  "😀", "\u{ff}", "\u{c3}", esc, "[", "]", ";", "?", "0", "1", "2",
                  "5", "9", "25", "38", "48", "1049", "47", "7", "A", "B",
                  "C", "D", "E", "F", "G", "H", "J", "K", "L", "M", "P",
                  "S", "T", "X", "@", "c", "d", "f", "h", "l", "m", "n",
                  "r", "s", "u", "8", "(", "\u{7}", "\\"]
    var dice = Dice(state: seed)
    let terminal = Terminal(cols: 20, rows: 6)
    var replies = 0
    terminal.respond = { bytes in replies += bytes.count }
    for round in 0..<count {
        var chunk: [UInt8] = []
        for _ in 0..<(1 + dice.roll(6)) {
            let piece = pieces[dice.roll(pieces.count)]
            chunk += piece == "\u{ff}" ? [0xff] :
                     piece == "\u{c3}" ? [0xc3] : Array(piece.utf8)
        }
        terminal.feed(chunk)
        if round % 97 == 0 {
            terminal.resize(cols: 4 + dice.roll(30), rows: 3 + dice.roll(10))
        }
        if round % 500 == 0 {
            print("== fuzz \(seed) round \(round)")
            print(dump(terminal))
        }
    }
    print("== fuzz \(seed) end, replies \(replies)")
    print(dump(terminal))
}

@MainActor func selection() {
    let console = Console()
    console.terminal.feedString("\r\nhello  wide world\r\n  two  \r\nlast")
    let points = [Console.GridPoint(row: 2, col: 1),
                  Console.GridPoint(row: 2, col: 5),
                  Console.GridPoint(row: 2, col: 99),
                  Console.GridPoint(row: 3, col: 0),
                  Console.GridPoint(row: 3, col: 3),
                  Console.GridPoint(row: 40, col: 0)]
    for point in points {
        console.selectWord(point)
        print("word \(point): '\(console.selectedText())'" +
              " range \(String(describing: console.selectionRange))")
    }
    console.selectBegin(Console.GridPoint(row: 4, col: 2))
    console.selectExtend(Console.GridPoint(row: 2, col: 3))
    print("drag: '\(console.selectedText())'")
    for row in 0..<6 {
        let columns = console.selectedCols(row: row)
        print("cols \(row): \(String(describing: columns))")
    }
    console.selectClear()
    print("clear: '\(console.selectedText())'")
}

@MainActor func everyScene() {
    scene("text", ["abc\r\ndef", "\tX\u{8}\u{8}Y", "0123456789abWRAP",
                   "\(csi)?7l0123456789abcdNOWRAP\(csi)?7h",
                   "1\n2\n3\n4\n5\n6\n7", "é漢😀\u{7}"])
    scene("cursor", ["\(csi)3;4HA", "\(csi)AB\(csi)2BC\(csi)3DD\(csi)2CE",
                     "\(csi)2EF\(csi)9FG", "\(csi)5GH\(csi)4dI\(csi)2;2fJ",
                     "\(csi)99;99HK\(csi)0;0HL", "\(esc)7\(csi)4;4HM\(esc)8N",
                     "\(csi)sO\(csi)5;5HP\(csi)uQ"])
    scene("erase", ["0123456789ab\r\n0123456789ab\r\n0123456789ab\(csi)2;5H",
                    "\(csi)K", "\(csi)1K", "\(csi)3;3H\(csi)2K",
                    "\(csi)1;6H\(csi)3X\(csi)2@\(csi)1P",
                    "\(csi)2;2H\(csi)1J", "\(csi)J", "xyz\(csi)2J"])
    scene("scroll", ["1\r\n2\r\n3\r\n4\r\n5", "\(csi)2;4r",
                     "\(csi)4;1H\n\nA", "\(csi)2;1H\(esc)MB\(esc)MC",
                     "\(csi)3;1H\(csi)1L", "\(csi)1M", "\(csi)2S",
                     "\(csi)1T", "\(esc)DD\(esc)EE",
                     "\(csi)r\(csi)5;1H\n\nz"])
    scene("sgr", ["\(csi)1ma\(csi)2mb\(csi)4mc\(csi)7md\(csi)22me",
                  "\(csi)24;27mf\(csi)31;42mg\(csi)91;102mh\(csi)39;49mi",
                  "\(csi)38;5;200mj\(csi)48;5;17mk\(csi)38;2;1;2;300ml",
                  "\(csi)48;2;9;8;7mm\(csi)0mn\(csi)mo\(csi)41m\(csi)K"])
    scene("modes", ["main\(csi)?1049halt", "\(csi)?25l\(csi)?1hX",
                    "resize 8 3", "\(csi)?1049l", "\(csi)?47hq\(csi)?47l",
                    "\(csi)6n\(csi)c\(csi)>c\(csi)5n",
                    "\(esc)]0;title\u{7}t",
                    "\(esc)]0;title\(esc)\\u\(esc)(Bv", "\(esc)cw", "reset"])
    scene("appkeys", ["\(csi)?1h"])
    scene("resize", cols: 10, rows: 4,
          ["a\r\nb\r\nc\r\nd\r\ne\r\nf\r\n0123456789", "resize 6 3",
           "resize 14 6", "resize 14 2", "x\r\ny", "resize 3 9"])
    fuzz(seed: 1, count: 4000)
    fuzz(seed: 2, count: 4000)
    selection()
}

func expandStatus(_ source: String, _ target: String) -> Int32 {
    var status: Int32 = 0
    do {
        try DiskStore.expand(from: URL(fileURLWithPath: source),
                             to: URL(fileURLWithPath: target))
    } catch {
        print("expand failed: \(error)")
        status = 1
    }
    return status
}

let arguments = CommandLine.arguments
if arguments.count == 4 && arguments[1] == "expand" {
    exit(expandStatus(arguments[2], arguments[3]))
} else {
    MainActor.assumeIsolated { everyScene() }
}
