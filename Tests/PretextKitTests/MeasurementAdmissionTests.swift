import CoreText
import Foundation
import XCTest
import os

@testable import PretextKit

#if canImport(AppKit)
    import AppKit
#endif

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

    // MARK: - Published measurements

    private static func paragraphs() -> [NSMutableAttributedString] {
        let words = [
            "a", "path", "through", "green", "fields", "under", "the", "morning",
            "sun", "beside", "two", "old", "birch", "trees", "and", "water",
        ]
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        return words.indices.map { start in
            let rotated = words.dropFirst(start) + words.prefix(start)
            let phrase = rotated.joined(separator: " ")
            return NSMutableAttributedString(
                string: Array(repeating: phrase, count: 4).joined(separator: " "),
                attributes: [NSAttributedString.Key("NSFont"): font])
        }
    }

    private static func sharedPair(_ messages: [PreparedAttributedText]) -> (Int, Int)? {
        var first: [ObjectIdentifier: Int] = [:]
        for (index, message) in messages.enumerated() {
            guard let palette = message.sharedPalette else { continue }
            let id = ObjectIdentifier(palette)
            if let other = first[id] { return (other, index) }
            first[id] = index
        }
        return nil
    }

    func testPaletteIsChargedOnceAndReleasedWithTheLastPreparation() throws {
        weak var releasedSource: NSMutableAttributedString?
        weak var releasedMemo: Memo?
        weak var palette: AnyObject?
        try autoreleasepool {
            let pair = try autoreleasepool { () throws -> [(PreparedAttributedText, String)] in
                let memo = Memo(workerByteLimit: 256 << 20)
                releasedMemo = memo
                let sources = Self.paragraphs()
                let messages = sources.map { source in
                    prepareAttributed(
                        source, measurer: AttributedSegmentMeasurer(source: source, memo: memo))
                }
                let (a, b) = try XCTUnwrap(Self.sharedPair(messages))
                XCTAssertFalse(sources[a] === sources[b])
                XCTAssertNotEqual(sources[a].string, sources[b].string)
                palette = messages[a].sharedPalette
                XCTAssertTrue(messages[b].sharedPalette === palette)
                XCTAssertGreaterThan(messages[a].sharedPaletteBytes, 0)
                XCTAssertEqual(messages[a].sharedPaletteBytes, messages[b].sharedPaletteBytes)

                var unique: [ObjectIdentifier: Int] = [:]
                var owned = 0
                var standalone = 0
                for (source, message) in zip(sources, messages) {
                    let local = prepareAttributed(
                        source,
                        measurer: AttributedSegmentMeasurer(
                            source: source, memo: Memo(workerByteLimit: 0)))
                    XCTAssertNil(local.sharedPalette)
                    XCTAssertEqual(local.sharedPaletteBytes, 0)
                    XCTAssertEqual(local.ownedStorageBytes, local.estimatedStorageBytes)
                    let cold = message.estimatedStorageBytes
                    XCTAssertEqual(Reading(message), Reading(local))
                    XCTAssertEqual(message.estimatedStorageBytes, cold)
                    standalone += local.estimatedStorageBytes
                    owned += message.ownedStorageBytes
                    XCTAssertEqual(
                        message.estimatedStorageBytes,
                        message.ownedStorageBytes + message.sharedPaletteBytes)
                    if let owner = message.sharedPalette {
                        unique[ObjectIdentifier(owner)] = message.sharedPaletteBytes
                    }
                }
                XCTAssertLessThan(owned + unique.values.reduce(0, +), standalone)
                releasedSource = sources[a]
                let result = [a, b].map { (messages[$0], sources[$0].string) }
                sources[a].mutableString.setString("edited")
                sources[b].mutableString.setString("")
                return result
            }
            XCTAssertNil(releasedSource)
            XCTAssertNil(releasedMemo)
            XCTAssertNotNil(palette)
            let first = pair[0].0
            let other = pair[1].0
            let cold = other.estimatedStorageBytes
            let original = first.ownedStorageBytes
            let zoom = first.scaled(by: 1.3)
            let twice = zoom.scaled(by: 1.1)
            let expected = (0..<first.segmentCount).map {
                ((first.width(at: $0) * 1.3) * 1.1).bitPattern
            }
            XCTAssertEqual(twice.widths.map(\.bitPattern), expected)
            XCTAssertEqual(first.ownedStorageBytes, original)
            XCTAssertEqual(first.segments.joined(), pair[0].1)
            XCTAssertGreaterThan(first.ownedStorageBytes, original)
            XCTAssertEqual(other.estimatedStorageBytes, cold)
            XCTAssertEqual(other.segments.joined(), pair[1].1)
            XCTAssertTrue(first.sharedPalette === other.sharedPalette)
        }
        XCTAssertNil(palette)
    }

    private struct Reading: Sendable, Equatable {
        let widths: [UInt32]
        let ascents: [UInt32]
        let descents: [UInt32]
        let kinds: [SegmentBreakKind]
        let offsets: [Int]
        let end: LayoutCursor?
        let bounds: LineWidthBounds?

        init(_ text: PreparedAttributedText) {
            let indices = 0..<text.segmentCount
            widths = indices.map { text.width(at: $0).bitPattern }
            let metrics = indices.map { text.metrics(at: $0) }
            ascents = metrics.map { $0.ascent.bitPattern }
            descents = metrics.map { $0.descent.bitPattern }
            kinds = indices.map { text.kind(at: $0) }
            offsets = (0...text.segmentCount).map {
                text.utf16Offset(of: LayoutCursor(segmentIndex: $0, graphemeIndex: 0))
            }
            let line = layoutNextLine(text, start: .start, maxWidth: 113)
            end = line?.end
            bounds = line?.bounds
        }
    }

    private struct Observations: Sendable {
        let expected: [Reading]
        let actual: [Int: [Reading]]
        let misses: [Float]
        let entered: Bool
        let storageUnchanged: Bool
    }

    private static func readAcrossRotation() -> Observations? {
        let sources = paragraphs()
        let messages = sources.map { prepareAttributed($0) }
        guard let (a, b) = sharedPair(messages) else { return nil }
        let readers = [messages[a], messages[b]]
        let bytes = readers.map(\.estimatedStorageBytes)
        let expected = [a, b].map { index in
            let source = sources[index]
            return Reading(
                prepareAttributed(
                    source,
                    measurer: AttributedSegmentMeasurer(
                        source: source, memo: Memo(workerByteLimit: 0))))
        }
        // Only private threads wait. The writer stays inside prepare until each reader finishes
        // its first walk, then rotates both first-use generations before the second walk.
        let preparing = DispatchGroup()
        let observed = DispatchGroup()
        let rotated = DispatchGroup()
        let finished = DispatchGroup()
        let results = OSAllocatedUnfairLock(initialState: [Int: [Reading]]())
        preparing.enter()
        rotated.enter()
        for (index, text) in readers.enumerated() {
            observed.enter()
            finished.enter()
            Thread.detachNewThread {
                preparing.wait()
                let first = Reading(text)
                observed.leave()
                rotated.wait()
                let second = Reading(text)
                results.withLock { $0[index] = [first, second] }
                finished.leave()
            }
        }
        let next = NSAttributedString(string: "fresh glyphs outside the vocabulary \u{FFFC}")
        var entered = false
        _ = prepareAttributed(next) { _ in
            if !entered {
                entered = true
                preparing.leave()
                observed.wait()
            }
            return AttachmentMetrics(width: 31, ascent: 20, descent: 6)
        }
        if !entered { preparing.leave() }
        let memo = Memo.current
        func probe(_ key: String, _ miss: Float) -> Float {
            memo.measure(key, style: .init(font: nil, kern: nil)) {
                .init(width: miss, ascent: 1, descent: 1)
            }.width
        }
        let first = probe("rotation probe", 1)
        for key in ["x", "y"] {
            _ = probe(String(repeating: key, count: attributedMeasurementCacheByteLimit / 2048), 0)
        }
        let second = probe("rotation probe", 2)
        rotated.leave()
        finished.wait()
        return Observations(
            expected: expected, actual: results.withLock { $0 }, misses: [first, second],
            entered: entered, storageUnchanged: bytes == readers.map(\.estimatedStorageBytes))
    }

    func testConcurrentPublicReadsDuringPreparationAndAfterRotation() async throws {
        let result: Observations? = await withCheckedContinuation { completed in
            Thread.detachNewThread { completed.resume(returning: Self.readAcrossRotation()) }
        }
        let reads = try XCTUnwrap(result, "Two different public preparations must share a palette")
        XCTAssertTrue(reads.entered)
        XCTAssertEqual(reads.misses, [1, 2])
        XCTAssertTrue(reads.storageUnchanged)
        XCTAssertEqual(reads.actual.count, reads.expected.count)
        for (index, expected) in reads.expected.enumerated() {
            XCTAssertEqual(reads.actual[index], [expected, expected])
        }
    }

    // MARK: - Compact representation, ownership and rare cases

    private final class MutableBackingAttributedString: NSMutableAttributedString {
        let backing: NSMutableString
        private let attrs: [NSAttributedString.Key: Any]

        init(string: String, attributes: [NSAttributedString.Key: Any]) {
            backing = NSMutableString(string: string)
            attrs = attributes
            super.init()
        }

        required init?(coder: NSCoder) { fatalError("unused") }

        #if canImport(AppKit)
            required convenience init?(
                pasteboardPropertyList value: Any, ofType type: NSPasteboard.PasteboardType
            ) {
                fatalError("unused")
            }
        #endif

        override var string: String { backing as String }
        override var mutableString: NSMutableString { backing }
        override var length: Int { backing.length }

        override func attributes(
            at location: Int, effectiveRange range: NSRangePointer?
        ) -> [NSAttributedString.Key: Any] {
            range?.pointee = NSRange(location: 0, length: backing.length)
            return attrs
        }

        override func replaceCharacters(in range: NSRange, with str: String) {
            backing.replaceCharacters(in: range, with: str)
        }

        override func setAttributes(_ attrs: [NSAttributedString.Key: Any]?, range: NSRange) {}
    }

    func testCompactStorageRepresentationAndSizeBounds() throws {
        XCTAssertEqual(MemoryLayout<PreparedAttributedText>.stride, 8)
        XCTAssertEqual(MemoryLayout<CompactAttributedHeader>.stride, 64)

        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)

        // Empty text uses compact storage with no extras and survives scaling.
        let empty = prepareAttributed(NSAttributedString(string: ""))
        XCTAssertTrue(empty.usesCompactStorage)
        XCTAssertFalse(empty.hasCompactExtras)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.sourceLength, 0)
        XCTAssertEqual(empty.segments, [])
        XCTAssertEqual(empty.kinds, [])
        XCTAssertEqual(empty.widths, [])
        let scaledEmpty = empty.scaled(by: 1.5).scaled(by: 0.75)
        XCTAssertTrue(scaledEmpty.isEmpty)
        XCTAssertEqual(scaledEmpty.sourceLength, 0)

        // Short (<8 segments), exact group-8 (8), and multi-group (9) stay compact without extras.
        for sample in ["go go", "go go go go ", "go go go go go"] {
            let source = NSAttributedString(string: sample, attributes: [fontKey: font])
            let prepared = prepareAttributed(
                source,
                measurer: AttributedSegmentMeasurer(source: source, memo: Memo(workerByteLimit: 0)))
            XCTAssertTrue(prepared.usesCompactStorage)
            XCTAssertFalse(prepared.hasCompactExtras)
            XCTAssertEqual(prepared.sourceLength, source.length)
            XCTAssertEqual(prepared.segments.joined(), sample)
            var offset = 0
            for index in 0..<prepared.segmentCount {
                XCTAssertEqual(
                    prepared.utf16Offset(of: LayoutCursor(segmentIndex: index, graphemeIndex: 0)),
                    offset)
                offset += prepared.utf16Lengths[index]
            }
            XCTAssertEqual(offset, source.length)
            let lastOffset = prepared.utf16Offset(
                of: LayoutCursor(segmentIndex: prepared.segmentCount, graphemeIndex: 0))
            XCTAssertEqual(lastOffset, source.length)
        }

        // Ordinary shared messages fit in one compact allocation smaller than local tables.
        let memo = Memo(workerByteLimit: 256 << 20)
        let sources = Self.paragraphs()
        let messages = sources.map { source in
            prepareAttributed(
                source, measurer: AttributedSegmentMeasurer(source: source, memo: memo))
        }
        let (a, _) = try XCTUnwrap(Self.sharedPair(messages))
        let shared = messages[a]
        let local = prepareAttributed(
            sources[a],
            measurer: AttributedSegmentMeasurer(
                source: sources[a], memo: Memo(workerByteLimit: 0)))
        XCTAssertTrue(shared.usesCompactStorage)
        XCTAssertFalse(shared.hasCompactExtras)
        XCTAssertTrue(local.usesCompactStorage)
        XCTAssertFalse(local.hasCompactExtras)
        XCTAssertLessThan(shared.storageAllocationBytes, local.storageAllocationBytes)
        XCTAssertLessThan(shared.ownedStorageBytes, local.ownedStorageBytes)
        XCTAssertEqual(Reading(shared), Reading(local))
    }

    func testSpellingOwnershipSharesImmutableSourcesAndIsolatesMutableCallers() {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let font = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        let body = String(repeating: "swift ownership ", count: 8)

        // 1. Immutable NSAttributedString backed by a native Swift String shares its storage.
        weak var releasedSwiftSource: NSAttributedString?
        let swiftPrepared: PreparedAttributedText = autoreleasepool {
            let source = NSAttributedString(string: body, attributes: [fontKey: font])
            releasedSwiftSource = source
            return prepareAttributed(
                source,
                measurer: AttributedSegmentMeasurer(source: source, memo: Memo(workerByteLimit: 0)))
        }
        XCTAssertNil(releasedSwiftSource)
        XCTAssertTrue(swiftPrepared.spellingSnapshot === (body as NSString))
        XCTAssertEqual(swiftPrepared.segments.joined(), body)

        // 2. Immutable Foundation-backed NSAttributedString makes no second spelling copy.
        weak var releasedCFSource: NSAttributedString?
        let expectedBridged: NSString
        let cfPrepared: PreparedAttributedText
        (cfPrepared, expectedBridged) = autoreleasepool {
            let foundation = NSMutableString(string: body).copy() as! NSString
            let attrs = [kCTFontAttributeName: font] as CFDictionary
            let cf = CFAttributedStringCreate(
                kCFAllocatorDefault, foundation as CFString, attrs)!
            let source = cf as NSAttributedString
            releasedCFSource = source
            let bridged = source.string as NSString
            let prepared = prepareAttributed(
                source,
                measurer: AttributedSegmentMeasurer(source: source, memo: Memo(workerByteLimit: 0)))
            return (prepared, bridged)
        }
        XCTAssertNil(releasedCFSource)
        XCTAssertTrue(cfPrepared.spellingSnapshot === expectedBridged)
        XCTAssertEqual(cfPrepared.segments.joined(), body)

        // 3. Mutable NSMutableAttributedString detaches its spelling snapshot and is not retained.
        weak var releasedMutable: NSMutableAttributedString?
        let mutablePrepared: PreparedAttributedText = autoreleasepool {
            let mutable = NSMutableAttributedString(string: body, attributes: [fontKey: font])
            releasedMutable = mutable
            let prepared = prepareAttributed(
                mutable,
                measurer: AttributedSegmentMeasurer(
                    source: mutable, memo: Memo(workerByteLimit: 0)))
            XCTAssertFalse(prepared.spellingSnapshot === mutable.mutableString)
            mutable.mutableString.setString("mutated")
            return prepared
        }
        XCTAssertNil(releasedMutable)
        XCTAssertEqual(mutablePrepared.spellingSnapshot as String, body)
        XCTAssertEqual(mutablePrepared.segments.joined(), body)

        // 4. Custom mutable subclass (RenderAttributedString shape) stays isolated and unretained.
        weak var releasedSubclass: MutableBackingAttributedString?
        let subclassPrepared: PreparedAttributedText = autoreleasepool {
            let custom = MutableBackingAttributedString(string: body, attributes: [fontKey: font])
            releasedSubclass = custom
            let prepared = prepareAttributed(
                custom,
                measurer: AttributedSegmentMeasurer(
                    source: custom, memo: Memo(workerByteLimit: 0)))
            XCTAssertFalse(prepared.spellingSnapshot === custom.backing)
            custom.replaceCharacters(in: NSRange(location: 0, length: custom.length), with: "gone")
            return prepared
        }
        XCTAssertNil(releasedSubclass)
        XCTAssertEqual(subclassPrepared.spellingSnapshot as String, body)
        XCTAssertEqual(subclassPrepared.segments.joined(), body)
    }

    func testCompactStorageRareExtrasAndFallbacksPreserveExactSemantics() throws {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let bodyFont = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        let largeFont = CTFontCreateWithName("Menlo" as CFString, 22, nil)

        func measureCT(_ string: String, _ font: CTFont) -> (
            width: Float, ascent: Float, descent: Float
        ) {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: string, attributes: [fontKey: font])
                    as CFAttributedString)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return (Float(width), Float(ascent), Float(descent))
        }

        // Mixed fonts, internal hard breaks, soft hyphen in alternate font, and breakable word.
        let longWord = String(repeating: "e\u{301}wé", count: 12)
        let expectedPieces: [(String, SegmentBreakKind)] = [
            ("alpha", .text), ("\n", .hardBreak), ("beta", .text), ("\n", .hardBreak),
            ("\n", .hardBreak), ("alpha", .text), ("\n", .hardBreak), ("beta", .text),
            ("\n", .hardBreak), ("\n", .hardBreak), ("hy", .text), ("\u{AD}", .softHyphen),
            ("phen", .text), (" ", .preservedSpace), (longWord, .text),
        ]
        let rich = NSMutableAttributedString(
            string: expectedPieces.map(\.0).joined(), attributes: [fontKey: bodyFont])
        let shyRange = (rich.string as NSString).range(of: "\u{AD}")
        rich.addAttribute(fontKey, value: largeFont, range: shyRange)
        let betaRange = (rich.string as NSString).range(of: "beta")
        rich.addAttribute(fontKey, value: largeFont, range: betaRange)

        let compact = prepareAttributed(
            rich,
            measurer: AttributedSegmentMeasurer(
                source: rich, memo: Memo(workerByteLimit: 256 << 20)))
        XCTAssertTrue(compact.usesCompactStorage)
        XCTAssertTrue(compact.hasCompactExtras)

        // Independent exact expectations from direct CoreText bounds and a full-storage reference.
        let defaultHyphen = measureCT("-", bodyFont).width
        let overrideHyphen = measureCT("-", largeFont).width
        XCTAssertNotEqual(defaultHyphen.bitPattern, overrideHyphen.bitPattern)
        var expectedStarts: [Int] = []
        var expectedLengths: [Int] = []
        var expectedWidths: [Float] = []
        var expectedFitAdvances: [Float] = []
        var expectedAscents: [Float] = []
        var expectedDescents: [Float] = []
        var cursorOffset = 0
        for (index, piece) in expectedPieces.enumerated() {
            let len = piece.0.utf16.count
            expectedStarts.append(cursorOffset)
            expectedLengths.append(len)
            cursorOffset += len
            let font = (index == 2 || index == 11) ? largeFont : bodyFont
            switch piece.1 {
            case .hardBreak:
                let m = measureCT(" ", font)
                expectedWidths.append(0)
                expectedFitAdvances.append(0)
                expectedAscents.append(m.ascent)
                expectedDescents.append(m.descent)
            case .softHyphen:
                let m = measureCT("-", font)
                expectedWidths.append(0)
                expectedFitAdvances.append(m.width)
                expectedAscents.append(m.ascent)
                expectedDescents.append(m.descent)
            case .preservedSpace:
                let m = measureCT(piece.0, font)
                expectedWidths.append(m.width)
                expectedFitAdvances.append(0)
                expectedAscents.append(m.ascent)
                expectedDescents.append(m.descent)
            default:
                let m = measureCT(piece.0, font)
                expectedWidths.append(m.width)
                expectedFitAdvances.append(m.width)
                expectedAscents.append(m.ascent)
                expectedDescents.append(m.descent)
            }
        }
        let expectedChunks: [[Int]] = [
            [0, 1, 2], [2, 3, 4], [4, 4, 5], [5, 6, 7], [7, 8, 9], [9, 9, 10], [10, 15, 15],
        ]
        var expectedBreakable = [ContiguousArray<Float>?](
            repeating: nil, count: expectedPieces.count)
        expectedBreakable[14] = ContiguousArray(
            longWord.map { measureCT(String($0), bodyFont).width })
        let fullReference = PreparedAttributedText(
            core: PreparedCore(
                widths: expectedWidths, lineEndFitAdvances: expectedFitAdvances,
                lineEndPaintAdvances: expectedFitAdvances, kinds: expectedPieces.map(\.1),
                simpleLineWalkFastPath: false, breakableWidths: expectedBreakable,
                discretionaryHyphenWidth: defaultHyphen,
                tabStopAdvance: measureCT(" ", bodyFont).width * 8,
                chunks: expectedChunks.map {
                    PreparedLineChunk(
                        startSegmentIndex: $0[0], endSegmentIndex: $0[1],
                        consumedEndSegmentIndex: $0[2])
                }),
            segments: expectedPieces.map(\.0), utf16Starts: expectedStarts,
            utf16Lengths: expectedLengths, ascents: expectedAscents, descents: expectedDescents,
            sourceLength: cursorOffset)
        XCTAssertFalse(fullReference.usesCompactStorage)

        XCTAssertEqual(compact.segments, expectedPieces.map(\.0))
        XCTAssertEqual(compact.kinds, expectedPieces.map(\.1))
        XCTAssertEqual(compact.utf16Starts, expectedStarts)
        XCTAssertEqual(compact.utf16Lengths, expectedLengths)
        XCTAssertEqual(compact.widths.map(\.bitPattern), expectedWidths.map(\.bitPattern))
        XCTAssertEqual(compact.ascents.map(\.bitPattern), expectedAscents.map(\.bitPattern))
        XCTAssertEqual(compact.descents.map(\.bitPattern), expectedDescents.map(\.bitPattern))
        XCTAssertEqual(
            compact.core.chunks.map {
                [$0.startSegmentIndex, $0.endSegmentIndex, $0.consumedEndSegmentIndex]
            },
            expectedChunks)
        XCTAssertEqual(compact.core.discretionaryHyphenWidth.bitPattern, defaultHyphen.bitPattern)
        XCTAssertEqual(compact.core.fitAdvance(at: 11).bitPattern, overrideHyphen.bitPattern)
        XCTAssertEqual(
            compact.core.lineEndFitAdvances.map(\.bitPattern),
            expectedFitAdvances.map(\.bitPattern))
        XCTAssertEqual(Reading(compact), Reading(fullReference))
        XCTAssertEqual(
            Reading(compact.scaled(by: 1.3).scaled(by: 1.1)),
            Reading(fullReference.scaled(by: 1.3).scaled(by: 1.1)))
        XCTAssertEqual(
            compact.scaled(by: 1.3).scaled(by: 1.1).widths.map(\.bitPattern),
            expectedWidths.map { (($0 * 1.3) * 1.1).bitPattern })
        XCTAssertEqual(
            compact.scaled(by: 1.3).scaled(by: 1.1).ascents.map(\.bitPattern),
            expectedAscents.map { (($0 * 1.3) * 1.1).bitPattern })

        // Verify multi-unit grapheme breaking inside the overlong word against exact UTF-16 ranges.
        let wordStart = expectedStarts[14]
        var graphemePos = LayoutCursor(segmentIndex: 14, graphemeIndex: 0)
        var expectedGraphemeOffset = wordStart
        for (gi, expectedChar) in ["e\u{301}", "w", "é"].enumerated() {
            let line = try XCTUnwrap(layoutNextLine(compact, start: graphemePos, maxWidth: 1))
            let utf16Len = expectedChar.utf16.count
            XCTAssertEqual(line.start, LayoutCursor(segmentIndex: 14, graphemeIndex: gi))
            XCTAssertEqual(line.end, LayoutCursor(segmentIndex: 14, graphemeIndex: gi + 1))
            XCTAssertEqual(
                compact.utf16Range(of: line),
                NSRange(location: expectedGraphemeOffset, length: utf16Len))
            XCTAssertEqual(
                Float(line.width).bitPattern, measureCT(expectedChar, bodyFont).width.bitPattern)
            expectedGraphemeOffset += utf16Len
            graphemePos = line.end
        }

        // Negative scale preserves the sign of zero line-end advances with and without extras.
        let negZero = compact.scaled(by: -1).scaled(by: 1)
        let breakIndex = try XCTUnwrap(compact.kinds.firstIndex(of: .hardBreak))
        XCTAssertEqual(
            negZero.core.fitAdvance(at: breakIndex).bitPattern, (-Float.zero).bitPattern)
        let plain = prepareAttributed(
            NSAttributedString(string: "a b", attributes: [fontKey: bodyFont]))
        XCTAssertTrue(plain.usesCompactStorage)
        XCTAssertFalse(plain.hasCompactExtras)
        XCTAssertEqual(
            plain.scaled(by: -1).scaled(by: 1).core.fitAdvance(at: 1).bitPattern,
            (-Float.zero).bitPattern)

        // Mixed-script Unicode stays compact, matches per-segment metrics, and counts UTF-8 bytes.
        let unicodePieces = ["漢", "字", "🦊", "é", " "]
        let unicode = String(repeating: unicodePieces.joined(), count: 12)
        let unicodePrepared = prepareAttributed(
            NSAttributedString(string: unicode, attributes: [fontKey: bodyFont]))
        let unicodeMetrics = unicodePieces.map { measureCT($0, bodyFont) }
        let unicodeKeys = Set(
            unicodeMetrics.map {
                UInt64($0.ascent.bitPattern) << 32 | UInt64($0.descent.bitPattern)
            })
        XCTAssertTrue(unicodePrepared.usesCompactStorage)
        XCTAssertEqual(unicodePrepared.hasCompactExtras, unicodeKeys.count > 1)
        XCTAssertEqual(unicodePrepared.segmentCount, unicodePieces.count * 12)
        for index in 0..<unicodePrepared.segmentCount {
            let expected = unicodeMetrics[index % unicodePieces.count]
            let actual = unicodePrepared.metrics(at: index)
            XCTAssertEqual(actual.ascent.bitPattern, expected.ascent.bitPattern)
            XCTAssertEqual(actual.descent.bitPattern, expected.descent.bitPattern)
        }
        XCTAssertGreaterThanOrEqual(unicodePrepared.ownedStorageBytes, 32 + unicode.utf8.count)
        XCTAssertEqual(unicodePrepared.segments.joined(), unicode)

        // Truly uniform non-ASCII text covered by Helvetica stays compact without extras.
        let accented = String(repeating: "café ", count: 12)
        let accentedWord = measureCT("café", bodyFont)
        let accentedSpace = measureCT(" ", bodyFont)
        XCTAssertGreaterThan(accented.utf8.count, (accented as NSString).length)
        XCTAssertEqual(accentedWord.ascent.bitPattern, accentedSpace.ascent.bitPattern)
        XCTAssertEqual(accentedWord.descent.bitPattern, accentedSpace.descent.bitPattern)
        let accentedPrepared = prepareAttributed(
            NSAttributedString(string: accented, attributes: [fontKey: bodyFont]))
        XCTAssertTrue(accentedPrepared.usesCompactStorage)
        XCTAssertFalse(accentedPrepared.hasCompactExtras)
        XCTAssertGreaterThanOrEqual(accentedPrepared.ownedStorageBytes, 32 + accented.utf8.count)
        XCTAssertEqual(accentedPrepared.segments.joined(), accented)

        // High-diversity (>256 distinct widths) falls back to FullStorage with exact values.
        let manyCount = 300
        let manySource = NSAttributedString(
            string: String(repeating: "\u{FFFC}", count: manyCount),
            attributes: [fontKey: bodyFont])
        let many = prepareAttributed(manySource) { index in
            AttachmentMetrics(width: CGFloat(index + 1) + 0.125, ascent: 18, descent: 4)
        }
        XCTAssertFalse(many.usesCompactStorage)
        XCTAssertEqual(many.segmentCount, manyCount)
        XCTAssertEqual(many.widths, (0..<manyCount).map { Float($0 + 1) + 0.125 })
        XCTAssertEqual(
            many.scaled(by: 1.3).scaled(by: 1.1).widths.map(\.bitPattern),
            (0..<manyCount).map { (((Float($0 + 1) + 0.125) * 1.3) * 1.1).bitPattern })

        // Noncontiguous range exception falls back to FullStorage and preserves exact ranges.
        let core = PreparedCore(
            widths: [10, 12], lineEndFitAdvances: [10, 12], lineEndPaintAdvances: [10, 12],
            kinds: [.text, .text], simpleLineWalkFastPath: true,
            breakableWidths: [nil, nil], discretionaryHyphenWidth: 0, tabStopAdvance: 0,
            chunks: [
                PreparedLineChunk(
                    startSegmentIndex: 0, endSegmentIndex: 2, consumedEndSegmentIndex: 2)
            ])
        let excepted = PreparedAttributedText(
            core: core, segments: ["ab", "cd"], utf16Starts: [0, 5], utf16Lengths: [2, 2],
            ascents: [12, 12], descents: [3, 3], sourceLength: 7)
        XCTAssertFalse(excepted.usesCompactStorage)
        XCTAssertEqual(excepted.utf16Starts, [0, 5])
        XCTAssertEqual(excepted.utf16Lengths, [2, 2])
        XCTAssertEqual(excepted.segments, ["ab", "cd"])
        XCTAssertEqual(excepted.sourceLength, 7)
    }

    func testScaledViewChargesRetainedBaseProjectionsOnCompactAndFullStorage() {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let font = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        let compactBody = Array(repeating: "alpha beta gamma delta", count: 8).joined(
            separator: " ")
        let compactSource = NSAttributedString(string: compactBody, attributes: [fontKey: font])
        let fullSource = NSAttributedString(
            string: String(repeating: "\u{FFFC}", count: 300), attributes: [fontKey: font])

        func makeNative(compact: Bool) -> PreparedAttributedText {
            if compact {
                let text = prepareAttributed(
                    compactSource,
                    measurer: AttributedSegmentMeasurer(
                        source: compactSource, memo: Memo(workerByteLimit: 0)))
                XCTAssertTrue(text.usesCompactStorage)
                return text
            }
            let text = prepareAttributed(fullSource) { index in
                AttachmentMetrics(width: CGFloat(index + 1) + 0.125, ascent: 16, descent: 4)
            }
            XCTAssertFalse(text.usesCompactStorage)
            return text
        }

        for compact in [true, false] {
            // 1. Native projections created AFTER the scaled view are charged once by that view,
            // while scaled projections remain independent and leave the native estimate unchanged.
            let native = makeNative(compact: compact)
            let nativeCold = native.ownedStorageBytes
            let afterView = native.scaled(by: 1.3)
            let afterCold = afterView.ownedStorageBytes
            _ = afterView.utf16Starts
            let childDelta = afterView.ownedStorageBytes - afterCold
            XCTAssertGreaterThanOrEqual(childDelta, native.segmentCount * MemoryLayout<Int>.stride)
            XCTAssertEqual(native.ownedStorageBytes, nativeCold)

            _ = native.segments
            _ = native.utf16Starts
            let baseDelta = native.ownedStorageBytes - nativeCold
            XCTAssertGreaterThanOrEqual(
                baseDelta,
                native.segmentCount * (MemoryLayout<String>.stride + MemoryLayout<Int>.stride))
            XCTAssertEqual(afterView.ownedStorageBytes, afterCold + childDelta + baseDelta)
            XCTAssertEqual(
                afterView.estimatedStorageBytes,
                afterView.ownedStorageBytes + afterView.sharedPaletteBytes)

            // 2. Native projections created BEFORE the scaled view stay charged after the native
            // handle is released, and a second scale flattens onto a fresh unprojected base.
            let survived:
                (view: PreparedAttributedText, bytes: Int, coldBase: Int, baseDelta: Int) =
                    autoreleasepool {
                        let owned = makeNative(compact: compact)
                        let cold = owned.ownedStorageBytes
                        _ = owned.segments
                        _ = owned.utf16Starts
                        let delta = owned.ownedStorageBytes - cold
                        XCTAssertGreaterThan(delta, 0)
                        let scaled = owned.scaled(by: 1.3)
                        let bytes = scaled.ownedStorageBytes
                        XCTAssertGreaterThanOrEqual(bytes, cold + delta)
                        return (scaled, bytes, cold, delta)
                    }
            XCTAssertEqual(survived.view.ownedStorageBytes, survived.bytes)
            _ = survived.view.utf16Lengths
            let lengthsDelta = survived.view.ownedStorageBytes - survived.bytes
            XCTAssertGreaterThanOrEqual(
                lengthsDelta, survived.view.segmentCount * MemoryLayout<Int>.stride)
            let twice = survived.view.scaled(by: 1.1)
            XCTAssertLessThan(twice.ownedStorageBytes, survived.view.ownedStorageBytes)
            XCTAssertGreaterThanOrEqual(twice.ownedStorageBytes, survived.coldBase)
        }
    }

    func testCompactSuccessiveScaleFlattensPaletteAndReleasesOriginal() throws {
        weak var palette: AnyObject?
        let twice: PreparedAttributedText
        let expectedWidths: [UInt32]
        let expectedText: String
        (twice, expectedWidths, expectedText) = try autoreleasepool {
            let memo = Memo(workerByteLimit: 256 << 20)
            let sources = Self.paragraphs()
            let messages = sources.map { source in
                prepareAttributed(
                    source, measurer: AttributedSegmentMeasurer(source: source, memo: memo))
            }
            let (a, _) = try XCTUnwrap(Self.sharedPair(messages))
            let original = messages[a]
            palette = original.sharedPalette
            XCTAssertNotNil(palette)
            let originalBytes = original.ownedStorageBytes
            let zoom = original.scaled(by: 1.3)
            XCTAssertTrue(zoom.sharedPalette === palette)
            XCTAssertEqual(original.ownedStorageBytes, originalBytes)
            let zoomBefore = zoom.ownedStorageBytes
            let flattened = zoom.scaled(by: 1.1)
            XCTAssertGreaterThan(zoom.ownedStorageBytes, zoomBefore)
            XCTAssertEqual(original.ownedStorageBytes, originalBytes)
            XCTAssertNil(flattened.sharedPalette)
            XCTAssertTrue(flattened.usesCompactStorage)
            let widths = (0..<original.segmentCount).map {
                ((original.width(at: $0) * 1.3) * 1.1).bitPattern
            }
            return (flattened, widths, sources[a].string)
        }
        XCTAssertNil(palette)
        XCTAssertEqual(twice.widths.map(\.bitPattern), expectedWidths)
        XCTAssertEqual(twice.segments.joined(), expectedText)
    }
}
