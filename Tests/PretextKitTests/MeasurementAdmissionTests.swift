import CoreText
import Foundation
import XCTest

@testable import PretextKit

final class MeasurementAdmissionTests: XCTestCase {
    private typealias Memo = AttributedMeasurementMemo

    // The supplied width distinguishes a fresh measurement from a hit.
    private func width(
        _ text: String, in memo: Memo, miss: Float, breaks: [Int] = []
    ) -> Float {
        memo.measure(text, style: .init(font: nil, kern: nil), runBreaks: breaks) {
            .init(width: miss, ascent: 2, descent: 1)
        }.width
    }

    func testWorkerPromotesAcrossRotationAndForgetsSingleUses() {
        let limit = 1 << 20
        let memo = Memo(workerByteLimit: limit)
        let eager = Memo(byteLimit: limit)
        // A 512-byte generation holds one of these keys, including its 128-byte charge.
        let first = String(repeating: "漢", count: 128)
        let second = String(repeating: "b", count: 384)
        let outlier = String(repeating: "c", count: 4096)
        for table in [memo, eager] {
            XCTAssertEqual(width("shared", in: table, miss: 1), 1)
            XCTAssertEqual(width(first, in: table, miss: 2), 2)
            XCTAssertEqual(width("shared", in: table, miss: 3), 1)
            XCTAssertEqual(width(second, in: table, miss: 4), 4)
            XCTAssertEqual(width(outlier, in: table, miss: 5), 5)
            XCTAssertEqual(width("shared", in: table, miss: 6), 1)
            XCTAssertEqual(width(outlier, in: table, miss: 7), 5)
        }
        XCTAssertEqual(width(first, in: memo, miss: 8), 8)
        XCTAssertEqual(width(first, in: memo, miss: 9), 8)
        XCTAssertEqual(width(first, in: eager, miss: 8), 2)
    }

    func testRotationUsesUTF8BytesAndScalesWithTheWorkerLimit() {
        let first = String(repeating: "漢", count: 128)
        let last = String(repeating: "字", count: 128)
        for limit in [1 << 20, 2 << 20] {
            let memo = Memo(workerByteLimit: limit)
            // The charges are 512, 129 and 512 bytes. Only the smaller span turns over twice.
            XCTAssertEqual(width(first, in: memo, miss: 1), 1)
            XCTAssertEqual(width("x", in: memo, miss: 2), 2)
            XCTAssertEqual(width(last, in: memo, miss: 3), 3)
            XCTAssertEqual(width(first, in: memo, miss: 4), limit == 1 << 20 ? 4 : 1)
        }
    }

    func testPromotionTransfersTheStoredRunChargeExactlyOnce() {
        var cuts = [1]
        cuts.reserveCapacity(64)
        let storedCost = 128 + 2 + 32 + cuts.capacity * MemoryLayout<Int>.stride
        let filler = String(repeating: "z", count: 1024)
        // One font, one promoted word, the two surviving first uses and the incoming key.
        let exact = 1024 + storedCost + 2 * (128 + 1) + 128 + filler.utf8.count
        for limit in [exact, exact + 1] {
            let memo = Memo(workerByteLimit: limit)
            XCTAssertEqual(width("ab", in: memo, miss: 1, breaks: cuts), 1)
            XCTAssertEqual(width("ab", in: memo, miss: 2, breaks: [1]), 1)
            for key in ["x", "y", "w", filler] {
                XCTAssertEqual(width(key, in: memo, miss: 3), 3)
            }
            XCTAssertEqual(
                width("ab", in: memo, miss: 4, breaks: [1]), limit == exact ? 4 : 1)
        }
    }

    func testNestedMissSurvivesRotationButCannotRestoreAClearedReservation() {
        let limit = 4096
        let memo = Memo(workerByteLimit: limit)
        let style = Memo.Style(font: nil, kern: nil)
        let first = memo.measure("outer", style: style) {
            for key in ["a", "b", "c"] { _ = width(key, in: memo, miss: 2) }
            return .init(width: 1, ascent: 2, descent: 1)
        }
        XCTAssertEqual(first.width, 1)
        XCTAssertEqual(width("outer", in: memo, miss: 3), 1)

        let oversized = String(repeating: "x", count: limit)
        let cleared = memo.measure("stale", style: style) {
            _ = width(oversized, in: memo, miss: 4)
            _ = width("inner", in: memo, miss: 5)
            return .init(width: 6, ascent: 2, descent: 1)
        }
        XCTAssertEqual(cleared.width, 6)
        XCTAssertEqual(width("inner", in: memo, miss: 7), 5)
        XCTAssertEqual(width("stale", in: memo, miss: 8), 8)
        XCTAssertEqual(width("outer", in: memo, miss: 9), 9)
        XCTAssertEqual(width(oversized, in: memo, miss: 10), 10)
        XCTAssertEqual(width(oversized, in: memo, miss: 11), 11)
    }

    func testNestedSameKeyReservesOneEntryAndDisabledWorkerAlwaysMeasures() {
        let word = "word"
        let filler = String(repeating: "x", count: 128)
        let limit = 1024 + 128 + word.utf8.count + 128 + filler.utf8.count + 1
        let memo = Memo(workerByteLimit: limit)
        let measured = memo.measure(word, style: .init(font: nil, kern: nil)) {
            let value = width(word, in: memo, miss: 1)
            return .init(width: value, ascent: 2, descent: 1)
        }
        XCTAssertEqual(measured.width, 1)
        XCTAssertEqual(width(word, in: memo, miss: 2), 1)
        XCTAssertEqual(width(filler, in: memo, miss: 3), 3)
        XCTAssertEqual(width(word, in: memo, miss: 4), 1)

        let disabled = Memo(workerByteLimit: 0)
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertEqual(width(word, in: disabled, miss: 5), 5)
        XCTAssertEqual(width(word, in: disabled, miss: 6), 6)
    }

    func testMixedRunKeepsItsPrivateFontAcrossFirstUseRotationsUntilClear() {
        let limit = 4096
        let memo = Memo(workerByteLimit: limit)
        let font = CTFontCreateWithName("Helvetica" as CFString, 17.25, nil)
        withExtendedLifetime(font) {
            let address = UnsafeRawPointer(Unmanaged.passUnretained(font).toOpaque())
            _ = width("first", in: memo, miss: 1)
            let copy = memo.measurementFont(for: address)
            XCTAssertTrue(memo.measurementFont(for: address) === copy)
            _ = width("second", in: memo, miss: 2)
            _ = width("third", in: memo, miss: 3)
            XCTAssertTrue(memo.measurementFont(for: address) === copy)
            _ = width(String(repeating: "x", count: limit), in: memo, miss: 4)
            XCTAssertFalse(memo.measurementFont(for: address) === copy)
        }
    }

    func testExactSpellingStyleAndRunBreaksSurvivePromotion() {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
        let font = CTFontCreateWithName("Helvetica" as CFString, 17, nil)
        let other = CTFontCreateWithName("Helvetica" as CFString, 22, nil)
        let word = "a\u{301}\u{327}"
        let variant = "a\u{327}\u{301}"
        XCTAssertEqual(word, variant)
        XCTAssertNotEqual(Array(word.utf8), Array(variant.utf8))
        let plain = NSAttributedString(string: word, attributes: [fontKey: font])
        let split = NSMutableAttributedString(attributedString: plain)
        split.addAttribute(.init("Decoration"), value: 1, range: NSRange(location: 0, length: 1))
        let sources = [
            plain, split, NSAttributedString(string: variant, attributes: [fontKey: font]),
            NSAttributedString(string: word, attributes: [fontKey: other]),
            NSAttributedString(string: word, attributes: [fontKey: font, kernKey: 0.5]),
        ]
        let memo = Memo(workerByteLimit: 8 << 20)
        var builds = 0
        func check() {
            for source in sources {
                let range = NSRange(location: 0, length: source.length)
                let expected = AttributedSegmentMeasurer(source: source, memo: .init(byteLimit: 0))
                    .measure(range, text: source.string)
                let measurer = AttributedSegmentMeasurer(
                    source: source, memo: memo,
                    makeLine: { scratch in
                        builds += 1
                        return CTLineCreateWithAttributedString(scratch)
                    })
                let actual = measurer.measure(range, text: source.string)
                XCTAssertEqual(actual.width.bitPattern, expected.width.bitPattern)
                XCTAssertEqual(actual.ascent.bitPattern, expected.ascent.bitPattern)
                XCTAssertEqual(actual.descent.bitPattern, expected.descent.bitPattern)
            }
            XCTAssertEqual(builds, sources.count)
        }
        check()
        check()
        for suffix in ["a", "b", "c"] {
            _ = width(String(repeating: "x", count: 4096) + suffix, in: memo, miss: 7)
        }
        check()
    }
}
