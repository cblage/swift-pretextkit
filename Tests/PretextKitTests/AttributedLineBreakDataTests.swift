import CoreGraphics
import CoreText
import Foundation
import XCTest

@testable import PretextKit

final class AttributedLineBreakDataTests: XCTestCase {
    private let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)

    private func font(_ size: CGFloat) -> CTFont {
        CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    private func attributed(_ string: String, size: CGFloat = 18) -> NSMutableAttributedString {
        NSMutableAttributedString(string: string, attributes: [fontKey: font(size)])
    }

    private func advance(_ string: String, size: CGFloat = 18) -> Float {
        let value = attributed(string, size: size)
        let line = CTLineCreateWithAttributedString(value as CFAttributedString)
        return Float(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private func cursor(_ segment: Int, _ grapheme: Int = 0) -> LayoutCursor {
        LayoutCursor(segmentIndex: segment, graphemeIndex: grapheme)
    }

    // Keep an independent record of each result without retaining either input.
    private struct Line: Equatable, Sendable {
        let start: LayoutCursor
        let end: LayoutCursor
        let width: UInt64
        let fitted: UInt32
        let refused: UInt32
        let ascent: UInt64
        let descent: UInt64

        init(_ range: LayoutLineRange, _ metrics: (ascent: CGFloat, descent: CGFloat)) {
            start = range.start
            end = range.end
            width = Double(range.width).bitPattern
            fitted = range.bounds.fitted.bitPattern
            refused = range.bounds.refused.bitPattern
            ascent = Double(metrics.ascent).bitPattern
            descent = Double(metrics.descent).bitPattern
        }
    }

    private static func lines(
        count: Int, next: (LayoutCursor) -> LayoutLineRange?,
        metrics: (LayoutLineRange) -> (ascent: CGFloat, descent: CGFloat)
    ) -> [Line]? {
        var result: [Line] = []
        var position = LayoutCursor.start
        while let line = next(position) {
            let end = line.end
            guard line.start == position, end.segmentIndex <= count,
                end.segmentIndex > position.segmentIndex
                    || (end.segmentIndex == position.segmentIndex
                        && end.graphemeIndex > position.graphemeIndex)
            else { return nil }
            result.append(Line(line, metrics(line)))
            position = end
        }
        return position == LayoutCursor(segmentIndex: count, graphemeIndex: 0) ? result : nil
    }

    @discardableResult
    private func check(_ text: PreparedAttributedText) throws -> AttributedLineBreakData {
        let before = text.estimatedStorageBytes
        let data = text.lineBreakData()
        let bytes = data.estimatedStorageBytes
        XCTAssertGreaterThanOrEqual(bytes, MemoryLayout<AttributedLineBreakData>.stride)
        XCTAssertEqual(data.segmentCount, text.segmentCount)
        for i in 0..<min(data.segmentCount, text.segmentCount) {
            XCTAssertEqual(data.kind(at: i), text.kind(at: i))
            XCTAssertEqual(data.width(at: i).bitPattern, text.width(at: i).bitPattern)
            let pair = data.metrics(at: i)
            let expected = text.metrics(at: i)
            XCTAssertEqual(pair.ascent.bitPattern, expected.ascent.bitPattern)
            XCTAssertEqual(pair.descent.bitPattern, expected.descent.bitPattern)
        }
        for tab: CGFloat? in [nil, 23.125, 0] {
            for room: CGFloat in [1, 21.375, 78.25, 157.875, 610, .infinity] {
                let expected = try XCTUnwrap(
                    Self.lines(
                        count: text.segmentCount,
                        next: {
                            layoutNextLine(text, start: $0, maxWidth: room, tabStopAdvance: tab)
                        },
                        metrics: text.lineMetrics))
                let actual = Self.lines(
                    count: data.segmentCount,
                    next: { layoutNextLine(data, start: $0, maxWidth: room, tabStopAdvance: tab) },
                    metrics: data.lineMetrics)
                XCTAssertEqual(actual, expected, "Width \(room), tab \(String(describing: tab))")
            }
        }
        XCTAssertEqual(text.estimatedStorageBytes, before)
        XCTAssertEqual(data.estimatedStorageBytes, bytes)
        return data
    }

    func testEmptyProjectionHasNoLineOrHeight() throws {
        let text = prepareAttributed(attributed(""))
        for value in [text, text.scaled(by: 1.3).scaled(by: 1.1)] {
            let data = try check(value)
            XCTAssertEqual(data.segmentCount, 0)
            XCTAssertNil(layoutNextLine(data, start: .start, maxWidth: 0))
            let empty = LayoutLineRange(width: 0, start: .start, end: .start)
            let metrics = data.lineMetrics(of: empty)
            XCTAssertEqual(metrics.ascent.bitPattern, CGFloat.zero.bitPattern)
            XCTAssertEqual(metrics.descent.bitPattern, CGFloat.zero.bitPattern)
        }
    }

    func testMixedFontsHyphensAndUnicodeKeepEveryBreakAndMetric() throws {
        let word = String(repeating: "e\u{301}wé", count: 40)
        let source = attributed(
            "hy\u{AD}phen\nhy\u{AD}phen\n\n"
                + "a  b\t\t🧑🏽‍🚀\u{200B}漢字\u{A0}café\r\n" + word)
        let largeHyphen = (source.string as NSString).range(of: "\u{AD}", options: .backwards)
        source.addAttribute(fontKey, value: font(31), range: largeHyphen)
        let text = prepareAttributed(source)
        let data = try check(text)
        let hyphens = [advance("-"), advance("-", size: 31)]
        XCTAssertNotEqual(hyphens[0].bitPattern, hyphens[1].bitPattern)
        for (start, width) in zip([0, 4], hyphens) {
            let fit = advance("hy") + width
            let line = try XCTUnwrap(
                layoutNextLine(data, start: cursor(start), maxWidth: CGFloat(fit)))
            XCTAssertEqual(line.end, cursor(start + 2))
            XCTAssertEqual(line.bounds.fitted.bitPattern, fit.bitPattern)
            let painted = try XCTUnwrap(
                layoutNextLine(data, start: cursor(start + 1), maxWidth: CGFloat(width)))
            XCTAssertEqual(painted.width.bitPattern, CGFloat(width).bitPattern)
        }
        let kinds = (0..<data.segmentCount).map { data.kind(at: $0) }
        XCTAssertTrue(kinds.contains(.preservedSpace))
        XCTAssertTrue(kinds.contains(.zeroWidthBreak))
        let tail = data.segmentCount - 1
        let resumed = try XCTUnwrap(layoutNextLine(data, start: cursor(tail, 3), maxWidth: 1))
        XCTAssertEqual(resumed.end, cursor(tail, 4))
        XCTAssertEqual(resumed.width.bitPattern, CGFloat(advance("e\u{301}")).bitPattern)
        let range = text.utf16Range(of: resumed)
        XCTAssertEqual(range, NSRange(location: source.length - word.utf16.count + 4, length: 2))
        XCTAssertGreaterThanOrEqual(
            data.estimatedStorageBytes,
            MemoryLayout<AttributedLineBreakData>.stride + word.count * MemoryLayout<Float>.stride)
        try check(text.scaled(by: 1.3).scaled(by: 1.1))
        try check(text.scaled(by: -1))
    }

    func testTabStopsAndAttachmentExtremesRoundAtEachScale() throws {
        let text = prepareAttributed(attributed("\u{FFFC}\t\t\u{FFFC}\n\n")) { offset in
            offset == 0
                ? AttachmentMetrics(width: 31, ascent: 47.125, descent: 1)
                : AttachmentMetrics(width: 13.375, ascent: 2, descent: 39.25)
        }
        let data = try check(text)
        let defaultStop = advance(" ") * 8
        XCTAssertGreaterThan(defaultStop, 31)
        let first = try XCTUnwrap(layoutNextLine(data, start: .start, maxWidth: .infinity))
        XCTAssertEqual(first.end, cursor(5))
        XCTAssertEqual(first.width.bitPattern, CGFloat(defaultStop * 2 + 13.375).bitPattern)
        let explicit = try XCTUnwrap(
            layoutNextLine(data, start: .start, maxWidth: .infinity, tabStopAdvance: 31))
        XCTAssertEqual(explicit.width.bitPattern, CGFloat(106.375).bitPattern)
        let blank = try XCTUnwrap(layoutNextLine(data, start: first.end, maxWidth: 1))
        XCTAssertEqual(blank.end, cursor(6))
        XCTAssertEqual(blank.width.bitPattern, CGFloat.zero.bitPattern)

        func scaled(_ x: Float) -> Float { (x * 1.3) * 1.1 }
        XCTAssertNotEqual(scaled(31).bitPattern, (Float(31) * (Float(1.3) * 1.1)).bitPattern)
        for projectFirst in [false, true] {
            let zoom = text.scaled(by: 1.3)
            if projectFirst { _ = zoom.widths }
            let twice = try check(zoom.scaled(by: 1.1))
            XCTAssertEqual(twice.width(at: 0).bitPattern, scaled(31).bitPattern)
            let row = try XCTUnwrap(layoutNextLine(twice, start: .start, maxWidth: .infinity))
            let width = scaled(defaultStop) * 2 + scaled(13.375)
            XCTAssertEqual(row.width.bitPattern, CGFloat(width).bitPattern)
            let metrics = twice.lineMetrics(of: row)
            XCTAssertEqual(metrics.ascent.bitPattern, CGFloat(scaled(47.125)).bitPattern)
            XCTAssertEqual(metrics.descent.bitPattern, CGFloat(scaled(39.25)).bitPattern)
        }
    }

    func testSuppliedFitAndPaintAtExactBoundaryAndInsideAWord() throws {
        let tail = "e\u{301}👩🏽‍🚀z"
        let core = PreparedCore(
            widths: [10, 0, 24.75], lineEndFitAdvances: [10, 3.25, 24.75],
            lineEndPaintAdvances: [10, 8.5, 24.75], kinds: [.text, .softHyphen, .text],
            simpleLineWalkFastPath: false, breakableWidths: [nil, nil, [4, 12.25, 8.5]],
            discretionaryHyphenWidth: 2, tabStopAdvance: 32,
            chunks: [
                PreparedLineChunk(
                    startSegmentIndex: 0, endSegmentIndex: 3, consumedEndSegmentIndex: 3)
            ])
        let text = PreparedAttributedText(
            core: core, segments: ["A", "\u{AD}", tail], utf16Starts: [0, 1, 2],
            utf16Lengths: [1, 1, tail.utf16.count], ascents: [12.5, 6, 8.25],
            descents: [2, 3.75, 7.5], sourceLength: 2 + tail.utf16.count)
        XCTAssertFalse(text.usesCompactStorage)
        let data = try check(text)
        let equal = Float(13.25) - 0.005
        let below = try XCTUnwrap(
            layoutNextLine(data, start: .start, maxWidth: CGFloat(equal.nextDown)))
        XCTAssertEqual(below.end, cursor(1))
        XCTAssertEqual(below.bounds.refused.bitPattern, Float(13.25).bitPattern)
        XCTAssertFalse(below.holds(atMaxWidth: CGFloat(equal)))
        for room in [equal, equal.nextUp] {
            let line = try XCTUnwrap(layoutNextLine(data, start: .start, maxWidth: CGFloat(room)))
            XCTAssertEqual(line.end, cursor(2))
            XCTAssertEqual(line.width.bitPattern, CGFloat(10).bitPattern)
            XCTAssertEqual(line.bounds.fitted.bitPattern, Float(13.25).bitPattern)
            XCTAssertEqual(line.bounds.refused.bitPattern, Float(34.75).bitPattern)
            XCTAssertFalse(line.holds(atMaxWidth: CGFloat(equal.nextDown)))
            XCTAssertTrue(line.holds(atMaxWidth: CGFloat(equal)))
            let pair = data.lineMetrics(of: line)
            XCTAssertEqual(pair.ascent.bitPattern, CGFloat(12.5).bitPattern)
            XCTAssertEqual(pair.descent.bitPattern, CGFloat(3.75).bitPattern)
        }
        let painted = try XCTUnwrap(layoutNextLine(data, start: cursor(1), maxWidth: 9))
        XCTAssertEqual(painted.width.bitPattern, CGFloat(8.5).bitPattern)
        let part = try XCTUnwrap(layoutNextLine(data, start: cursor(2, 1), maxWidth: 12.25))
        XCTAssertEqual(part.end, cursor(2, 2))
        XCTAssertEqual(part.width.bitPattern, CGFloat(12.25).bitPattern)
        XCTAssertEqual(part.bounds.refused.bitPattern, Float(20.75).bitPattern)
        XCTAssertEqual(data.lineMetrics(of: part).ascent.bitPattern, CGFloat(8.25).bitPattern)
        try check(text.scaled(by: 1.3).scaled(by: 1.1))
    }

    func testSuppliedTextAndGlueFitsKeepNegativeAdvancesAndReach() throws {
        let core = PreparedCore(
            widths: [8, -3, 6, 2, 7, 9], lineEndFitAdvances: [8, 5, 9, 0, 8, 4],
            lineEndPaintAdvances: [8, -3, 6, 0, 7, 9],
            kinds: [.text, .text, .glue, .preservedSpace, .text, .text],
            simpleLineWalkFastPath: false, breakableWidths: Array(repeating: nil, count: 6),
            discretionaryHyphenWidth: 3, tabStopAdvance: 32,
            chunks: [
                PreparedLineChunk(
                    startSegmentIndex: 0, endSegmentIndex: 6, consumedEndSegmentIndex: 6)
            ])
        let text = PreparedAttributedText(
            core: core, segments: ["a", "b", "\u{A0}", " ", "c", "d"],
            utf16Starts: Array(0..<6), utf16Lengths: Array(repeating: 1, count: 6),
            ascents: [5, 9, 11, 3, 100, 8], descents: [1, 2, 4, 7, 8, 80], sourceLength: 6)
        let data = try check(text)
        let cases: [(CGFloat, Int, CGFloat, Float, Float, CGFloat, CGFloat)] = [
            (12, 1, 8, -.infinity, 13, 5, 1),
            (13, 2, 5, 13, 14, 9, 2),
            (14, 4, 13, 14, 24, 11, 7),
        ]
        for (room, end, width, fitted, refused, ascent, descent) in cases {
            let line = try XCTUnwrap(layoutNextLine(data, start: .start, maxWidth: room))
            XCTAssertEqual(line.start, .start)
            XCTAssertEqual(line.end, cursor(end))
            XCTAssertEqual(line.width.bitPattern, width.bitPattern)
            XCTAssertEqual(line.bounds.fitted.bitPattern, fitted.bitPattern)
            XCTAssertEqual(line.bounds.refused.bitPattern, refused.bitPattern)
            let pair = data.lineMetrics(of: line)
            XCTAssertEqual(pair.ascent.bitPattern, ascent.bitPattern)
            XCTAssertEqual(pair.descent.bitPattern, descent.bitPattern)
        }
        try check(text.scaled(by: 1.3).scaled(by: 1.1))
    }

    func testHangingBreakAddsTheScaledZeroWithItsSign() throws {
        let source = attributed("\u{FFFC}\u{200B}")
        let text = prepareAttributed(source) { _ in
            AttachmentMetrics(width: 0, ascent: 0, descent: 0)
        }
        let negative = text.scaled(by: -1)
        for value in [negative, negative.scaled(by: 1)] {
            let data = try check(value)
            let line = try XCTUnwrap(layoutNextLine(data, start: .start, maxWidth: 0))
            XCTAssertEqual(line.end, cursor(2))
            XCTAssertEqual(line.width.bitPattern, (-CGFloat.zero).bitPattern)
            XCTAssertEqual(line.bounds.fitted.bitPattern, (-Float.zero).bitPattern)
        }
    }

    func testRepeatedRowsAcrossTheByteBoundaryKeepTheirMetricSelectors() throws {
        let distinct = Int(UInt8.max) + 2
        let count = distinct * 4 + 1
        let source = attributed(String(repeating: "\u{FFFC}", count: count))
        let text = prepareAttributed(source) { i in
            let slot = i % distinct
            return AttachmentMetrics(
                width: CGFloat(Float(slot + 1).nextUp), ascent: CGFloat(slot % 5) + 17.5,
                descent: CGFloat(5 - slot % 5) + 0.125)
        }
        let data = try check(text)
        XCTAssertEqual(data.segmentCount, count)
        for i in [255, 256, 257, count - 2, count - 1] {
            let slot = i % distinct
            XCTAssertEqual(data.width(at: i).bitPattern, Float(slot + 1).nextUp.bitPattern)
            let ascent = Float(slot % 5) + 17.5
            XCTAssertEqual(data.metrics(at: i).ascent.bitPattern, ascent.bitPattern)
        }
    }

    func testFullPreparationReleasesItsSpellingAndKeepsDenseMeasurements() throws {
        let count = 300
        weak var input: NSAttributedString?
        weak var spelling: NSString?
        let (native, data) = try autoreleasepool {
            let source = attributed(String(repeating: "\u{FFFC}", count: count))
            input = source
            let text = prepareAttributed(source) { i in
                // A repeated pair before the 257th distinct one needs its own dense position.
                let pair = i == 1 ? 0 : i
                return AttachmentMetrics(
                    width: CGFloat(Float(i + 1).nextUp), ascent: CGFloat(pair) + 0.125,
                    descent: CGFloat(count - pair) + 0.25)
            }
            XCTAssertFalse(text.usesCompactStorage)
            spelling = text.spellingSnapshot
            XCTAssertNotNil(spelling)
            return try (check(text), check(text.scaled(by: 1.3).scaled(by: 1.1)))
        }
        XCTAssertNil(input)
        XCTAssertNil(spelling)
        XCTAssertEqual(native.metrics(at: 1).ascent.bitPattern, Float(0.125).bitPattern)
        XCTAssertEqual(data.segmentCount, count)
        XCTAssertGreaterThanOrEqual(
            data.estimatedStorageBytes,
            MemoryLayout<AttributedLineBreakData>.stride + count * 3 * MemoryLayout<Float>.stride)
        let line = try XCTUnwrap(layoutNextLine(data, start: .start, maxWidth: .infinity))
        XCTAssertEqual(line.end, cursor(count))
        let metrics = data.lineMetrics(of: line)
        let ascent = Float(299.125) * 1.3 * 1.1
        let descent = Float(300.25) * 1.3 * 1.1
        XCTAssertEqual(metrics.ascent.bitPattern, CGFloat(ascent).bitPattern)
        XCTAssertEqual(metrics.descent.bitPattern, CGFloat(descent).bitPattern)
    }

    // Every reader holds the same projection between two walks. Suspending releases the worker.
    private actor Readers {
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func meet(_ count: Int) async {
            await withCheckedContinuation { continuation in
                waiting.append(continuation)
                if waiting.count == count {
                    for reader in waiting { reader.resume() }
                    waiting.removeAll()
                }
            }
        }
    }

    func testConcurrentWalksOutliveCompactStorageAndItsWorker() async throws {
        let rooms: [CGFloat] = [47.875, 95.25, 210, 377.5, 610, 700.125, 760, .infinity]
        weak var input: NSMutableAttributedString?
        weak var spelling: NSString?
        weak var storage: CompactAttributedStorage?
        weak var worker: AttributedMeasurementMemo?
        let (data, expected): (AttributedLineBreakData, [[Line]]) = try autoreleasepool {
            let memo = AttributedMeasurementMemo(workerByteLimit: 256 << 20)
            worker = memo
            let sentence = "The next line in the window keeps the same words at each width. "
            let sample = attributed(String(repeating: sentence, count: 4))
            func prepare(_ source: NSAttributedString) -> PreparedAttributedText {
                prepareAttributed(
                    source, measurer: AttributedSegmentMeasurer(source: source, memo: memo))
            }
            // Repeated messages train the worker's shared palette before the distinct last input.
            for _ in 0..<16 { _ = prepare(sample) }
            let source = attributed(String(repeating: sentence + "Resize\t", count: 64))
            input = source
            let text = prepare(source).scaled(by: 0.9175)
            XCTAssertTrue(text.usesCompactStorage)
            XCTAssertNotNil(text.sharedPalette)
            if case .compact(let owner) = text.measuredCore.measurements {
                storage = owner.storage
            }
            spelling = text.spellingSnapshot
            XCTAssertNotNil(storage)
            XCTAssertNotNil(spelling)
            let before = text.estimatedStorageBytes
            let projected = text.lineBreakData()
            XCTAssertEqual(text.estimatedStorageBytes, before)
            let bytes = projected.estimatedStorageBytes
            XCTAssertGreaterThanOrEqual(
                bytes, MemoryLayout<AttributedLineBreakData>.stride + text.segmentCount)
            // A byte index and a small table must beat even one direct Float per segment.
            XCTAssertLessThan(bytes, text.segmentCount * MemoryLayout<Float>.stride)
            XCTAssertLessThan(bytes, before)
            let reference = try rooms.map { room in
                try XCTUnwrap(
                    Self.lines(
                        count: text.segmentCount,
                        next: { layoutNextLine(text, start: $0, maxWidth: room) },
                        metrics: text.lineMetrics))
            }
            return (projected, reference)
        }
        XCTAssertNil(input)
        XCTAssertNil(spelling)
        XCTAssertNil(storage)
        XCTAssertNil(worker)
        await checkReaders(data, rooms: rooms, expected: expected)
    }

    func testConcurrentReadersKeepAllFourPackedMetricSelectors() async throws {
        let source = attributed(String(repeating: "\u{FFFC}", count: 64))
        let text = prepareAttributed(source) { index in
            let slot = CGFloat(index % 4)
            return AttachmentMetrics(width: 8, ascent: 1 + slot, descent: 4 - slot)
        }.scaled(by: 1.125)
        XCTAssertEqual(text.segmentCount, 64)
        let rooms: [CGFloat] = [9, 18, 27, 36, 45, .infinity]
        let expected = try rooms.map { room in
            try XCTUnwrap(
                Self.lines(
                    count: text.segmentCount,
                    next: { layoutNextLine(text, start: $0, maxWidth: room) },
                    metrics: text.lineMetrics))
        }
        await checkReaders(text.lineBreakData(), rooms: rooms, expected: expected)
    }

    private func checkReaders(
        _ data: AttributedLineBreakData, rooms: [CGFloat], expected: [[Line]]
    ) async {
        let bytes = data.estimatedStorageBytes
        let readers = Readers()
        await withTaskGroup(of: (Int, [Line]?, [Line]?).self) { group in
            for index in rooms.indices {
                group.addTask {
                    func walk(_ width: CGFloat) -> [Line]? {
                        Self.lines(
                            count: data.segmentCount,
                            next: { layoutNextLine(data, start: $0, maxWidth: width) },
                            metrics: data.lineMetrics)
                    }
                    let first = walk(rooms[index])
                    await readers.meet(rooms.count)
                    return (index, first, walk(rooms[rooms.count - 1 - index]))
                }
            }
            var seen = Set<Int>()
            for await (index, first, second) in group {
                XCTAssertTrue(seen.insert(index).inserted)
                XCTAssertEqual(first, expected[index])
                XCTAssertEqual(second, expected[rooms.count - 1 - index])
            }
            XCTAssertEqual(seen, Set(rooms.indices))
        }
        XCTAssertEqual(data.estimatedStorageBytes, bytes)
    }
}
