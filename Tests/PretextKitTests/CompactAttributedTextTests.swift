import CoreGraphics
import CoreText
import Foundation
import XCTest

@testable import PretextKit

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
            let bytes = text.estimatedStorageBytes
            XCTAssertEqual(text.segmentCount, pieces.count)
            guard text.segmentCount == pieces.count else { return }
            var starts: [Int] = []
            var offset = 0
            for (index, piece) in pieces.enumerated() {
                starts.append(offset)
                XCTAssertEqual(text.kind(at: index), kinds[index])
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
            XCTAssertEqual(text.estimatedStorageBytes, bytes)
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
            let bytes = text.estimatedStorageBytes
            let fit = prefix * scale + hyphen * scale
            let line = try XCTUnwrap(layoutNextLine(text, start: .start, maxWidth: CGFloat(fit)))
            guard text.segmentCount == 3 else { return XCTFail("Expected three hyphenated pieces") }
            XCTAssertEqual(text.kind(at: 1), .softHyphen)
            XCTAssertEqual(text.estimatedStorageBytes, bytes)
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
            let bytes = text.estimatedStorageBytes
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
            XCTAssertEqual(text.estimatedStorageBytes, bytes)
        }
    }

    func testMixedMeasurementsStayExactThroughReflowAndLazyProjection() throws {
        let object = attributed("\u{FFFC}")
        // Spaces keep the decomposed letter in its own word between the attachment runs.
        let separator = attributed(" ", size: 12.25)
        var runs = [
            15: attributed("𠀀", size: 23.5),
            30: separator, 31: attributed("e\u{301}", size: 12.25), 32: separator,
            127: attributed("🦊", size: 21), 255: attributed("é", size: 16.75),
        ]
        let unusual: [Int: Float] = [
            0: -Float.zero, 1: Float.zero, 16: Float(12.5).nextDown, 17: Float(12.5).nextUp,
            63: Float(65_536).nextUp, 128: Float(0.125).nextDown, 256: Float(1) / 3,
        ]
        typealias Piece = (start: Int, spelling: String, kind: SegmentBreakKind, metrics: Metrics)
        // Repeat one width, cycle through more than 256 widths, then use a gap larger than UInt16.
        for (count, period, gap) in [(300, 1, 257), (1024, 263, 257), (300, 300, 65_537)] {
            runs[64] = attributed(String(repeating: " ", count: gap), size: 14.5)
            let source = NSMutableAttributedString(string: "")
            var attachments: [Int: AttachmentMetrics] = [:]
            var expected: [Piece] = []
            for index in 0..<count {
                let offset = source.length
                if let run = runs[index] {
                    let kind: SegmentBreakKind =
                        [30, 32, 64].contains(index) ? .preservedSpace : .text
                    expected.append((offset, run.string, kind, measure(run)))
                    source.append(run)
                } else {
                    let width = unusual[index] ?? Float(index % period + 1).nextUp
                    let metrics: Metrics = (width, Float(19).nextDown, Float(3).nextUp)
                    attachments[offset] = AttachmentMetrics(
                        width: CGFloat(width), ascent: CGFloat(metrics.ascent),
                        descent: CGFloat(metrics.descent))
                    expected.append((offset, object.string, .text, metrics))
                    source.append(object)
                }
            }
            let original = prepareAttributed(source) { attachments[$0] }
            for scale: Float in [1, 1.3] {
                let text = scale == 1 ? original : original.scaled(by: CGFloat(scale))
                let bytes = text.estimatedStorageBytes
                XCTAssertEqual(text.segmentCount, expected.count, "period \(period), gap \(gap)")
                guard text.segmentCount == expected.count else { return }
                let widths = expected.map { ($0.metrics.width * scale).bitPattern }
                let ascents = expected.map { ($0.metrics.ascent * scale).bitPattern }
                let descents = expected.map { ($0.metrics.descent * scale).bitPattern }
                for index in expected.indices.reversed() {
                    let piece = expected[index]
                    XCTAssertEqual(text.kind(at: index), piece.kind)
                    XCTAssertEqual(text.isWhitespace(at: index), piece.kind == .preservedSpace)
                    XCTAssertEqual(text.width(at: index).bitPattern, widths[index])
                    let pair = text.metrics(at: index)
                    XCTAssertEqual(pair.ascent.bitPattern, ascents[index])
                    XCTAssertEqual(pair.descent.bitPattern, descents[index])
                    XCTAssertEqual(text.utf16Offset(of: cursor(index)), piece.start)
                    XCTAssertEqual(text.cursor(atUTF16: piece.start), cursor(index))
                }
                let full = try XCTUnwrap(layoutNextLine(text, start: .start, maxWidth: .infinity))
                let sum = expected.reduce(Float.zero) { $0 + $1.metrics.width * scale }
                XCTAssertEqual(full.width, CGFloat(sum))
                XCTAssertEqual(full.end, cursor(expected.count))
                let metrics = text.lineMetrics(of: full)
                XCTAssertEqual(
                    Float(metrics.ascent), expected.map { $0.metrics.ascent * scale }.max())
                XCTAssertEqual(
                    Float(metrics.descent), expected.map { $0.metrics.descent * scale }.max())
                let large = try XCTUnwrap(layoutNextLine(text, start: cursor(63), maxWidth: 1))
                XCTAssertEqual(large.end, cursor(64))
                XCTAssertEqual(Float(large.width).bitPattern, widths[63])
                XCTAssertEqual(large.bounds.refused.bitPattern, widths[63])
                let range = NSRange(location: expected[63].start, length: 1)
                XCTAssertEqual(text.utf16Range(of: large), range)
                XCTAssertEqual(text.estimatedStorageBytes, bytes)
                XCTAssertEqual(text.kinds, expected.map { $0.kind })
                XCTAssertEqual(text.widths.map(\.bitPattern), widths)
                XCTAssertEqual(text.ascents.map(\.bitPattern), ascents)
                XCTAssertEqual(text.descents.map(\.bitPattern), descents)
                XCTAssertEqual(text.utf16Starts, expected.map { $0.start })
                XCTAssertEqual(text.utf16Lengths, expected.map { $0.spelling.utf16.count })
                let projected = text.estimatedStorageBytes
                let stride = 2 * MemoryLayout<Int>.stride + 2 * MemoryLayout<Float>.stride
                XCTAssertGreaterThanOrEqual(projected - bytes, expected.count * stride)
                XCTAssertEqual(text.kinds, expected.map { $0.kind })
                XCTAssertEqual(text.widths.map(\.bitPattern), widths)
                XCTAssertEqual(text.estimatedStorageBytes, projected)
            }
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

    func testConcurrentResizeKeepsExactLinesAndResidentStorage() async {
        let row = "\u{FFFC} \u{FFFC}\t\u{FFFC}\n"
        let rowCount = 64
        let source = attributed(String(repeating: row, count: rowCount))
        let widths = [Float(235.25).nextUp, Float(225.625).nextUp, Float(71.1).nextDown]
        let original = prepareAttributed(source) { offset in
            let width = widths[(offset % 6) / 2]
            return AttachmentMetrics(width: CGFloat(width), ascent: 35, descent: 12)
        }
        let scale: Float = 1.3
        let text = original.scaled(by: CGFloat(scale))
        let bytes = text.estimatedStorageBytes
        XCTAssertEqual(text.segmentCount, source.length)
        guard text.segmentCount == source.length else { return }
        let stop: Float = 640
        let a = widths[0] * scale
        let b = widths[1] * scale
        let c = widths[2] * scale
        let space = measure(attributed(" ")).width * scale
        let prefix = a + space
        let pair = prefix + b
        let full = stop + c
        // The space and tab fit with zero advance but paint through the space and tab stop.
        typealias Line = (end: Int, paint: Float, fitted: Float, refused: Float)
        let tail: Line = (6, c, -.infinity, .infinity)
        let narrow: [Line] = [(2, prefix, a, pair), (4, stop, b, full), tail]
        let middle: [Line] = [(4, stop, pair, full), tail]
        let wide: [Line] = [(6, full, full, .infinity)]
        // Adjacent Float widths straddle each fit after the walk's 0.005 point allowance.
        let lower = pair - 0.005
        let upper = full - 0.005
        let steps: [Float] = [
            760, 610, lower.nextDown, lower, lower.nextUp, upper.nextDown, upper, upper.nextUp,
        ]
        let sweep = stride(from: 560, through: 780, by: 5).map { Float($0) }
        let forward = steps + sweep
        let rooms = forward + forward.reversed()
        let rows = [0, 5, 21, rowCount - 1]
        await withTaskGroup(of: (Int, [[LayoutLineRange]]).self) { group in
            for index in rows {
                let start = cursor(index * 6)
                group.addTask {
                    let walks = rooms.indices.map { step -> [LayoutLineRange] in
                        let room = rooms[(step + index) % rooms.count]
                        var lines: [LayoutLineRange] = []
                        var position = start
                        while position.segmentIndex < start.segmentIndex + 6,
                            let line = layoutNextLine(
                                text, start: position, maxWidth: CGFloat(room),
                                tabStopAdvance: CGFloat(stop))
                        {
                            lines.append(line)
                            guard line.end.segmentIndex > position.segmentIndex else { break }
                            position = line.end
                        }
                        return lines
                    }
                    return (index, walks)
                }
            }
            var seen: Set<Int> = []
            for await (index, walks) in group {
                seen.insert(index)
                let base = index * 6
                var previous: LayoutLineRange?
                for (step, lines) in walks.enumerated() {
                    let room = rooms[(step + index) % rooms.count]
                    let expected = room < lower ? narrow : (room < upper ? middle : wide)
                    XCTAssertEqual(lines.count, expected.count, "width \(room)")
                    if let previous {
                        XCTAssertEqual(
                            previous.holds(atMaxWidth: CGFloat(room)),
                            previous.end == cursor(base + expected[0].end))
                    }
                    previous = lines.first
                    var offset = base
                    for (line, reference) in zip(lines, expected) {
                        let end = base + reference.end
                        XCTAssertEqual(line.start, cursor(offset))
                        XCTAssertEqual(line.end, cursor(end))
                        XCTAssertEqual(line.width, CGFloat(reference.paint))
                        XCTAssertEqual(line.bounds.fitted, reference.fitted)
                        XCTAssertEqual(line.bounds.refused, reference.refused)
                        let range = NSRange(location: offset, length: end - offset)
                        XCTAssertEqual(text.utf16Range(of: line), range)
                        let metrics = text.lineMetrics(of: line)
                        XCTAssertEqual(metrics.ascent, CGFloat(35 * scale))
                        XCTAssertEqual(metrics.descent, CGFloat(12 * scale))
                        offset = end
                    }
                }
                XCTAssertEqual(text.estimatedStorageBytes, bytes)
            }
            XCTAssertEqual(seen, Set(rows))
        }
        let kinds: [SegmentBreakKind] = [.text, .preservedSpace, .text, .tab, .text, .hardBreak]
        XCTAssertEqual(text.kinds, Array(repeating: kinds, count: rowCount).flatMap { $0 })
        let withKinds = text.estimatedStorageBytes
        XCTAssertGreaterThanOrEqual(
            withKinds - bytes, source.length * MemoryLayout<SegmentBreakKind>.stride)
        let advances: [Float] = [a, space, b, 0, c, 0]
        XCTAssertEqual(text.widths, Array(repeating: advances, count: rowCount).flatMap { $0 })
        XCTAssertGreaterThanOrEqual(
            text.estimatedStorageBytes - withKinds, source.length * MemoryLayout<Float>.stride)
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

    // MARK: - Cross-message measurements

    func testMessageOrderPreservesSpellingRunBoundariesAndScaledReflow() throws {
        let forms = ["é", "e\u{301}", "a\u{301}\u{327}", "a\u{327}\u{301}"]
        let word = String(repeating: "e\u{301}wé", count: 8)
        let body = String(repeating: "red green gold amber violet indigo ", count: 4)
        let sources = forms.enumerated().map { index, form in
            let source = NSMutableAttributedString(
                attributedString: attributed("office 🦊 \(form) \u{FFFC}\n", size: 16))
            let odd = !index.isMultiple(of: 2)
            source.addAttribute(
                .init("NSKern"), value: odd ? 0.125 : -0.5, range: NSRange(location: 1, length: 3))
            // A decoration can split the surrogate pair without introducing a text boundary.
            if odd {
                source.addAttribute(.init("Mark"), value: 1, range: NSRange(location: 7, length: 1))
            }
            source.append(attributed(word + " ", size: odd ? 19 : 21))
            source.append(attributed(body))
            return source
        }
        func prepare(_ index: Int, _ memo: AttributedMeasurementMemo) -> PreparedAttributedText {
            let source = sources[index]
            let width = index.isMultiple(of: 2) ? Float(31).nextDown : Float(31).nextUp
            return prepareAttributed(
                source,
                attachmentMetrics: { _ in
                    AttachmentMetrics(width: CGFloat(width), ascent: 23, descent: 7)
                },
                measurer: AttributedSegmentMeasurer(source: source, memo: memo))
        }
        let expected = sources.indices.map { prepare($0, .init(workerByteLimit: 0)) }
        for order in [Array(sources.indices), Array(sources.indices.reversed())] {
            let memo = AttributedMeasurementMemo(workerByteLimit: 256 << 20)
            let messages = order.map { prepare($0, memo) }
            for (index, message) in zip(order, messages) {
                let reference = expected[index]
                XCTAssertNil(reference.sharedPalette)
                let bytes = message.estimatedStorageBytes
                let attachment = (sources[index].string as NSString).range(of: "\u{FFFC}").location
                let anchor = message.cursor(atUTF16: attachment)
                let width = index.isMultiple(of: 2) ? Float(31).nextDown : Float(31).nextUp
                guard anchor.segmentIndex < message.segmentCount else {
                    return XCTFail("Missing attachment at \(attachment)")
                }
                XCTAssertEqual(message.width(at: anchor.segmentIndex).bitPattern, width.bitPattern)
                XCTAssertEqual(message.utf16Offset(of: anchor), attachment)
                let first = message.scaled(by: 1.3)
                let twice = first.scaled(by: 1.1)
                try checkReflow(message, against: reference)
                try checkReflow(twice, against: reference.scaled(by: 1.3).scaled(by: 1.1))
                XCTAssertEqual(message.estimatedStorageBytes, bytes)
                XCTAssertEqual(message.utf16Starts, reference.utf16Starts)
                XCTAssertEqual(message.utf16Lengths, reference.utf16Lengths)
                XCTAssertEqual(message.kinds, reference.kinds)
                XCTAssertEqual(
                    message.segments.map { Array($0.utf16) },
                    reference.segments.map { Array($0.utf16) })
                func scaledBits(_ value: Float) -> UInt32 { ((value * 1.3) * 1.1).bitPattern }
                XCTAssertEqual(twice.widths.map(\.bitPattern), reference.widths.map(scaledBits))
                XCTAssertEqual(twice.ascents.map(\.bitPattern), reference.ascents.map(scaledBits))
                XCTAssertEqual(twice.descents.map(\.bitPattern), reference.descents.map(scaledBits))
            }
        }
    }

    private func checkReflow(
        _ message: PreparedAttributedText, against reference: PreparedAttributedText
    ) throws {
        let bytes = message.estimatedStorageBytes
        for room: CGFloat in [47, 113, .infinity, 47] {
            var start = LayoutCursor.start
            while let expected = layoutNextLine(reference, start: start, maxWidth: room) {
                let line = try XCTUnwrap(layoutNextLine(message, start: start, maxWidth: room))
                XCTAssertEqual(line.start, expected.start)
                XCTAssertEqual(line.end, expected.end)
                XCTAssertEqual(line.width, expected.width)
                XCTAssertEqual(line.bounds, expected.bounds)
                let range = reference.utf16Range(of: expected)
                XCTAssertEqual(message.utf16Range(of: line), range)
                let metrics = message.lineMetrics(of: line)
                let baseline = reference.lineMetrics(of: expected)
                XCTAssertEqual(metrics.ascent, baseline.ascent)
                XCTAssertEqual(metrics.descent, baseline.descent)
                guard range.length > 0 else { return XCTFail("Reference cursor did not advance") }
                start = expected.end
            }
            XCTAssertNil(layoutNextLine(message, start: start, maxWidth: room))
        }
        XCTAssertEqual(message.estimatedStorageBytes, bytes)
    }

    func testSpellingAndRangeExceptionsKeepIndependentMeasurements() {
        let native = "a\u{301}\u{327}"
        let reordered = "a\u{327}\u{301}"
        XCTAssertEqual(native, reordered)
        XCTAssertNotEqual(Array(native.utf16), Array(reordered.utf16))
        let memo = AttributedMeasurementMemo(workerByteLimit: 256 << 20)
        let tail = String(repeating: "x", count: 127)
        let count = tail.utf16.count + 1
        let widths = Array(repeating: Float(12), count: count)
        let kinds = Array(repeating: SegmentBreakKind.text, count: count)
        for (spelling, gap, exception) in [
            (native, "", false), (reordered, "", true), (native, " ", true),
        ] {
            var builder = SegmentText.Builder(source: native + gap + tail, count: count)
            let first = NSRange(location: 0, length: native.utf16.count)
            builder.append(spelling, range: first, breakable: false)
            let start = NSMaxRange(first) + gap.utf16.count
            for index in 0..<tail.utf16.count {
                let range = NSRange(location: start + index, length: 1)
                builder.append("x", range: range, breakable: false)
            }
            var text = builder.frozen
            var metrics = VerticalMetrics.uniform((15, 3))
            let items = text.measurements(
                widths: widths, kinds: kinds, metrics: &metrics, memo: memo)
            if case .direct = items {
                XCTAssertTrue(exception)
            } else {
                XCTAssertFalse(exception)
            }
            XCTAssertEqual(Array(text.string(at: 0, in: items).utf16), Array(spelling.utf16))
            XCTAssertEqual(text.start(at: 1, in: items), start)
            XCTAssertEqual(text.length(at: 1, in: items), 1)
            XCTAssertEqual(items.map { $0.width.bitPattern }, widths.map(\.bitPattern))
        }
    }

    // MARK: - Lossless measurement encodings

    func testPackedItemPreservesEveryFieldAndRejectsOverlappingBits() {
        typealias Item = CompactMeasurements.Item
        typealias Packed = CompactMeasurements.PackedItem
        XCTAssertEqual(MemoryLayout<Packed>.stride, 4)
        let kinds: [SegmentBreakKind] = [
            .text, .space, .preservedSpace, .tab, .glue, .zeroWidthBreak, .softHyphen, .hardBreak,
        ]
        let samples: [(UInt32, UInt16)] = [
            (0, 0), (0x20, 1), (0x4000_0000, 16), (0x43FF_FFE0, 31),
        ]
        for kind in kinds {
            for metric in UInt8(0)...3 {
                for (bits, units) in samples {
                    let item = Item(
                        width: Float(bitPattern: bits), units: units, kind: kind, metric: metric)
                    XCTAssertTrue(Packed.fits(item))
                    let packed = Packed(item)
                    let decoded = packed.unpacked()
                    XCTAssertEqual(packed.units, units)
                    XCTAssertEqual(decoded.units, units)
                    XCTAssertEqual(decoded.width.bitPattern, bits)
                    XCTAssertEqual(decoded.kind, kind)
                    XCTAssertEqual(decoded.metric, metric)
                }
            }
        }
        for bit in 0..<32 {
            let width = Float(bitPattern: 1 << bit)
            let item = Item(width: width, units: 1, kind: .text, metric: 0)
            XCTAssertEqual(Packed.fits(item), (5...25).contains(bit) || bit == 30, "bit \(bit)")
        }
        let refused: [(UInt16, UInt8)] = [(32, 0), (255, 1), (256, 3), (.max, 0), (1, 4), (1, .max)]
        for (units, metric) in refused {
            XCTAssertFalse(Packed.fits(Item(width: 2, units: units, kind: .text, metric: metric)))
        }
    }

    func testMeasurementTablesWidenWithoutChangingWidthsOrBoundaries() {
        let unusual: [Float] = [
            0, -Float.zero, Float(12.5).nextUp, 512, .infinity, Float(bitPattern: 0x7FC0_1234),
        ]
        for width in unusual.dropFirst() {
            let item = CompactMeasurements.Item(width: width, units: 1, kind: .text, metric: 0)
            XCTAssertFalse(CompactMeasurements.PackedItem.fits(item))
        }
        let count = 1024
        for (entries, units, special) in [
            (256, 31, false), (257, 31, false), (256, 31, true), (257, 32, false),
            (257, 65_536, false),
        ] {
            var values = (0..<entries).map { Float($0 + 2) }
            if special { values.replaceSubrange(unusual.indices, with: unusual) }
            let widths = (0..<count).map { values[$0 % entries] }
            var builder = TextEnds.Builder(count: count, maximum: count * units)
            for i in 1...count { builder.append(i * units) }
            var ends = builder.frozen
            var metrics = VerticalMetrics.uniform((0, 0))
            let table = CompactMeasurements.pack(
                widths: widths, kinds: Array(repeating: .text, count: count),
                ends: &ends, metrics: &metrics)
            switch (entries, units, special, table) {
            case (256, 31, false, .packedBytes), (257, 31, false, .packedWords),
                (256, 31, true, .bytes), (257, 32, false, .words), (257, 65_536, false, .direct):
                break
            default:
                XCTFail("Wrong table for \(entries) entries, \(units) units, special \(special)")
            }
            XCTAssertEqual(table.map { $0.width.bitPattern }, widths.map(\.bitPattern))
            for i in [0, 7, 8, 255, 256, count - 1] {
                XCTAssertEqual(table.boundary(i, ends: ends), i * units)
                XCTAssertEqual(table.length(at: i, ends: ends), units)
            }
            XCTAssertEqual(table.boundary(count, ends: ends), count * units)
        }
    }

    func testTextEndsSelectTheSmallestExactWidth() {
        let limit = Int(UInt32.max)
        for (maximum, bytes) in [
            (255, 1), (256, 2), (65_535, 2), (65_536, 4), (limit, 4), (limit + 1, 8),
        ] {
            var builder = TextEnds.Builder(count: 2, maximum: maximum)
            builder.append(maximum - 1)
            builder.append(maximum)
            let ends = builder.frozen
            switch (bytes, ends) {
            case (1, .bytes), (2, .short), (4, .medium), (8, .wide): break
            default: XCTFail("Unexpected end storage at \(maximum)")
            }
            XCTAssertEqual((0...ends.count).map { ends.boundary($0) }, [0, maximum - 1, maximum])
        }
    }

    func testAttributedChunksKeepEmptyLinesAndConsumeEachHardBreakOnce() {
        func check(_ kinds: [SegmentBreakKind], _ expected: [[Int]], line: UInt = #line) {
            let chunks = PreparedLineChunks(attributed: kinds)
            let actual = chunks.map {
                [$0.startSegmentIndex, $0.endSegmentIndex, $0.consumedEndSegmentIndex]
            }
            XCTAssertEqual(actual, expected, line: line)
            if expected.count == 1 { XCTAssertEqual(chunks.bufferBytes, 0, line: line) }
        }
        check([], [])
        check([.text, .tab, .text], [[0, 3, 3]])
        check([.hardBreak], [[0, 0, 1]])
        check([.text, .hardBreak], [[0, 1, 2]])
        check([.hardBreak, .hardBreak, .text], [[0, 0, 1], [1, 1, 2], [2, 3, 3]])
        for n in [255, 256, 65_535, 65_536] {
            var kinds = Array(repeating: SegmentBreakKind.text, count: n)
            kinds[n - 3] = .hardBreak
            kinds[n - 2] = .hardBreak
            let prefix = [[0, n - 3, n - 2], [n - 2, n - 2, n - 1]]
            check(kinds, prefix + [[n - 1, n, n]])
            kinds[n - 1] = .hardBreak
            check(kinds, prefix + [[n - 1, n - 1, n]])
        }
    }

    func testSharedPaletteWithUnalignedPrivateRowsKeepsMessageLocalMetrics() async {
        typealias Item = CompactMeasurements.Item
        typealias Message = (table: CompactMeasurements, ends: TextEnds, metrics: VerticalMetrics)
        struct Read: Equatable, Sendable {
            let keys: [UInt64]
            let boundaries: [Int]
            let ascents: [UInt32]
            let descents: [UInt32]

            init(_ message: Message, scale: Float) {
                let table =
                    scale == 1
                    ? message.table : message.table.scaled(by: scale, scaledWidths: nil)
                let metrics = scale == 1 ? message.metrics : message.metrics.scaled(by: scale)
                keys = table.map(\.key)
                boundaries = (0...table.count).map { table.boundary($0, ends: message.ends) }
                let pairs = table.indices.map { metrics.pair(at: $0, in: table) }
                ascents = pairs.map { $0.ascent.bitPattern }
                descents = pairs.map { $0.descent.bitPattern }
            }
        }

        func pack(_ rows: [Item], bias: Float, memo: AttributedMeasurementMemo?) -> Message {
            let total = rows.reduce(0) { $0 + Int($1.units) }
            var builder = TextEnds.Builder(count: rows.count, maximum: total)
            for row in rows { builder.append(builder.last + Int(row.units)) }
            var ends = builder.frozen
            let pairs: [VerticalMetrics.Pair] = (0...4).map {
                (bias + Float($0), bias / 4 + Float($0) / 2)
            }
            var metrics = VerticalMetrics.indexed(pairs, rows.map(\.metric))
            let table = CompactMeasurements.pack(
                widths: rows.map(\.width), kinds: rows.map(\.kind), ends: &ends,
                metrics: &metrics, memo: memo)
            return (table, ends, metrics)
        }

        var vocabulary: [Item] = []
        for index in 0..<16 {
            let width: Float = Float(8 + index)
            let units: UInt16 = UInt16(1 + index % 7)
            let metric: UInt8 = UInt8(index % 4)
            vocabulary.append(Item(width: width, units: units, kind: .text, metric: metric))
        }
        // Eight cycles and three more tokens leave the private tail unaligned at both strides.
        func paragraph(_ shift: Int) -> [Item] {
            let count: Int = 8 * vocabulary.count + 3
            var rows: [Item] = []
            for index in 0..<count {
                let slot: Int = (index + shift) % vocabulary.count
                rows.append(vocabulary[slot])
            }
            return rows
        }
        let memo = AttributedMeasurementMemo(workerByteLimit: 256 << 20)
        for shift in vocabulary.indices {
            _ = pack(paragraph(shift), bias: 10, memo: memo)
        }
        let privateIndices = [7, 8, 15, 16, 129, 130]
        var messages: [(shared: Message, local: Message)] = []
        for stride in [4, 8] {
            let narrow = stride == 4
            let exceptions = [
                Item(
                    width: narrow ? 31 : Float(31).nextDown, units: narrow ? 31 : 32,
                    kind: .glue, metric: narrow ? 3 : 4),
                Item(
                    width: narrow ? 31.5 : Float(31).nextUp, units: narrow ? 5 : 257,
                    kind: .text, metric: 2),
            ]
            var rows = paragraph(stride)
            for (slot, index) in privateIndices.enumerated() {
                rows[index] = exceptions[slot % exceptions.count]
            }
            let bias = Float(stride * 4)
            let shared = pack(rows, bias: bias, memo: memo)
            let local = pack(rows, bias: bias, memo: nil)
            guard case .shared(let codes) = shared.table else {
                return XCTFail("Missing shared palette for \(stride)-byte private rows")
            }
            XCTAssertNil(local.table.palette)
            XCTAssertEqual(codes.count, rows.count)
            XCTAssertEqual(codes.exceptionCount, exceptions.count)
            XCTAssertEqual(codes.storage.count, rows.count + exceptions.count * stride + 2)
            XCTAssertEqual(codes.storage.last, UInt8(stride))
            codes.storage.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return XCTFail("Missing row data") }
                XCTAssertFalse((Int(bitPattern: base) + codes.count).isMultiple(of: stride))
            }
            let privateSlots = rows.indices.filter {
                Int(codes.storage[$0]) >= codes.palette.items.count
            }
            XCTAssertEqual(privateSlots, privateIndices)
            var offset = 0
            for (index, row) in rows.enumerated() {
                let item = shared.table[index]
                XCTAssertEqual(item.width.bitPattern, row.width.bitPattern)
                XCTAssertEqual(item.metric, row.metric)
                XCTAssertEqual(item.kind, row.kind)
                let pair = shared.metrics.pair(at: index, in: shared.table)
                XCTAssertEqual(pair.ascent, bias + Float(row.metric))
                XCTAssertEqual(pair.descent, bias / 4 + Float(row.metric) / 2)
                offset += Int(row.units)
                XCTAssertEqual(shared.table.boundary(index + 1, ends: shared.ends), offset)
            }
            messages.append((shared, local))
        }
        XCTAssertTrue(messages[0].shared.table.palette === messages[1].shared.table.palette)
        await withTaskGroup(of: (Int, Float, Read).self) { group in
            for (index, message) in messages.enumerated() {
                for scale: Float in [1, 1.3] {
                    group.addTask { (index, scale, Read(message.shared, scale: scale)) }
                }
            }
            for await (index, scale, actual) in group {
                XCTAssertEqual(actual, Read(messages[index].local, scale: scale))
            }
        }
    }
}
