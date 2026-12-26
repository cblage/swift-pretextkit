import CoreGraphics
import CoreText
import Foundation
import PretextKit
import XCTest

final class CompactAttributedTextTests: XCTestCase {
    private typealias Metrics = (width: Float, ascent: Float, descent: Float)

    private func attributed(_ string: String, size: CGFloat = 18) -> NSAttributedString {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        return NSAttributedString(
            string: string, attributes: [NSAttributedString.Key("NSFont"): font])
    }

    private func measure(_ source: NSAttributedString) -> Metrics {
        let line = CTLineCreateWithAttributedString(source as CFAttributedString)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        return (Float(width), Float(ascent), Float(descent))
    }

    private func cursor(_ segment: Int, _ grapheme: Int = 0) -> LayoutCursor {
        LayoutCursor(segmentIndex: segment, graphemeIndex: grapheme)
    }

    func testOriginalCodeUnitsAndWhitespaceSurviveLateArrayAccess() throws {
        // CR and LF are separate segments even though they form one Swift Character together.
        let pieces = [
            "é", " ", "e\u{301}", "\t", "\t", "\r", "\n", "\u{A0}", "\n", "a\u{A0}b",
            " ", "\u{2003}", "\u{200B}", "\u{2060}", "\n", "a\u{301}\u{327}", " ",
            "a\u{327}\u{301}", "\n", "🦊", "\u{FFFC}", "\u{FFFC}", "漢", "字",
        ]
        let kinds: [SegmentBreakKind] = [
            .text, .preservedSpace, .text, .tab, .tab, .hardBreak, .hardBreak, .glue,
            .hardBreak, .text, .preservedSpace, .text, .zeroWidthBreak, .glue, .hardBreak,
            .text, .preservedSpace, .text, .hardBreak, .text, .text, .text, .text, .text,
        ]
        let source = NSMutableAttributedString(attributedString: attributed(pieces.joined()))
        var calls: [Int] = []
        let original = prepareAttributed(source) { offset in
            calls.append(offset)
            return offset == 28 ? AttachmentMetrics(width: 37.5, ascent: 28, descent: 7.5) : nil
        }
        source.mutableString.setString("replacement")
        for scale: Float in [1, 2] {
            let text = scale == 1 ? original : original.scaled(by: CGFloat(scale))
            XCTAssertEqual(text.segmentCount, pieces.count)
            guard text.segmentCount == pieces.count else { return }
            var starts: [Int] = []
            var offset = 0
            for (index, piece) in pieces.enumerated() {
                starts.append(offset)
                XCTAssertEqual(text.isWhitespace(at: index), piece.allSatisfy(\.isWhitespace))
                XCTAssertEqual(text.utf16Offset(of: cursor(index)), offset)
                for unit in 0..<piece.utf16.count {
                    let next = unit == 0 ? index : index + 1
                    XCTAssertEqual(text.cursor(atUTF16: offset + unit), cursor(next))
                }
                offset += piece.utf16.count
            }
            XCTAssertEqual(text.sourceLength, offset)
            XCTAssertEqual(text.cursor(atUTF16: offset), cursor(pieces.count))
            XCTAssertEqual(text.utf16Offset(of: cursor(pieces.count + 1)), offset)
            let tabs = try XCTUnwrap(
                layoutNextLine(text, start: cursor(3), maxWidth: .infinity, tabStopAdvance: 32))
            XCTAssertEqual(tabs.width, 64)
            XCTAssertEqual(text.utf16Range(of: tabs), NSRange(location: 4, length: 3))
            let empty = try XCTUnwrap(layoutNextLine(text, start: tabs.end, maxWidth: .infinity))
            XCTAssertEqual(text.utf16Range(of: empty), NSRange(location: 7, length: 1))
            XCTAssertEqual(empty.width, 0)
            XCTAssertEqual(text.kinds, kinds)
            XCTAssertEqual(text.utf16Starts, starts)
            XCTAssertEqual(text.utf16Lengths, pieces.map { $0.utf16.count })
            XCTAssertEqual(text.segments.map { Array($0.utf16) }, pieces.map { Array($0.utf16) })
            let fallback = measure(attributed("\u{FFFC}"))
            XCTAssertEqual(Array(text.widths[20...21]), [37.5 * scale, fallback.width * scale])
            XCTAssertEqual(text.metrics(at: 20).ascent, 28 * scale)
            XCTAssertEqual(text.metrics(at: 21).descent, fallback.descent * scale)
        }
        XCTAssertEqual(calls, [28, 29])
    }

    func testUTF16EndsAcrossTheUInt16BoundaryAndPerFontHyphens() throws {
        let key = NSAttributedString.Key("NSFont")
        let alternate = CTFontCreateWithName("Menlo" as CFString, 20, nil)
        let hyphens = [
            measure(attributed("-")).width,
            measure(NSAttributedString(string: "-", attributes: [key: alternate])).width,
        ]
        XCTAssertNotEqual(hyphens[0], hyphens[1])
        let tail = ["🦊", "\u{AD}", "wide", "\u{AD}", String(repeating: "m", count: 8) + "e\u{301}"]
        for end in [65_535, 65_536] {
            // A single space run leaves only the short final word to measure per grapheme.
            let start = end - tail.joined().utf16.count
            let pieces = [String(repeating: " ", count: start)] + tail
            let spelling = pieces.joined()
            let source = NSMutableAttributedString(attributedString: attributed(spelling))
            source.addAttribute(
                key, value: alternate, range: NSRange(location: start + 7, length: 1))
            let text = prepareAttributed(source)
            source.mutableString.setString("replacement")
            XCTAssertEqual(text.sourceLength, end)
            XCTAssertEqual(text.segmentCount, pieces.count)
            guard text.segmentCount == pieces.count else { return }
            let starts = [0, start, start + 2, start + 3, start + 7, start + 8]
            for (index, offset) in (starts + [end]).enumerated() {
                XCTAssertEqual(text.utf16Offset(of: cursor(index)), offset)
                XCTAssertEqual(text.cursor(atUTF16: offset), cursor(index))
            }
            XCTAssertEqual(text.utf16Offset(of: cursor(1, 1)), start + 2)
            XCTAssertEqual(text.cursor(atUTF16: start + 1), cursor(2))
            XCTAssertEqual(text.cursor(atUTF16: end - 1), cursor(6))
            let last = try XCTUnwrap(layoutNextLine(text, start: cursor(5, 8), maxWidth: .infinity))
            XCTAssertEqual(last.start, cursor(5, 8))
            XCTAssertEqual(last.end, cursor(6))
            XCTAssertEqual(text.utf16Range(of: last), NSRange(location: end - 2, length: 2))
            XCTAssertEqual(last.width, CGFloat(measure(attributed("e\u{301}")).width))
            XCTAssertEqual(text.utf16Starts, starts)
            XCTAssertEqual(text.utf16Lengths, pieces.map { $0.utf16.count })
            var copy = text.segments
            XCTAssertEqual(copy.removeLast(), pieces[5])
            XCTAssertTrue(text.segments.joined().utf16.elementsEqual(spelling.utf16))

            let widths = pieces.map { $0 == "\u{AD}" ? 0 : measure(attributed($0)).width }
            XCTAssertEqual(pieces.indices.map { text.width(at: $0) }, widths)
            XCTAssertEqual(text.widths, widths)
            for (index, hyphen) in zip([2, 4], hyphens) {
                let fit = widths[index - 1] + hyphen
                let line = try XCTUnwrap(
                    layoutNextLine(text, start: cursor(index - 1), maxWidth: CGFloat(fit)))
                XCTAssertEqual(line.end, cursor(index + 1))
                XCTAssertEqual(line.bounds.fitted, fit)
                XCTAssertEqual(line.width, CGFloat(widths[index - 1]))
                let painted = try XCTUnwrap(
                    layoutNextLine(text, start: cursor(index), maxWidth: CGFloat(hyphen)))
                XCTAssertEqual(painted.end, cursor(index + 1))
                XCTAssertEqual(painted.width, CGFloat(hyphen))
            }
        }
    }

    func testUniformAndAlternatingFontMetricsAtEachScale() throws {
        for alternating in [false, true] {
            let source = NSMutableAttributedString(string: "")
            let word = attributed("M", size: 12)
            let space = attributed(" ", size: alternating ? 29 : 12)
            let expected = (0..<65).map { index -> Metrics in
                let piece = index.isMultiple(of: 2) ? word : space
                source.append(piece)
                return measure(piece)
            }
            let original = prepareAttributed(source)
            for scale: Float in [1, 0.75, 1.3, 2] {
                let text = scale == 1 ? original : original.scaled(by: CGFloat(scale))
                XCTAssertEqual(text.segmentCount, expected.count)
                guard text.segmentCount == expected.count else { return }
                let widthBits = expected.map { ($0.width * scale).bitPattern }
                let ascents = expected.map { $0.ascent * scale }
                let descents = expected.map { $0.descent * scale }
                for index in expected.indices.reversed() {
                    XCTAssertEqual(text.width(at: index).bitPattern, widthBits[index])
                    let metrics = text.metrics(at: index)
                    XCTAssertEqual(metrics.ascent.bitPattern, ascents[index].bitPattern)
                    XCTAssertEqual(metrics.descent.bitPattern, descents[index].bitPattern)
                }
                for start in [0, 63, 64] {
                    let line = try XCTUnwrap(
                        layoutNextLine(text, start: cursor(start), maxWidth: .infinity))
                    let metrics = text.lineMetrics(of: line)
                    XCTAssertEqual(Float(metrics.ascent), ascents[start...].max())
                    XCTAssertEqual(Float(metrics.descent), descents[start...].max())
                }
                XCTAssertEqual(text.ascents.map(\.bitPattern), ascents.map(\.bitPattern))
                XCTAssertEqual(text.descents.map(\.bitPattern), descents.map(\.bitPattern))
                XCTAssertEqual(text.widths.map(\.bitPattern), widthBits)
            }
        }
    }

    func testSuccessiveScalesRoundEachProductWithAndWithoutPriorWidthAccess() throws {
        let original = prepareAttributed(attributed("e\u{301}\u{FFFC}")) { _ in
            AttachmentMetrics(width: 31, ascent: 21, descent: 7.5)
        }
        let base: [Metrics] = [measure(attributed("e\u{301}")), (31, 21, 7.5)]
        let first: Float = 1.3
        let second: Float = 1.1
        func scaledBits(_ value: Float) -> UInt32 {
            ((value * first) * second).bitPattern
        }
        let firstWidths = base.map { ($0.width * first).bitPattern }
        let widths = base.map { scaledBits($0.width) }
        let ascents = base.map { scaledBits($0.ascent) }
        let descents = base.map { scaledBits($0.descent) }
        XCTAssertNotEqual(widths[1], (base[1].width * (first * second)).bitPattern)

        for readWidthsFirst in [false, true] {
            let intermediate = original.scaled(by: CGFloat(first))
            if readWidthsFirst {
                XCTAssertEqual(intermediate.widths.map(\.bitPattern), firstWidths)
            }
            let text = intermediate.scaled(by: CGFloat(second))
            XCTAssertEqual(intermediate.widths.map(\.bitPattern), firstWidths)
            XCTAssertEqual(text.segmentCount, base.count)
            guard text.segmentCount == base.count else { return }
            for index in base.indices {
                XCTAssertEqual(text.width(at: index).bitPattern, widths[index])
                let metrics = text.metrics(at: index)
                XCTAssertEqual(metrics.ascent.bitPattern, ascents[index])
                XCTAssertEqual(metrics.descent.bitPattern, descents[index])
            }
            XCTAssertEqual(text.widths.map(\.bitPattern), widths)
            XCTAssertEqual(text.ascents.map(\.bitPattern), ascents)
            XCTAssertEqual(text.descents.map(\.bitPattern), descents)
            for snapshot in [original, intermediate, text] {
                XCTAssertEqual(snapshot.utf16Starts, [0, 2])
                XCTAssertEqual(snapshot.utf16Lengths, [2, 1])
                let line = try XCTUnwrap(
                    layoutNextLine(snapshot, start: cursor(1), maxWidth: .infinity))
                XCTAssertEqual(snapshot.utf16Range(of: line), NSRange(location: 2, length: 1))
            }
        }
    }

    func testDistinctAttachmentsPreserveBothMetricExtremesAcrossAByteBoundary() throws {
        let count = 300
        let source = attributed(String(repeating: "\u{FFFC}", count: count))
        let original = prepareAttributed(source) { index in
            AttachmentMetrics(
                width: 8, ascent: CGFloat(index + 1), descent: CGFloat(count - index))
        }
        let text = original.scaled(by: 1.5)
        XCTAssertEqual(text.segmentCount, count)
        guard text.segmentCount == count else { return }
        let line = try XCTUnwrap(layoutNextLine(text, start: cursor(255), maxWidth: 24))
        XCTAssertEqual(line.end, cursor(257))
        XCTAssertEqual(text.utf16Range(of: line), NSRange(location: 255, length: 2))
        XCTAssertEqual(text.lineMetrics(of: line).ascent, 257 * 1.5)
        XCTAssertEqual(text.lineMetrics(of: line).descent, 45 * 1.5)
        XCTAssertEqual(text.metrics(at: 256).ascent, 257 * 1.5)
        XCTAssertEqual(text.ascents, (1...count).map { Float($0) * 1.5 })
        XCTAssertEqual(text.descents, (1...count).reversed().map { Float($0) * 1.5 })
    }

    func testSoftHyphenFitUsesTheHyphenAdvance() throws {
        let original = prepareAttributed(attributed("hy\u{AD}phen"))
        let prefix = measure(attributed("hy")).width
        let hyphen = measure(attributed("-")).width
        let suffix = measure(attributed("phen")).width
        for scale: Float in [1, 1.3] {
            let text = original.scaled(by: CGFloat(scale))
            let fit = prefix * scale + hyphen * scale
            let line = try XCTUnwrap(layoutNextLine(text, start: .start, maxWidth: CGFloat(fit)))
            XCTAssertEqual(text.kinds, [.text, .softHyphen, .text])
            XCTAssertEqual(text.widths, [prefix * scale, 0, suffix * scale])
            XCTAssertEqual(line.end, cursor(2))
            XCTAssertEqual(line.width, CGFloat(prefix * scale))
            XCTAssertEqual(line.bounds.fitted, fit)
            XCTAssertEqual(line.bounds.refused, prefix * scale + suffix * scale)
            XCTAssertEqual(text.utf16Range(of: line), NSRange(location: 0, length: 3))
        }
    }

    func testOverlongWordResumesAtEachGraphemeInTheOriginalSource() throws {
        let word = String(repeating: "e\u{301}wé", count: 12)
        let original = prepareAttributed(attributed("x\n" + word))
        let wordMetrics = measure(attributed(word))
        let widths = word.map { measure(attributed(String($0))).width }
        for scale: Float in [1, 0.75, 1.3] {
            let text = original.scaled(by: CGFloat(scale))
            var start = cursor(2)
            var offset = 2
            for (index, character) in word.enumerated() {
                let line = try XCTUnwrap(layoutNextLine(text, start: start, maxWidth: 1))
                let length = String(character).utf16.count
                XCTAssertEqual(line.start, cursor(2, index))
                let end = index + 1 == widths.count ? cursor(3) : cursor(2, index + 1)
                XCTAssertEqual(line.end, end)
                XCTAssertEqual(line.width, CGFloat(widths[index] * scale))
                XCTAssertEqual(text.utf16Range(of: line), NSRange(location: offset, length: length))
                let metrics = text.lineMetrics(of: line)
                XCTAssertEqual(metrics.ascent, CGFloat(wordMetrics.ascent * scale))
                XCTAssertEqual(metrics.descent, CGFloat(wordMetrics.descent * scale))
                start = line.end
                offset += length
            }
            XCTAssertEqual(text.sourceLength, offset)
            XCTAssertNil(layoutNextLine(text, start: start, maxWidth: 1))
        }
    }

    func testStorageScalesWithCJKSegmentsAndOverflowWidths() throws {
        let empty = prepareAttributed(attributed(""))
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.segments, [])
        XCTAssertEqual(empty.cursor(atUTF16: 0), .start)
        XCTAssertNil(layoutNextLine(empty, start: .start, maxWidth: 10))

        let pattern = "漢字𠀀"
        let count = 512
        let text = prepareAttributed(attributed(String(repeating: pattern, count: count)))
        let bytes = text.estimatedStorageBytes
        XCTAssertGreaterThan(bytes, prepareAttributed(attributed(pattern)).estimatedStorageBytes)
        XCTAssertEqual(text.segmentCount, count * 3)
        XCTAssertEqual(text.sourceLength, count * 4)
        let line = try XCTUnwrap(layoutNextLine(text, start: .start, maxWidth: .infinity))
        XCTAssertEqual(text.utf16Range(of: line), NSRange(location: 0, length: count * 4))
        XCTAssertFalse(text.isWhitespace(at: 0))
        XCTAssertEqual(text.estimatedStorageBytes, bytes)

        let starts = (0..<count).flatMap { index -> [Int] in
            let start = 4 * index
            return [start, start + 1, start + 2]
        }
        let pieces = Array(repeating: ["漢", "字", "𠀀"], count: count).flatMap { $0 }
        XCTAssertEqual(text.utf16Starts, starts)
        XCTAssertEqual(text.utf16Lengths, Array(repeating: [1, 1, 2], count: count).flatMap { $0 })
        XCTAssertEqual(text.segments, pieces)
        let projected = text.estimatedStorageBytes
        let stride = MemoryLayout<String>.stride + 2 * MemoryLayout<Int>.stride
        XCTAssertGreaterThanOrEqual(projected - bytes, pieces.count * stride)
        XCTAssertEqual(text.segments, pieces)
        XCTAssertEqual(text.utf16Starts, starts)
        XCTAssertEqual(text.utf16Lengths.last, 2)
        XCTAssertEqual(text.estimatedStorageBytes, projected)

        let word = String(repeating: "ab", count: count)
        let source = NSMutableAttributedString(attributedString: attributed(word))
        let external = String(repeating: "x", count: 64 * word.utf8.count)
        source.addAttribute(
            NSAttributedString.Key("fixture"), value: external,
            range: NSRange(location: 0, length: source.length))
        let long = prepareAttributed(source)
        XCTAssertEqual(long.segmentCount, 1)
        XCTAssertGreaterThanOrEqual(
            long.estimatedStorageBytes, word.utf8.count + word.count * MemoryLayout<Float>.stride)
        XCTAssertLessThan(long.estimatedStorageBytes, external.utf8.count)
    }

    func testConcurrentFirstReadsAndIndependentPreparations() async {
        let pieces = ["e\u{301}", "\t", "é", "\u{FFFC}"]
        let source = NSMutableAttributedString(attributedString: attributed(pieces.joined()))
        let shared = prepareAttributed(source) { _ in
            AttachmentMetrics(width: 37, ascent: 25, descent: 9)
        }
        source.mutableString.setString("")
        let measured = ["e\u{301}", " ", "é"].map { measure(attributed($0)) }
        let readers = 4
        let entered = DispatchGroup()
        for _ in 0..<readers { entered.enter() }
        typealias Read = (
            id: Int, calls: [Int], own: PreparedAttributedText, units: [[UInt16]],
            starts: [Int], lengths: [Int], ascents: [Float], descents: [Float],
            indexedWidths: [Float], whitespace: [Bool]
        )
        await withTaskGroup(of: Read.self) { group in
            for id in 1...readers {
                group.addTask {
                    await withCheckedContinuation { result in
                        // Only these private threads wait inside the simultaneous prepares.
                        Thread.detachNewThread {
                            var calls: [Int] = []
                            let input = NSAttributedString(string: "\u{FFFC}\u{FFFC}")
                            let own = prepareAttributed(input) { offset in
                                if calls.isEmpty {
                                    entered.leave()
                                    entered.wait()
                                }
                                calls.append(offset)
                                return AttachmentMetrics(
                                    width: CGFloat(id), ascent: offset == 0 ? 20 : 10,
                                    descent: offset == 0 ? 2 : 8)
                            }
                            if calls.isEmpty { entered.leave() }
                            let widths = (0..<shared.segmentCount).map { shared.width(at: $0) }
                            let flags = (0..<shared.segmentCount).map {
                                shared.isWhitespace(at: $0)
                            }
                            result.resume(
                                returning: (
                                    id, calls, own, shared.segments.map { Array($0.utf16) },
                                    shared.utf16Starts, shared.utf16Lengths, shared.ascents,
                                    shared.descents, widths, flags
                                ))
                        }
                    }
                }
            }
            var seen: Set<Int> = []
            for await read in group {
                seen.insert(read.id)
                XCTAssertEqual(read.calls, [0, 1])
                XCTAssertEqual(read.indexedWidths, [measured[0].width, 0, measured[2].width, 37])
                XCTAssertEqual(read.own.widths, [Float(read.id), Float(read.id)])
                if let line = layoutNextLine(read.own, start: .start, maxWidth: .infinity) {
                    XCTAssertEqual(read.own.lineMetrics(of: line).ascent, 20)
                    XCTAssertEqual(read.own.lineMetrics(of: line).descent, 8)
                } else {
                    XCTFail("Missing attachment line")
                }
                XCTAssertEqual(read.units, pieces.map { Array($0.utf16) })
                XCTAssertEqual(read.starts, [0, 2, 3, 4])
                XCTAssertEqual(read.lengths, [2, 1, 1, 1])
                XCTAssertEqual(read.ascents, measured.map { $0.ascent } + [25])
                XCTAssertEqual(read.descents, measured.map { $0.descent } + [9])
                XCTAssertEqual(read.whitespace, [false, true, false, false])
            }
            XCTAssertEqual(seen, Set(1...readers))
        }
    }
}
