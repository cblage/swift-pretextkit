import CoreGraphics
import Foundation
import os

// MARK: - Segment Text

/// A sequence of ends relative to a single string, word or list of measured segments.
/// Only preparation holds the builder. The result retains one array of the selected width.
enum TextEnds: Sendable {
    case bytes([UInt8])
    case short([UInt16])
    case medium([UInt32])
    case wide([Int])

    struct Builder {
        private let maximum: Int
        private var bytes: [UInt8] = []
        private var short: [UInt16] = []
        private var medium: [UInt32] = []
        private var wide: [Int] = []
        private(set) var count = 0
        private(set) var last = 0

        init(count: Int, maximum: Int) {
            self.maximum = maximum
            if UInt8(exactly: maximum) != nil {
                bytes.reserveCapacity(count)
            } else if UInt16(exactly: maximum) != nil {
                short.reserveCapacity(count)
            } else if UInt32(exactly: maximum) != nil {
                medium.reserveCapacity(count)
            } else {
                wide.reserveCapacity(count)
            }
        }

        mutating func append(_ end: Int) {
            if UInt8(exactly: maximum) != nil {
                bytes.append(UInt8(end))
            } else if UInt16(exactly: maximum) != nil {
                short.append(UInt16(end))
            } else if UInt32(exactly: maximum) != nil {
                medium.append(UInt32(end))
            } else {
                wide.append(end)
            }
            count += 1
            last = end
        }

        var frozen: TextEnds {
            if !bytes.isEmpty { return .bytes(bytes) }
            if !short.isEmpty { return .short(short) }
            if !medium.isEmpty { return .medium(medium) }
            return .wide(wide)
        }
    }

    var count: Int {
        switch self {
        case .bytes(let values): return values.count
        case .short(let values): return values.count
        case .medium(let values): return values.count
        case .wide(let values): return values.count
        }
    }

    func boundary(_ index: Int) -> Int {
        if index == 0 { return 0 }
        switch self {
        case .bytes(let values): return Int(values[index - 1])
        case .short(let values): return Int(values[index - 1])
        case .medium(let values): return Int(values[index - 1])
        case .wide(let values): return values[index - 1]
        }
    }

    var bufferBytes: Int {
        switch self {
        case .bytes(let values): return preparedBufferBytes(values)
        case .short(let values): return preparedBufferBytes(values)
        case .medium(let values): return preparedBufferBytes(values)
        case .wide(let values): return preparedBufferBytes(values)
        }
    }
}

/// A single immutable spelling snapshot, without the caller's runs. The segmenter can split
/// a composed character or supply ranges that do not abut. Only a mismatch needs its own text.
struct SegmentText: Sendable {
    // NSString.copy() returns an immutable value. A mutable bridge detaches its storage,
    // so later edits to the caller's attributed string cannot change this snapshot.
    private struct ImmutableSpelling: @unchecked Sendable {
        let value: NSString

        init(_ string: String) {
            value = (string as NSString).copy() as! NSString
        }
    }

    private struct Exception: Sendable {
        let range: NSRange
        let spelling: String
    }

    struct Builder {
        private var text: SegmentText
        private var ends: TextEnds.Builder

        init(source: String, count: Int) {
            let snapshot = SegmentText(source: source)
            text = snapshot
            ends = TextEnds.Builder(count: count, maximum: snapshot.source.length)
        }

        var source: NSString { text.source }

        mutating func append(_ spelling: String, range: NSRange, breakable: Bool) {
            text.append(spelling, range: range, breakable: breakable, ends: &ends)
        }

        var frozen: SegmentText {
            var result = text
            result.ends = ends.frozen
            return result
        }
    }

    private let snapshot: ImmutableSpelling
    var source: NSString { snapshot.value }
    private var ends = TextEnds.bytes([])
    private var exceptions: [Int: Exception] = [:]
    private var graphemeEnds: [Int: TextEnds] = [:]
    private var spellingBytes: Int

    init(source string: String = "") {
        let spelling = ImmutableSpelling(string)
        snapshot = spelling
        let bytes = string.isContiguousUTF8 ? string.utf8.count : spelling.value.length * 2
        spellingBytes = bytes == 0 ? 0 : 32 + bytes
    }

    // Character equality folds canonical variants. Compare the code units in the exact range
    // used for later reconstruction, including an unpaired surrogate in a Foundation string.
    private func matches(_ text: String, from start: Int, to end: Int) -> Bool {
        var offset = start
        for unit in text.utf16 {
            guard offset < end, source.character(at: offset) == unit else { return false }
            offset += 1
        }
        return offset == end
    }

    private mutating func append(
        _ text: String, range: NSRange, breakable: Bool, ends: inout TextEnds.Builder
    ) {
        let index = ends.count
        let start = ends.last
        let valid =
            range.location >= 0 && range.length >= 0
            && range.location <= source.length && range.length <= source.length - range.location
        let end = valid ? range.location + range.length : start
        if !valid || range.location != start || !matches(text, from: start, to: end) {
            exceptions[index] = Exception(range: range, spelling: text)
            let bytes = text.utf8.count
            if bytes >= MemoryLayout<String>.size { spellingBytes += 32 + bytes }
        }
        ends.append(end)

        // A partial line can resume repeatedly inside the same word. Single-unit graphemes
        // use their index directly. Other measured words keep their exact local boundaries.
        guard breakable else { return }
        let length = text.utf16.count
        let count = text.count
        guard count != length else { return }
        var offsets = TextEnds.Builder(count: count, maximum: length)
        var offset = 0
        for character in text {
            offset += String(character).utf16.count
            offsets.append(offset)
        }
        let boundaries = offsets.frozen
        spellingBytes += boundaries.bufferBytes
        graphemeEnds[index] = boundaries
    }

    /// Once the tokens are final, their lengths can replace the per-segment ends. Exact
    /// exceptions retain the original independent boundaries and measured values.
    mutating func measurements(
        widths: [Float], kinds: [SegmentBreakKind], metrics: inout VerticalMetrics,
        memo: AttributedMeasurementMemo? = nil
    ) -> CompactMeasurements {
        guard exceptions.isEmpty else { return .direct(widths: widths, kinds: kinds) }
        return .pack(widths: widths, kinds: kinds, ends: &ends, metrics: &metrics, memo: memo)
    }

    func start(at index: Int, in measurements: CompactMeasurements) -> Int {
        if !exceptions.isEmpty, let item = exceptions[index] { return item.range.location }
        return measurements.boundary(index, ends: ends)
    }

    func length(at index: Int, in measurements: CompactMeasurements) -> Int {
        if !exceptions.isEmpty, let item = exceptions[index] { return item.range.length }
        return measurements.length(at: index, ends: ends)
    }

    func string(at index: Int, in measurements: CompactMeasurements) -> String {
        if !exceptions.isEmpty, let item = exceptions[index] { return item.spelling }
        let start = measurements.boundary(index, ends: ends)
        let length = measurements.length(at: index, ends: ends)
        return source.substring(with: NSRange(location: start, length: length))
    }

    func ownsSpelling(at index: Int) -> Bool {
        !exceptions.isEmpty && exceptions[index] != nil
    }

    func prefixLength(at index: Int, graphemes: Int, core: PreparedCore) -> Int {
        guard core.breakableWidths[index] != nil else {
            return string(at: index, in: core.measurements).prefix(graphemes).utf16.count
        }
        if !graphemeEnds.isEmpty, let offsets = graphemeEnds[index] {
            return offsets.boundary(min(graphemes, offsets.count))
        }
        if !exceptions.isEmpty, let item = exceptions[index] {
            return min(graphemes, item.spelling.utf16.count)
        }
        return min(graphemes, length(at: index, in: core.measurements))
    }

    var bufferBytes: Int {
        func tableBytes<Value>(_ table: [Int: Value]) -> Int {
            table.isEmpty ? 0 : 64 + table.capacity * MemoryLayout<(Int, Value)>.stride
        }
        return spellingBytes + ends.bufferBytes + tableBytes(exceptions) + tableBytes(graphemeEnds)
    }
}

// MARK: - Vertical Metrics

/// One measured pair for uniform text, a byte per segment for repeated pairs, or direct
/// pairs when a table would cost more or its indices would not fit in a byte.
enum VerticalMetrics: Sendable {
    typealias Pair = (ascent: Float, descent: Float)

    case uniform(Pair)
    case indexed([Pair], [UInt8])
    case inline([Pair])
    case dense([Pair])

    init(_ values: [Pair]) {
        func key(_ pair: Pair) -> UInt64 {
            UInt64(pair.ascent.bitPattern) << 32 | UInt64(pair.descent.bitPattern)
        }
        guard let first = values.first else {
            self = .dense([])
            return
        }
        let firstKey = key(first)
        guard let change = values.firstIndex(where: { key($0) != firstKey }) else {
            self = .uniform(first)
            return
        }

        var known = [firstKey: UInt8(0)]
        var pairs = [first]
        var indices = [UInt8](repeating: 0, count: values.count)
        for index in change..<values.count {
            let bits = key(values[index])
            if let slot = known[bits] {
                indices[index] = slot
            } else if let slot = UInt8(exactly: pairs.count) {
                known[bits] = slot
                pairs.append(values[index])
                indices[index] = slot
            } else {
                self = .dense(values)
                return
            }
        }
        self =
            preparedBufferBytes(pairs) + preparedBufferBytes(indices) < preparedBufferBytes(values)
            ? .indexed(pairs, indices) : .dense(values)
    }

    func pair(at index: Int, in measurements: CompactMeasurements) -> Pair {
        switch self {
        case .uniform(let pair): return pair
        case .indexed(let pairs, let indices): return pairs[Int(indices[index])]
        case .inline(let pairs): return pairs[Int(measurements[index].metric)]
        case .dense(let pairs): return pairs[index]
        }
    }

    var pairBytes: Int {
        switch self {
        case .uniform: return 0
        case .indexed(let pairs, _), .inline(let pairs), .dense(let pairs):
            return preparedBufferBytes(pairs)
        }
    }

    var indexBytes: Int {
        guard case .indexed(_, let indices) = self else { return 0 }
        return preparedBufferBytes(indices)
    }

    func scaled(by factor: Float) -> Self {
        func scale(_ pair: Pair) -> Pair {
            (pair.ascent * factor, pair.descent * factor)
        }
        switch self {
        case .uniform(let pair): return .uniform(scale(pair))
        case .indexed(let pairs, let indices): return .indexed(pairs.map(scale), indices)
        case .inline(let pairs): return .inline(pairs.map(scale))
        case .dense(let pairs): return .dense(pairs.map(scale))
        }
    }
}

// MARK: - Prepared Attributed Text

/// The prepared form of an attributed string. Thread-safe and immutable.
///
/// Segment indices are shared with `LayoutCursor` and `LayoutLineRange`;
/// `utf16Range(of:)` maps a laid-out line back onto the source string.
public struct PreparedAttributedText: @unchecked Sendable {
    /// A scale view holds these measurements directly. A materialized scale shares the text,
    /// segment indices, chunks and metric indices, and has no reference back to the prior view.
    private final class Storage: Sendable {
        let core: PreparedCore
        let text: SegmentText
        let vertical: VerticalMetrics
        let measurementBytes: Int

        var bytes: Int {
            measurementBytes + text.bufferBytes + vertical.indexBytes
                + core.measurements.sharedBytes + core.chunks.bufferBytes
        }

        init(core: PreparedCore, text: SegmentText, vertical: VerticalMetrics) {
            self.core = core
            self.text = text
            self.vertical = vertical
            let header = MemoryLayout<(PreparedCore, SegmentText, VerticalMetrics, Int)>.stride
            measurementBytes = 16 + header + core.measurementBytes + vertical.pairBytes
        }
    }

    private let storage: Storage
    let scaleFactor: Float?
    var measuredCore: PreparedCore { storage.core }
    var core: PreparedCore { materialized.core }

    // The array API materializes each requested projection once. Reflow never takes this lock.
    private struct Projections: Sendable {
        var strings: [String]?
        var starts: [Int]?
        var lengths: [Int]?
        var kinds: [SegmentBreakKind]?
        var widths: [Float]?
        var ascents: [Float]?
        var descents: [Float]?
        var materialized: Storage?
        var bytes = 0
    }

    // Keep only a nullable reference in the lock until a caller requests an array or a
    // second scale. The mutable box never leaves this lock. Only Sendable values can leave.
    private final class ProjectionBox {
        var value = Projections()
    }

    private let projections = OSAllocatedUnfairLock<ProjectionBox?>(uncheckedState: nil)

    private func withProjections<Value: Sendable>(
        _ body: @Sendable (inout Projections) -> Value
    ) -> Value {
        projections.withLock { box in
            if let box { return body(&box.value) }
            let created = ProjectionBox()
            box = created
            return body(&created.value)
        }
    }

    private init(storage: Storage, scale: Float?, sourceLength: Int) {
        self.storage = storage
        self.scaleFactor = scale
        self.sourceLength = sourceLength
    }

    init(core: PreparedCore, text: SegmentText, metrics: VerticalMetrics, sourceLength: Int) {
        self.init(
            storage: Storage(core: core, text: text, vertical: metrics),
            scale: nil, sourceLength: sourceLength)
    }

    init(
        core: PreparedCore, segments: [String], utf16Starts: [Int], utf16Lengths: [Int],
        ascents: [Float], descents: [Float], sourceLength: Int
    ) {
        var text = SegmentText.Builder(source: segments.joined(), count: segments.count)
        for i in segments.indices {
            let range = NSRange(location: utf16Starts[i], length: utf16Lengths[i])
            text.append(segments[i], range: range, breakable: core.breakableWidths[i] != nil)
        }
        let metrics = VerticalMetrics(segments.indices.map { (ascents[$0], descents[$0]) })
        self.init(core: core, text: text.frozen, metrics: metrics, sourceLength: sourceLength)
    }

    // The full palette keeps this estimate valid if every other preparation is released.
    // Aggregate readers can charge each distinct live palette once, without projecting arrays.
    var sharedPalette: AnyObject? { storage.core.measurements.palette }
    var sharedPaletteBytes: Int { storage.core.measurements.palette?.bytes ?? 0 }

    /// Estimated retained storage for this preparation alone, including requested array
    /// projections. The caller's attributed string and layout geometry are outside this estimate.
    public var estimatedStorageBytes: Int {
        ownedStorageBytes + sharedPaletteBytes
    }

    var ownedStorageBytes: Int {
        let projected = projections.withLock { box in
            guard let box else { return 0 }
            return 16 + MemoryLayout<Projections>.stride + box.value.bytes
        }
        return MemoryLayout<Self>.stride + 32 + storage.bytes + projected
    }

    /// The text of each segment, in order.
    public var segments: [String] {
        withProjections { cache in
            if let strings = cache.strings { return strings }
            let strings = storage.core.measurements.indices.map { index in
                let string = storage.text.string(at: index, in: storage.core.measurements)
                let bytes = string.utf8.count
                if bytes >= MemoryLayout<String>.size, !storage.text.ownsSpelling(at: index) {
                    cache.bytes += 32 + bytes
                }
                return string
            }
            cache.bytes += preparedBufferBytes(strings)
            cache.strings = strings
            return strings
        }
    }

    /// UTF-16 location of each segment in the source string.
    public var utf16Starts: [Int] {
        withProjections { cache in
            if let starts = cache.starts { return starts }
            let starts = storage.core.measurements.indices.map {
                storage.text.start(at: $0, in: storage.core.measurements)
            }
            cache.bytes += preparedBufferBytes(starts)
            cache.starts = starts
            return starts
        }
    }

    /// UTF-16 length of each segment.
    public var utf16Lengths: [Int] {
        withProjections { cache in
            if let lengths = cache.lengths { return lengths }
            let lengths = storage.core.measurements.indices.map {
                storage.text.length(at: $0, in: storage.core.measurements)
            }
            cache.bytes += preparedBufferBytes(lengths)
            cache.lengths = lengths
            return lengths
        }
    }

    /// Typographic ascent of each segment, from the fonts its runs carry.
    public var ascents: [Float] {
        withProjections { cache in
            if let ascents = cache.ascents { return ascents }
            let ascents = storage.core.measurements.indices.map { metrics(at: $0).ascent }
            cache.bytes += preparedBufferBytes(ascents)
            cache.ascents = ascents
            return ascents
        }
    }

    /// Typographic descent of each segment.
    public var descents: [Float] {
        withProjections { cache in
            if let descents = cache.descents { return descents }
            let descents = storage.core.measurements.indices.map { metrics(at: $0).descent }
            cache.bytes += preparedBufferBytes(descents)
            cache.descents = descents
            return descents
        }
    }

    /// UTF-16 length of the source string.
    public let sourceLength: Int

    public var segmentCount: Int { storage.core.measurements.count }
    public var isEmpty: Bool { storage.core.measurements.isEmpty }

    public var kinds: [SegmentBreakKind] {
        if case .direct(_, let kinds) = storage.core.measurements { return kinds }
        return withProjections { cache in
            if let kinds = cache.kinds { return kinds }
            let kinds = storage.core.measurements.map(\.kind)
            cache.bytes += preparedBufferBytes(kinds)
            cache.kinds = kinds
            return kinds
        }
    }

    public var widths: [Float] {
        if scaleFactor == nil, case .direct(let widths, _) = storage.core.measurements {
            return widths
        }
        return withProjections { cache in
            if let widths = cache.widths { return widths }
            let widths = storage.core.measurements.map {
                scaledMeasurement($0.width, by: scaleFactor)
            }
            cache.bytes += preparedBufferBytes(widths)
            cache.widths = widths
            return widths
        }
    }

    /// The break classification of one segment.
    public func kind(at index: Int) -> SegmentBreakKind {
        storage.core.measurements[index].kind
    }

    /// The measured width of one segment.
    public func width(at index: Int) -> Float {
        scaledMeasurement(storage.core.measurements[index].width, by: scaleFactor)
    }

    /// True when all characters of the segment are whitespace.
    public func isWhitespace(at index: Int) -> Bool {
        storage.text.string(at: index, in: storage.core.measurements).allSatisfy(\.isWhitespace)
    }

    /// The measured ascent and descent of one segment.
    public func metrics(at index: Int) -> (ascent: Float, descent: Float) {
        precondition(storage.core.measurements.indices.contains(index))
        let pair = storage.vertical.pair(at: index, in: storage.core.measurements)
        guard let scaleFactor else { return pair }
        return (pair.ascent * scaleFactor, pair.descent * scaleFactor)
    }

    /// The UTF-16 offset a cursor stands at. A cursor at or past the last
    /// segment is the end of the string.
    public func utf16Offset(of cursor: LayoutCursor) -> Int {
        guard cursor.segmentIndex < segmentCount else { return sourceLength }
        var offset = storage.text.start(at: cursor.segmentIndex, in: storage.core.measurements)
        if cursor.graphemeIndex > 0 {
            offset += storage.text.prefixLength(
                at: cursor.segmentIndex, graphemes: cursor.graphemeIndex, core: storage.core)
        }
        return offset
    }

    /// The source range a laid-out line covers, hard-break character included
    /// when the line ends on one.
    public func utf16Range(of line: LayoutLineRange) -> NSRange {
        let start = utf16Offset(of: line.start)
        let end = max(start, utf16Offset(of: line.end))
        return NSRange(location: start, length: end - start)
    }

    /// The cursor at the first segment starting at or after a UTF-16 offset.
    public func cursor(atUTF16 offset: Int) -> LayoutCursor {
        var low = 0
        var high = segmentCount
        while low < high {
            let mid = (low + high) / 2
            if storage.text.start(at: mid, in: storage.core.measurements) < offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return LayoutCursor(segmentIndex: low, graphemeIndex: 0)
    }

    /// The tallest ascent and descent among a line's segments. Zero for a
    /// line covering no segments.
    public func lineMetrics(of line: LayoutLineRange) -> (ascent: CGFloat, descent: CGFloat) {
        let first = min(line.start.segmentIndex, segmentCount)
        var last = min(line.end.segmentIndex, segmentCount)
        if line.end.graphemeIndex > 0 { last = min(last + 1, segmentCount) }
        guard first < last else { return (0, 0) }
        if case .uniform = storage.vertical {
            let pair = metrics(at: first)
            return (CGFloat(max(0, pair.ascent)), CGFloat(max(0, pair.descent)))
        }
        var ascent: Float = 0
        var descent: Float = 0
        for i in first..<last {
            let pair = metrics(at: i)
            ascent = max(ascent, pair.ascent)
            descent = max(descent, pair.descent)
        }
        return (CGFloat(ascent), CGFloat(descent))
    }
}

extension PreparedAttributedText {
    // Applying a second scale must round each first product to Float. Flatten that product once
    // so the next view keeps exactly one factor and never retains a chain of earlier views.
    private var materialized: Storage {
        guard let scaleFactor else { return storage }
        return withProjections { cache in
            if let result = cache.materialized { return result }
            let result = Storage(
                core: storage.core.scaled(by: scaleFactor, scaledWidths: cache.widths),
                text: storage.text, vertical: storage.vertical.scaled(by: scaleFactor))
            cache.bytes += result.measurementBytes
            // Flattening a shared palette separates the indices from the local exceptions.
            if storage.core.measurements.palette != nil {
                cache.bytes += result.core.measurements.sharedBytes
            }
            if case .direct(let widths, _) = result.core.measurements {
                if cache.widths != nil { cache.bytes -= preparedBufferBytes(widths) }
                cache.widths = widths
            }
            cache.materialized = result
            return result
        }
    }

    /// The same text at another scale: every width, advance, ascent, and
    /// descent multiplied by `factor` — pure arithmetic, no measuring — for
    /// a caller whose fonts scale uniformly, an interface zoom: the breaks
    /// the scaled text would take, from the prepare it already has.
    public func scaled(by factor: CGFloat) -> PreparedAttributedText {
        PreparedAttributedText(
            storage: materialized, scale: Float(factor), sourceLength: sourceLength)
    }
}
