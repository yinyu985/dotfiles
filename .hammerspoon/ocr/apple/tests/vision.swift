// After build.sh: xcrun swift ocr/apple/tests/vision.swift
// Unlike the Lua fixtures, recognition can vary across macOS releases.
import AppKit

let fm = FileManager.default
let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("visionocr")
let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
defer { try? fm.removeItem(at: dir) }

func check(_ passed: Bool, _ message: String) {
    guard !passed else { return }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    try? fm.removeItem(at: dir)
    exit(1)
}

struct Result: Decodable {
    struct Item: Decodable {
        let text: String
        let x, y, height: Double
    }
    struct Metadata: Decodable { let refineMS: Double }
    let items: [Item]
    let metadata: Metadata
}

func recognize(_ rows: [[String]], dense: Bool = false) throws -> Result {
    let w = dense ? 2560 : 1240, h = dense ? 1600 : 440
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    let font = NSFont.systemFont(ofSize: dense ? 12 : 22)
    for (i, row) in rows.enumerated() {
        for (j, text) in row.enumerated() {
            let x = dense ? [30, 700, 1000, 1300, 1600, 1900][j] : 35 + j * 310
            let y = dense ? 1540 - i * 28 : 370 - i * 46
            text.draw(at: NSPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: NSColor.black])
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    let input = dir.appendingPathComponent("fixture.png"), output = dir.appendingPathComponent("result.json")
    try image.representation(using: .png, properties: [:])!.write(to: input)
    let process = Process()
    process.executableURL = helper
    process.arguments = ["--details", "--output", output.path, "--", input.path]
    try process.run()
    process.waitUntilExit()
    check(process.terminationStatus == 0, "visionocr failed")
    return try JSONDecoder().decode(Result.self, from: Data(contentsOf: output))
}

for (name, cells) in [
    ("digits", ["0700 HKEX", "0941 HKEX", "9988 HKEX", "0005 HKEX", "0001 HKEX", "0939 HKEX"]),
    ("plain", ["AAPL NASDAQ", "MSFT NASDAQ", "NVDA NASDAQ", "AMZN NASDAQ", "GOOGL NASDAQ", "META NASDAQ"]),
    ("labels", ["FILE MENU", "EDIT NOTES", "OPEN FILES", "NEXT PAGE", "VIEW DETAILS", "LAST PAGE"])
] {
    let result = try recognize(cells.map { [$0, "1,234.50", "+2.50%", "240 shares"] })
    check((result.metadata.refineMS > 0) == (name != "labels"), "unexpected re-read: \(name)")
    check(result.items.count == cells.count * 4, "missing fields: \(name)")
}

let tickers = "AAPL MSFT NVDA BRK.B TSLA AMZN GOOGL META AVGO COST JPM LLY WMT XOM UNH ORCL MA HD PG JNJ NFLX BAC KO PEP ADBE CRM CSCO TMO ABT WFC MCD ACN LIN ABBV DHR TXN NEE PM UPS LOW INTU AMGN SBUX CAT BA GE IBM MMM CVX DIS GM F".split(separator: " ")
var grid: [[String]] = []
for (i, symbol) in tickers.enumerated() {
    grid.append(["\(symbol) NASDAQ.NMS", String(format: "%.2f", Double(i) * 13.37),
        String(format: "%+.2f%%", Double(i) * 0.31 - 3), String(format: "1,%03d.32", i * 17),
        String(format: "%+.2f%%", Double(i) * -0.42), "\(i * 37) shares"])
}
let result = try recognize(grid, dense: true)
var matched = 0
for (i, row) in grid.enumerated() {
    let cells = result.items.filter { abs(($0.y + $0.height / 2) * 1600 - Double(1547 - i * 28)) < 12 }
        .sorted { $0.x < $1.x }
    matched += zip(cells, row).filter { $0.text == $1 }.count
}
let total = grid.count * grid[0].count
print("Dense grid: \(matched)/\(total) exact fields; \(result.items.count) observations")
check(matched * 10 >= total * 9, "check the dense grid for missing or shifted columns")
