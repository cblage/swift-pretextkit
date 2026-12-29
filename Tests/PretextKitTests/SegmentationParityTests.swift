import CoreText
import Foundation
import XCTest

@testable import PretextKit

final class SegmentationParityTests: XCTestCase {
    private static let samples = [
        "word", " \t\r\n\u{C} ", "••• !!! --- ———", "  one,two:three;four_5  six!!! ",
        "w04_00001  foo-bar x--y  left\\\"right ‘quoted’ 'again' (text) \u{301}a",
        "https://example.org/a/b?q=1&k=2 www.example.com/a?b=c#d\u{200B}tail",
        "www.site.test?name=left\tvalue\u{AD}right\nfile://a/b?x=1 www.end?",
        "2026-12-29 12:34:56 1,234.50 4×5+6/7 9–10 11—12 3--4 5- -6 𝟙𝟚-𝟛𝟜",
        "\u{A0}lead\u{202F}in\u{2060}one\u{FEFF} \u{2060}\u{A0}\tend\u{A0}",
        "السَّلَامُ،عليكم أ:ب ج.د س؛ص ١٢-٣٤  \u{64E}نص ภาษาไทยไม่มีช่องว่าง",
        "東京「駅」大阪、京都。漢『字』 한글！ 𠀀。次 日本\u{301}語 မြန်မာ၏စာ",
        "👩🏽‍💻\t👨‍👩‍👧‍👦\n🇵🇹 e\u{301} é a\u{301}\u{327} a\u{327}\u{301} \u{FFFC}",
        "a\t\tb\r\n\nco\u{AD}operate\u{200B}here\u{C}c  d \u{0}last",
    ]

    func testMergedSegmentsMatchFreshWordAndGapReferenceInBothModes() {
        for samples in [Self.samples, Array(Self.samples.reversed())] {
            for source in samples {
                Self.checkMerged(source, mode: .normal)
                Self.checkMerged(source, mode: .preWrap)
            }
        }
    }

    func testNormalizationAndChunksKeepLiteralUTF16Offsets() {
        let input = "  e\u{301}\t\té\r\n\u{C}ab\u{AD}cd\u{200B}ef  "
        let normal = analyzeText(input, whiteSpace: .normal)
        let wrapped = analyzeText(input, whiteSpace: .preWrap)
        let tail = ["ab", "\u{AD}", "cd", "\u{200B}", "ef"]
        let cases: [(TextAnalysis, [String], [Int], [[Int]])] = [
            (
                normal, ["e\u{301}", " ", "é", " "] + tail,
                [0, 2, 3, 4, 5, 7, 8, 10, 11], [[0, 9, 9]]
            ),
            (
                wrapped, ["  ", "e\u{301}", "\t\t", "é", "\n\n"] + tail + ["  "],
                [0, 2, 4, 6, 7, 9, 11, 12, 14, 15, 17], [[0, 4, 5], [5, 11, 11]]
            ),
        ]
        for (analysis, pieces, starts, chunks) in cases {
            XCTAssertEqual(Array(analysis.normalized.utf16), Array(pieces.joined().utf16))
            XCTAssertEqual(
                analysis.segmentation.texts.map { Array($0.utf16) },
                pieces.map { Array($0.utf16) })
            XCTAssertEqual(analysis.segmentation.starts, starts)
            let boundaries = analysis.chunks.map {
                [$0.startSegmentIndex, $0.endSegmentIndex, $0.consumedEndSegmentIndex]
            }
            XCTAssertEqual(boundaries, chunks)
        }
        for mode in [WhiteSpaceMode.normal, .preWrap] {
            let empty = analyzeText("", whiteSpace: mode)
            XCTAssertTrue(empty.segmentation.texts.isEmpty)
            XCTAssertTrue(empty.chunks.isEmpty)
        }
    }

    func testAttributedRangesAndMetricBitsAcrossStyleChanges() {
        let pieces = ["cafe\u{301}", "\t", "\t", "café", "\u{AD}", "x", "\r", "\n", "東", "京"]
        let starts = [0, 5, 6, 7, 11, 12, 13, 14, 15, 16]
        let kinds: [SegmentBreakKind] = [
            .text, .tab, .tab, .text, .softHyphen, .text, .hardBreak, .hardBreak, .text, .text,
        ]
        let font = NSAttributedString.Key(kCTFontAttributeName as String)
        let kern = NSAttributedString.Key(kCTKernAttributeName as String)
        let base = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let alternate = CTFontCreateWithName("Menlo" as CFString, 23, nil)
        let source = NSMutableAttributedString(string: pieces.joined(), attributes: [font: base])
        for mixed in [false, true, false] {
            source.setAttributes([font: base], range: NSRange(location: 0, length: source.length))
            if mixed {
                source.addAttributes(
                    [font: alternate, kern: 1.25], range: NSRange(location: 2, length: 8))
            }
            let prepared = prepareAttributed(source)
            XCTAssertEqual(
                prepared.segments.map { Array($0.utf16) }, pieces.map { Array($0.utf16) })
            XCTAssertEqual(prepared.utf16Starts, starts)
            XCTAssertEqual(prepared.utf16Lengths, pieces.map { $0.utf16.count })
            XCTAssertEqual(prepared.kinds, kinds)
            guard prepared.segmentCount == pieces.count else { return }
            for index in [0, 3] {
                let range = NSRange(location: starts[index], length: pieces[index].utf16.count)
                let part = source.attributedSubstring(from: range)
                let line = CTLineCreateWithAttributedString(part as CFAttributedString)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                XCTAssertEqual(prepared.widths[index].bitPattern, Float(width).bitPattern)
                XCTAssertEqual(prepared.ascents[index].bitPattern, Float(ascent).bitPattern)
                XCTAssertEqual(prepared.descents[index].bitPattern, Float(descent).bitPattern)
            }
        }
    }

    // MARK: - Independent reference

    private static func next(_ tokenizer: CFStringTokenizer) -> NSRange? {
        guard CFStringTokenizerAdvanceToNextToken(tokenizer) != [] else { return nil }
        let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
        return NSRange(location: range.location, length: range.length)
    }

    private static func remaining(_ tokenizer: CFStringTokenizer) -> [NSRange] {
        var ranges: [NSRange] = []
        while let token = next(tokenizer) { ranges.append(token) }
        return ranges
    }

    private static func fresh(_ text: String, locale: Locale?) -> [NSRange] {
        let tokenizer: CFStringTokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault, text as CFString, CFRangeMake(0, text.utf16.count),
            kCFStringTokenizerUnitWord, locale.map { $0 as CFLocale })
        return remaining(tokenizer)
    }

    // Keep word boundaries from a new CF tokenizer. Only the Unicode tables and scalar
    // classifications are shared with the package. All joins work on whole rows here.
    private struct Piece {
        var text: String
        var word: Bool
        var kind: SegmentBreakKind
        var start: Int

        var quoted: Bool {
            let symbols = text.unicodeScalars.filter { $0 != "\\" && !isCombiningMark($0) }
            return !symbols.isEmpty
                && symbols.allSatisfy {
                    kinsokuEndScalars.contains($0) || leftStickyPunctuation.contains($0)
                }
        }

        var boundary: Bool {
            kind == .space || kind == .preservedSpace || kind == .zeroWidthBreak
                || kind == .hardBreak
        }

        var numeric: Bool {
            kind == .text
                && text.unicodeScalars.allSatisfy {
                    isDecimalDigit($0) || ":-/×,.+–—".unicodeScalars.contains($0)
                }
        }

        var chain: Bool {
            kind == .text && word
                && text.allSatisfy {
                    $0.isASCII && ($0.isLetter || $0.isNumber || "_,:;".contains($0))
                }
        }
    }

    private static func classified(_ text: String, mode: WhiteSpaceMode) -> [Piece] {
        let source = text as NSString
        var pieces: [Piece] = []
        func append(_ range: NSRange, word: Bool) {
            let first = pieces.count
            var start = range.location
            for scalar in source.substring(with: range).unicodeScalars {
                let kind: SegmentBreakKind =
                    mode == .preWrap && scalar == " " ? .preservedSpace : classifyBreakKind(scalar)
                if pieces.count == first || pieces.last?.kind != kind {
                    pieces.append(
                        Piece(text: "", word: word && kind == .text, kind: kind, start: start))
                }
                pieces[pieces.count - 1].text.unicodeScalars.append(scalar)
                start += scalar.utf16.count
            }
        }
        var end = 0
        for range in fresh(text, locale: getAnalysisLocale()) {
            append(NSRange(location: end, length: range.location - end), word: false)
            append(range, word: true)
            end = NSMaxRange(range)
        }
        append(NSRange(location: end, length: source.length - end), word: false)
        return pieces
    }

    private static func punctuation(_ input: [Piece]) -> [Piece] {
        var rows: [Piece] = []
        for piece in input {
            guard piece.kind == .text, let left = rows.last, left.kind == .text else {
                rows.append(piece)
                continue
            }
            let scalars = piece.text.unicodeScalars
            let cjk =
                isCJK(left.text)
                && scalars.allSatisfy {
                    kinsokuStartScalars.contains($0) || leftStickyPunctuation.contains($0)
                }
            let last = left.text.unicodeScalars.last
            let arabic =
                piece.word && containsArabicScript(piece.text)
                && containsArabicScript(left.text)
                && last.map { ":.،؛".unicodeScalars.contains($0) } == true
            let repeated =
                scalars.count == 1 && piece.text != "-" && piece.text != "—"
                && left.text.unicodeScalars.allSatisfy { $0 == scalars.first }
            let sticky =
                !piece.word
                && (piece.quoted || repeated || (piece.text == "-" && left.word))
            if cjk || arabic || sticky || last == "\u{104F}" {
                rows[rows.count - 1].text += piece.text
                rows[rows.count - 1].word = left.word || piece.word
            } else {
                rows.append(piece)
            }
        }

        var reversed: [Piece] = []
        for row in rows.reversed() {
            let forward =
                row.quoted
                || row.text.unicodeScalars.allSatisfy {
                    kinsokuEndScalars.contains($0) || $0 == "'" || isCombiningMark($0)
                }
            if row.kind == .text, !row.word, forward, reversed.last?.kind == .text {
                let i = reversed.count - 1
                reversed[i].text = row.text + reversed[i].text
                reversed[i].start = row.start
            } else {
                reversed.append(row)
            }
        }
        return Array(reversed.reversed())
    }

    private static func glue(_ input: [Piece]) -> [Piece] {
        var rows: [Piece] = []
        var previous: SegmentBreakKind?
        for piece in input {
            defer { previous = piece.kind }
            switch (previous, piece.kind) {
            case (.text, .glue), (.glue, .glue), (.glue, .text):
                let i = rows.count - 1
                rows[i].text += piece.text
                if piece.kind == .text { rows[i].kind = .text }
                rows[i].word = rows[i].word || piece.word
            default:
                rows.append(piece)
            }
        }
        return rows
    }

    private static func urls(_ input: [Piece]) -> [Piece] {
        var rest = input[...]
        var rows: [Piece] = []
        while !rest.isEmpty {
            var row = rest.removeFirst()
            let scheme =
                row.text.hasSuffix(":") && row.text.count > 1
                && row.text.dropLast().allSatisfy {
                    $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0))
                }
            let slashes = scheme && rest.first?.kind == .text && rest.first?.text == "//"
            if row.kind == .text, slashes || row.text.hasPrefix("www.") {
                while let next = rest.first, !next.boundary {
                    row.text += rest.removeFirst().text
                    row.word = true
                    if next.text.contains("?") { break }
                }
            }
            rows.append(row)
            if row.text.contains("?"), row.text.contains("://") || row.text.hasPrefix("www."),
                let next = rest.first, !next.boundary
            {
                let query = rest.prefix { !$0.boundary }
                let text = query.map(\.text).joined()
                rows.append(Piece(text: text, word: true, kind: .text, start: next.start))
                rest.removeFirst(query.count)
            }
        }
        return rows
    }

    private static func numbers(_ input: [Piece]) -> [Piece] {
        var rest = input[...]
        var rows: [Piece] = []
        while !rest.isEmpty {
            var row = rest.removeFirst()
            guard row.numeric, row.text.unicodeScalars.contains(where: isDecimalDigit) else {
                rows.append(row)
                continue
            }
            row.word = true
            while rest.first?.numeric == true { row.text += rest.removeFirst().text }
            let parts = row.text.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count > 1,
                parts.allSatisfy({ $0.unicodeScalars.contains(where: isDecimalDigit) })
            {
                var offset = row.start
                for (i, part) in parts.enumerated() {
                    let text = String(part) + (i + 1 == parts.count ? "" : "-")
                    rows.append(Piece(text: text, word: true, kind: .text, start: offset))
                    offset += text.utf16.count
                }
            } else {
                rows.append(row)
            }
        }
        return rows
    }

    private static func finish(_ input: [Piece]) -> [Piece] {
        var rows: [Piece] = []
        for var row in input {
            if let left = rows.last {
                let i = rows.count - 1
                if left.chain, row.chain, let last = left.text.last, ",:;".contains(last) {
                    rows[i].text += row.text
                    continue
                }
                let scalars = left.text.unicodeScalars
                if left.kind == .text, row.kind == .text, isCJK(left.text), isCJK(row.text),
                    let head = scalars.lastIndex(where: {
                        !isCombiningMark($0) && !kinsokuEndScalars.contains($0) && $0 != "'"
                    })
                {
                    let split = scalars.index(after: head)
                    if split != scalars.endIndex {
                        rows[i].text = String(scalars[..<split])
                        row.text = String(scalars[split...]) + row.text
                        row.start = left.start + rows[i].text.utf16.count
                    }
                }
            }
            rows.append(row)
        }
        return rows
    }

    private static func checkMerged(_ source: String, mode: WhiteSpaceMode) {
        let pieces = classified(source, mode: mode)
        let expected = finish(numbers(urls(glue(punctuation(pieces)))))
        let actual = buildMergedSegmentation(source, whiteSpace: mode)
        let context = "\(mode) \(source.debugDescription)"
        XCTAssertEqual(
            actual.texts.map { Array($0.utf16) }, expected.map { Array($0.text.utf16) }, context)
        XCTAssertEqual(actual.starts, expected.map(\.start), context)
        XCTAssertEqual(actual.kinds, expected.map(\.kind), context)
        XCTAssertEqual(actual.isWordLike, expected.map(\.word), context)
    }
}

// MARK: - Tokenizer lifetime and concurrency

extension SegmentationParityTests {
    func testFreshBoundariesAcrossLocaleTextAndLengthChanges() {
        let locales: [Locale?] = [
            nil, Locale(identifier: "th_TH"), Locale(identifier: "ja_JP"),
            Locale(identifier: "ar_EG"), Locale(identifier: "en_US"), .autoupdatingCurrent, nil,
        ]
        let inputs = Self.samples + ["", "x", Self.samples.joined(separator: "\n"), "日", ""]
        for locale in locales {
            for input in inputs {
                let expected = Self.fresh(input, locale: locale)
                let actual = withWordTokenizer(input as CFString, locale: locale, Self.remaining)
                let context = "\(String(describing: locale)) \(input.debugDescription)"
                XCTAssertEqual(actual, expected, context)
            }
        }
    }

    func testNestedCallsPreservePartiallyConsumedCursor() {
        let outer = "first ภาษาไทย second 中文 third"
        let inner = "内側の単語 and some more"
        let locale = Locale(identifier: "th_TH")
        let expected = Self.fresh(outer, locale: locale)
        XCTAssertGreaterThan(expected.count, 1)
        withWordTokenizer(outer as CFString, locale: locale) { cursor in
            XCTAssertEqual(Self.next(cursor), expected.first)
            for other in [locale, Locale(identifier: "ja_JP"), locale] {
                withWordTokenizer(inner as CFString, locale: other) { nested in
                    XCTAssertFalse(nested === cursor)
                    XCTAssertEqual(Self.remaining(nested), Self.fresh(inner, locale: other))
                }
            }
            let range = CFStringTokenizerGetCurrentTokenRange(cursor)
            XCTAssertEqual(NSRange(location: range.location, length: range.length), expected.first)
            XCTAssertEqual(Self.remaining(cursor), Array(expected.dropFirst()))
        }
    }

    func testEarlyReturnAndThrowReleaseInputBeforeNextCall() {
        enum Stop: Error { case requested }
        for fail in [false, true] {
            weak var held: NSString?
            autoreleasepool {
                let input = NSString(string: String(repeating: "first 第二 third ", count: 32))
                held = input
                do {
                    try withWordTokenizer(input as CFString, locale: nil) { cursor in
                        XCTAssertNotNil(Self.next(cursor))
                        if fail { throw Stop.requested }
                    }
                    XCTAssertFalse(fail)
                } catch {
                    XCTAssertTrue(fail && error is Stop)
                }
            }
            XCTAssertNil(held)
            let next = "short input"
            let ranges = withWordTokenizer(next as CFString, locale: nil, Self.remaining)
            XCTAssertEqual(ranges, Self.fresh(next, locale: nil))
        }
    }

    func testOverlappingTokenizersKeepSeparateCursorsAndNestedResults() async {
        let inputs = ["one two three", "ภาษาไทย four five", "漢字 六 seven", "أهلا eight nine"]
        let entered = DispatchGroup()
        for _ in inputs { entered.enter() }
        await withTaskGroup(of: ObjectIdentifier.self) { group in
            for text in inputs {
                group.addTask {
                    await withCheckedContinuation { result in
                        Thread.detachNewThread {
                            let expected = Self.fresh(text, locale: nil)
                            let id = withWordTokenizer(text as CFString, locale: nil) { cursor in
                                let first = Self.next(cursor)
                                // Only test-owned threads wait, each with a live cursor.
                                entered.leave()
                                entered.wait()
                                XCTAssertNotNil(first)
                                XCTAssertEqual(first, expected.first)
                                Self.checkMerged(text + "\t👩🏽‍💻\n12-34", mode: .preWrap)
                                Self.checkMerged("e\u{301} " + text, mode: .normal)
                                XCTAssertEqual(Self.remaining(cursor), Array(expected.dropFirst()))
                                return ObjectIdentifier(cursor)
                            }
                            result.resume(returning: id)
                        }
                    }
                }
            }
            var ids = Set<ObjectIdentifier>()
            for await id in group { ids.insert(id) }
            XCTAssertEqual(ids.count, inputs.count)
        }
    }
}
