import CoreGraphics
import CoreText
import Foundation
import XCTest

@testable import PretextKit

final class GraphemeStorageTests: XCTestCase {
    private typealias Row = BreakableWidths.Row

    private func shared(_ lhs: Row, _ rhs: Row) -> Bool {
        lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    private func bytes(_ row: Row) -> Int { 32 + row.capacity * MemoryLayout<Float>.stride }

    func testRowsShareOnlyEqualBitsAtBothDensitiesAndScales() throws {
        let bits: [[UInt32]] = [
            [0, 0x7FC0_1234, 0x3F80_0001], [0x8000_0000, 0x7FC0_1234, 0x3F80_0001],
            [0, 0x7FC0_1235, 0x3F80_0001], [0, 0x7FC0_1234], [0, 0x7FC0_1234, 0x3F80_0000],
        ]
        let slots = [0, 1, 2, 1, 3, 0, 4, 2]
        var pool = BreakableWidths.RowPool()
        var rows: [Int: Row] = [:]
        for (i, slot) in slots.enumerated() {
            rows[i] = pool.share(Row(bits[slot].map { Float(bitPattern: $0) }))
        }
        for count in [slots.count, 512] {
            let original = BreakableWidths(count: count, rows: rows)
            for factor: Float? in [nil, 1.3] {
                let widths = factor.map { original.scaled(by: $0) } ?? original
                var expected: Int
                switch widths {
                case .dense(let values):
                    XCTAssertEqual(count, slots.count)
                    expected = preparedBufferBytes(values)
                case .sparse(_, let values):
                    XCTAssertEqual(count, 512)
                    expected = 64 + values.capacity * MemoryLayout<(Int, Row)>.stride
                    XCTAssertNil(widths[count - 1])
                }
                var seen: [Int: Row] = [:]
                for (i, slot) in slots.enumerated() {
                    let row = try XCTUnwrap(widths[i])
                    let wanted = bits[slot].map { bit -> UInt32 in
                        guard let factor else { return bit }
                        return (Float(bitPattern: bit) * factor).bitPattern
                    }
                    XCTAssertEqual(row.map(\.bitPattern), wanted)
                    if let first = seen[slot] {
                        XCTAssertTrue(shared(row, first))
                    } else {
                        expected += bytes(row)
                        seen[slot] = row
                    }
                }
                XCTAssertEqual(widths.bufferBytes, expected)
            }
        }
    }

    func testEstimatesChargeEqualButIndependentAllocationsSeparately() {
        let first = Row(repeating: 4, count: 40)
        var other = first
        other.reserveCapacity(first.capacity + 1)
        XCTAssertFalse(shared(first, other))
        func estimates(_ second: Row) -> [Int] {
            let advances: [Float] = [160, 160]
            let core = PreparedCore(
                widths: advances, lineEndFitAdvances: advances, lineEndPaintAdvances: advances,
                kinds: [.text, .text], simpleLineWalkFastPath: true,
                breakableWidths: [first, second], discretionaryHyphenWidth: 0,
                tabStopAdvance: 32, chunks: [])
            let extras = CompactAttributedExtras(
                vertical: nil, chunks: nil, lineEnds: nil,
                breakableWidths: core.breakableWidths, graphemeEnds: [:])
            let word = String(repeating: "a", count: 40)
            let text = PreparedAttributedText(
                core: core, segments: [word, word], utf16Starts: [0, 40], utf16Lengths: [40, 40],
                ascents: [10, 10], descents: [3, 3], sourceLength: 80)
            return [
                core.measurementBytes, extras.bytes, extras.materializedBytes,
                text.estimatedStorageBytes, text.lineBreakData().estimatedStorageBytes,
            ]
        }
        for (distinct, reused) in zip(estimates(other), estimates(first)) {
            XCTAssertEqual(distinct - reused, bytes(other))
        }
    }

    func testNumericRowsSurviveSourceReleaseAndResumeAtTheOriginalGrapheme() throws {
        weak var input: NSAttributedString?
        weak var spelling: NSString?
        let start = LayoutCursor(segmentIndex: 6, graphemeIndex: 2)
        let (data, width, refused) = try autoreleasepool {
            let word = String(repeating: "e\u{301}w", count: 18)
            let step = word.utf16.count + 1
            let key = NSAttributedString.Key(kCTFontAttributeName as String)
            let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
            let large = CTFontCreateWithName("Helvetica" as CFString, 31, nil)
            let source = NSMutableAttributedString(
                string: Array(repeating: word, count: 4).joined(separator: " "),
                attributes: [key: font])
            for i in [1, 2] {
                let range = NSRange(location: i * step + 2, length: 1)
                source.addAttribute(key, value: large, range: range)
            }
            input = source
            var calls = 0
            let measurer = AttributedSegmentMeasurer(
                source: source, memo: .init(byteLimit: 0),
                makeLine: {
                    calls += 1
                    return CTLineCreateWithAttributedString($0)
                })
            let text = prepareAttributed(source, measurer: measurer)
            spelling = text.spellingSnapshot
            XCTAssertNotNil(spelling)
            XCTAssertEqual(calls, 2 + 7 + 4 * word.count)
            let zoom = text.scaled(by: 1.3).scaled(by: 1.1)
            let native = text.measuredCore.breakableWidths
            let scaled = zoom.core.breakableWidths
            for rows in [native, scaled] {
                XCTAssertEqual(rows.count, 7)
                let regular = try XCTUnwrap(rows[0])
                let mixed = try XCTUnwrap(rows[2])
                XCTAssertTrue(shared(regular, try XCTUnwrap(rows[6])))
                XCTAssertTrue(shared(mixed, try XCTUnwrap(rows[4])))
                XCTAssertNotEqual(regular[1].bitPattern, mixed[1].bitPattern)
            }
            let original = try XCTUnwrap(native[6])
            let expected = original.map { ($0 * Float(1.3)) * Float(1.1) }
            XCTAssertEqual(scaled[6]?.map(\.bitPattern), expected.map(\.bitPattern))
            let bytes = zoom.estimatedStorageBytes
            let data = zoom.lineBreakData()
            XCTAssertEqual(zoom.estimatedStorageBytes, bytes)
            let line = try XCTUnwrap(layoutNextLine(data, start: start, maxWidth: 1))
            XCTAssertEqual(zoom.utf16Range(of: line), NSRange(location: 3 * step + 3, length: 2))
            return (data, expected[2], expected[2] + expected[3])
        }
        XCTAssertNil(input)
        XCTAssertNil(spelling)
        let part = try XCTUnwrap(layoutNextLine(data, start: start, maxWidth: 1))
        XCTAssertEqual(part.end, LayoutCursor(segmentIndex: 6, graphemeIndex: 3))
        XCTAssertEqual(part.width.bitPattern, CGFloat(width).bitPattern)
        XCTAssertEqual(part.bounds.refused.bitPattern, refused.bitPattern)
    }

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

    func testConcurrentPreparationsKeepSeparatePools() async throws {
        let readers = Readers()
        let count = 4
        let word = String(repeating: "wg", count: 20)
        let results = await withTaskGroup(of: (BreakableWidths, AttributedLineBreakData).self) {
            group in
            for _ in 0..<count {
                group.addTask {
                    let key = NSAttributedString.Key(kCTFontAttributeName as String)
                    let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
                    let source = NSAttributedString(
                        string: "\(word) \(word)", attributes: [key: font])
                    let text = prepareAttributed(source)
                    await readers.meet(count)
                    return (text.measuredCore.breakableWidths, text.lineBreakData())
                }
            }
            var results: [(BreakableWidths, AttributedLineBreakData)] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(results.count, count)
        var previous: [Row] = []
        for (rows, data) in results {
            let row = try XCTUnwrap(rows[0])
            XCTAssertTrue(shared(row, try XCTUnwrap(rows[2])))
            for other in previous {
                XCTAssertFalse(shared(row, other))
                XCTAssertEqual(row.map(\.bitPattern), other.map(\.bitPattern))
            }
            previous.append(row)
            let line = try XCTUnwrap(layoutNextLine(data, start: .start, maxWidth: 1))
            XCTAssertEqual(line.width.bitPattern, CGFloat(row[0]).bitPattern)
        }
    }
}
