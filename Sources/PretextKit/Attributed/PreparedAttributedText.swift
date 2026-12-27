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

    private final class Rare: Sendable {
        let exceptions: [Int: Exception]
        let graphemeEnds: [Int: TextEnds]
        let extraSpellingBytes: Int

        init(
            exceptions: [Int: Exception],
            graphemeEnds: [Int: TextEnds],
            extraSpellingBytes: Int
        ) {
            self.exceptions = exceptions
            self.graphemeEnds = graphemeEnds
            self.extraSpellingBytes = extraSpellingBytes
        }

        var bufferBytes: Int {
            func tableBytes<Value>(_ table: [Int: Value]) -> Int {
                table.isEmpty ? 0 : 64 + table.capacity * MemoryLayout<(Int, Value)>.stride
            }
            return 16 + MemoryLayout<([Int: Exception], [Int: TextEnds], Int)>.stride
                + extraSpellingBytes + tableBytes(exceptions) + tableBytes(graphemeEnds)
        }
    }

    struct Builder {
        private var text: SegmentText
        private var ends: TextEnds.Builder
        private var exceptions: [Int: Exception] = [:]
        private var graphemeEnds: [Int: TextEnds] = [:]
        private var extraSpellingBytes = 0

        init(source: String, count: Int) {
            let snapshot = SegmentText(source: source)
            text = snapshot
            ends = TextEnds.Builder(count: count, maximum: snapshot.source.length)
        }

        var source: NSString { text.source }

        mutating func append(_ spelling: String, range: NSRange, breakable: Bool) {
            let index = ends.count
            let start = ends.last
            let valid =
                range.location >= 0 && range.length >= 0
                && range.location <= text.source.length
                && range.length <= text.source.length - range.location
            let end = valid ? range.location + range.length : start
            if !valid || range.location != start || !text.matches(spelling, from: start, to: end) {
                exceptions[index] = Exception(range: range, spelling: spelling)
                let bytes = spelling.utf8.count
                if bytes >= MemoryLayout<String>.size { extraSpellingBytes += 32 + bytes }
            }
            ends.append(end)

            // A partial line can resume repeatedly inside the same word. Single-unit graphemes
            // use their index directly. Other measured words keep their exact local boundaries.
            guard breakable else { return }
            let length = spelling.utf16.count
            let count = spelling.count
            guard count != length else { return }
            var offsets = TextEnds.Builder(count: count, maximum: length)
            var offset = 0
            for character in spelling {
                offset += String(character).utf16.count
                offsets.append(offset)
            }
            let boundaries = offsets.frozen
            extraSpellingBytes += boundaries.bufferBytes
            graphemeEnds[index] = boundaries
        }

        var frozen: SegmentText {
            var result = text
            result.ends = ends.frozen
            if !exceptions.isEmpty || !graphemeEnds.isEmpty {
                result.rare = Rare(
                    exceptions: exceptions, graphemeEnds: graphemeEnds,
                    extraSpellingBytes: extraSpellingBytes)
            }
            return result
        }
    }

    private let snapshot: ImmutableSpelling
    var source: NSString { snapshot.value }
    var ends = TextEnds.bytes([])
    let sourceIsContiguousUTF8: Bool
    let sourceMatchesUTF8: Bool
    private var rare: Rare?

    var hasExceptions: Bool { !(rare?.exceptions.isEmpty ?? true) }
    var graphemeEndsTable: [Int: TextEnds] { rare?.graphemeEnds ?? [:] }

    init(source string: String = "") {
        let spelling = ImmutableSpelling(string)
        snapshot = spelling
        let contiguous = string.isContiguousUTF8
        sourceIsContiguousUTF8 = contiguous
        sourceMatchesUTF8 = contiguous && string.utf8.count == spelling.value.length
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

    /// Once the tokens are final, their lengths can replace the per-segment ends. Exact
    /// exceptions retain the original independent boundaries and measured values.
    mutating func measurements(
        widths: [Float], kinds: [SegmentBreakKind], metrics: inout VerticalMetrics,
        memo: AttributedMeasurementMemo? = nil
    ) -> CompactMeasurements {
        guard !hasExceptions else { return .direct(widths: widths, kinds: kinds) }
        return .pack(widths: widths, kinds: kinds, ends: &ends, metrics: &metrics, memo: memo)
    }

    func start(at index: Int, in measurements: CompactMeasurements) -> Int {
        if let rare, !rare.exceptions.isEmpty, let item = rare.exceptions[index] {
            return item.range.location
        }
        return measurements.boundary(index, ends: ends)
    }

    func length(at index: Int, in measurements: CompactMeasurements) -> Int {
        if let rare, !rare.exceptions.isEmpty, let item = rare.exceptions[index] {
            return item.range.length
        }
        return measurements.length(at: index, ends: ends)
    }

    func string(at index: Int, in measurements: CompactMeasurements) -> String {
        if let rare, !rare.exceptions.isEmpty, let item = rare.exceptions[index] {
            return item.spelling
        }
        let start = measurements.boundary(index, ends: ends)
        let length = measurements.length(at: index, ends: ends)
        return source.substring(with: NSRange(location: start, length: length))
    }

    func ownsSpelling(at index: Int) -> Bool {
        guard let rare, !rare.exceptions.isEmpty else { return false }
        return rare.exceptions[index] != nil
    }

    func prefixLength(at index: Int, graphemes: Int, core: PreparedCore) -> Int {
        guard core.breakableWidths[index] != nil else {
            return string(at: index, in: core.measurements).prefix(graphemes).utf16.count
        }
        if let rare {
            if !rare.graphemeEnds.isEmpty, let offsets = rare.graphemeEnds[index] {
                return offsets.boundary(min(graphemes, offsets.count))
            }
            if !rare.exceptions.isEmpty, let item = rare.exceptions[index] {
                return min(graphemes, item.spelling.utf16.count)
            }
        }
        return min(graphemes, length(at: index, in: core.measurements))
    }

    var baseSpellingBytes: Int {
        let length = source.length
        guard length > 0 else { return 0 }
        let bytes: Int
        if sourceIsContiguousUTF8 {
            bytes = sourceMatchesUTF8 ? length : (source as String).utf8.count
        } else {
            bytes = length * 2
        }
        return bytes == 0 ? 0 : 32 + bytes
    }

    var bufferBytes: Int {
        baseSpellingBytes + ends.bufferBytes + (rare?.bufferBytes ?? 0)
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

// MARK: - Fallback & Scaled Storage

struct PreparedProjections: Sendable {
    var strings: [String]?
    var starts: [Int]?
    var lengths: [Int]?
    var kinds: [SegmentBreakKind]?
    var widths: [Float]?
    var ascents: [Float]?
    var descents: [Float]?
    var materialized: PreparedBaseStorage?
    var bytes = 0
}

final class PreparedProjectionBox {
    var value = PreparedProjections()
}

@inline(__always)
func withProjectionLock<Value: Sendable>(
    lock: UnsafeMutablePointer<os_unfair_lock>,
    projections: UnsafeMutablePointer<PreparedProjectionBox?>,
    _ body: @Sendable (inout PreparedProjections) -> Value
) -> Value {
    os_unfair_lock_lock(lock)
    defer { os_unfair_lock_unlock(lock) }
    if let box = projections.pointee { return body(&box.value) }
    let created = PreparedProjectionBox()
    projections.pointee = created
    return body(&created.value)
}

@inline(__always)
func lockedProjectedBytes(
    lock: UnsafeMutablePointer<os_unfair_lock>,
    projections: UnsafeMutablePointer<PreparedProjectionBox?>
) -> Int {
    os_unfair_lock_lock(lock)
    defer { os_unfair_lock_unlock(lock) }
    guard let box = projections.pointee else { return 0 }
    return 16 + MemoryLayout<PreparedProjections>.stride + box.value.bytes
}

struct PreparedFullHeader {
    let core: PreparedCore
    let text: SegmentText
    let vertical: VerticalMetrics
    let sourceLength: Int
    var projections: PreparedProjectionBox?
    var lock: os_unfair_lock
}

final class PreparedFullStorage: ManagedBuffer<PreparedFullHeader, Void> {
    static func create(
        core: PreparedCore, text: SegmentText, vertical: VerticalMetrics, sourceLength: Int
    ) -> PreparedFullStorage {
        let header = PreparedFullHeader(
            core: core, text: text, vertical: vertical, sourceLength: sourceLength,
            projections: nil, lock: os_unfair_lock())
        let buffer = PreparedFullStorage.create(minimumCapacity: 0) { _ in header }
        return unsafeDowncast(buffer, to: PreparedFullStorage.self)
    }

    @inline(__always)
    private func field<Value>(_ keyPath: KeyPath<PreparedFullHeader, Value>) -> Value {
        withUnsafeMutablePointerToHeader { UnsafePointer($0).pointer(to: keyPath)!.pointee }
    }

    var core: PreparedCore { field(\.core) }
    var text: SegmentText { field(\.text) }
    var vertical: VerticalMetrics { field(\.vertical) }
    var sourceLength: Int { field(\.sourceLength) }
    static var headerBytes: Int { 16 + MemoryLayout<PreparedFullHeader>.stride }

    var measurementBytes: Int {
        Self.headerBytes + core.measurementBytes + vertical.pairBytes
    }

    var baseOwnedBytes: Int {
        measurementBytes + text.bufferBytes + vertical.indexBytes
            + core.measurements.sharedBytes + core.chunks.bufferBytes
    }

    func withProjections<Value: Sendable>(
        _ body: @Sendable (inout PreparedProjections) -> Value
    ) -> Value {
        withUnsafeMutablePointerToHeader { header in
            withProjectionLock(
                lock: header.pointer(to: \.lock)!,
                projections: header.pointer(to: \.projections)!,
                body)
        }
    }

    var projectedBytes: Int {
        withUnsafeMutablePointerToHeader { header in
            lockedProjectedBytes(
                lock: header.pointer(to: \.lock)!,
                projections: header.pointer(to: \.projections)!)
        }
    }
}

// Header fields and tail bytes are immutable after creation; projections use the inline lock.
enum PreparedBaseStorage: @unchecked Sendable {
    case compact(CompactAttributedStorage)
    case full(PreparedFullStorage)

    var core: PreparedCore {
        switch self {
        case .compact(let s): return s.core
        case .full(let s): return s.core
        }
    }

    var source: NSString {
        switch self {
        case .compact(let s): return s.source
        case .full(let s): return s.text.source
        }
    }

    var sourceLength: Int {
        switch self {
        case .compact(let s): return s.sourceLength
        case .full(let s): return s.sourceLength
        }
    }

    var segmentCount: Int {
        switch self {
        case .compact(let s): return s.segmentCount
        case .full(let s): return s.core.measurements.count
        }
    }

    var palette: CompactMeasurements.Palette? {
        switch self {
        case .compact(let s): return s.palette
        case .full(let s): return s.core.measurements.palette
        }
    }

    var ownedBytes: Int {
        switch self {
        case .compact(let s): return s.baseOwnedBytes + s.projectedBytes
        case .full(let s): return s.baseOwnedBytes + s.projectedBytes
        }
    }

    var isUniformVertical: Bool {
        switch self {
        case .compact(let s): return s.extras?.vertical == nil
        case .full(let s):
            if case .uniform = s.vertical { return true }
            return false
        }
    }

    var directKinds: [SegmentBreakKind]? {
        guard case .full(let s) = self, case .direct(_, let kinds) = s.core.measurements else {
            return nil
        }
        return kinds
    }

    var directWidths: [Float]? {
        guard case .full(let s) = self, case .direct(let widths, _) = s.core.measurements else {
            return nil
        }
        return widths
    }

    func item(at index: Int) -> CompactMeasurements.Item {
        switch self {
        case .compact(let s): return s.item(at: index)
        case .full(let s): return s.core.measurements[index]
        }
    }

    func metricPair(at index: Int) -> VerticalMetrics.Pair {
        switch self {
        case .compact(let s): return s.metricPair(at: index)
        case .full(let s): return s.vertical.pair(at: index, in: s.core.measurements)
        }
    }

    func start(at index: Int) -> Int {
        switch self {
        case .compact(let s): return s.boundary(index)
        case .full(let s): return s.text.start(at: index, in: s.core.measurements)
        }
    }

    func length(at index: Int) -> Int {
        switch self {
        case .compact(let s): return s.length(at: index)
        case .full(let s): return s.text.length(at: index, in: s.core.measurements)
        }
    }

    func string(at index: Int) -> String {
        switch self {
        case .compact(let s): return s.string(at: index)
        case .full(let s): return s.text.string(at: index, in: s.core.measurements)
        }
    }

    func ownsSpelling(at index: Int) -> Bool {
        switch self {
        case .compact: return false
        case .full(let s): return s.text.ownsSpelling(at: index)
        }
    }

    func prefixLength(at index: Int, graphemes: Int) -> Int {
        switch self {
        case .compact(let s): return s.prefixLength(at: index, graphemes: graphemes)
        case .full(let s):
            return s.text.prefixLength(at: index, graphemes: graphemes, core: s.core)
        }
    }
}

private struct PreparedScaledHeader {
    let base: PreparedBaseStorage
    var projections: PreparedProjectionBox?
    let factor: Float
    var lock: os_unfair_lock
}

private final class PreparedScaledStorage: ManagedBuffer<PreparedScaledHeader, Void> {
    static func create(base: PreparedBaseStorage, factor: Float) -> PreparedScaledStorage {
        let header = PreparedScaledHeader(
            base: base, projections: nil, factor: factor, lock: os_unfair_lock())
        let buffer = PreparedScaledStorage.create(minimumCapacity: 0) { _ in header }
        return unsafeDowncast(buffer, to: PreparedScaledStorage.self)
    }

    @inline(__always)
    private func field<Value>(_ keyPath: KeyPath<PreparedScaledHeader, Value>) -> Value {
        withUnsafeMutablePointerToHeader { UnsafePointer($0).pointer(to: keyPath)!.pointee }
    }

    var base: PreparedBaseStorage { field(\.base) }
    var factor: Float { field(\.factor) }
    static var headerBytes: Int { 16 + MemoryLayout<PreparedScaledHeader>.stride }

    func withProjections<Value: Sendable>(
        _ body: @Sendable (inout PreparedProjections) -> Value
    ) -> Value {
        withUnsafeMutablePointerToHeader { header in
            withProjectionLock(
                lock: header.pointer(to: \.lock)!,
                projections: header.pointer(to: \.projections)!,
                body)
        }
    }

    var projectedBytes: Int {
        withUnsafeMutablePointerToHeader { header in
            lockedProjectedBytes(
                lock: header.pointer(to: \.lock)!,
                projections: header.pointer(to: \.projections)!)
        }
    }

    // Applying a second scale must round each first product to Float. Flatten that product once
    // so the next view keeps exactly one factor and never retains a chain of earlier views.
    var materialized: PreparedBaseStorage {
        let base = self.base
        let factor = self.factor
        return withProjections { cache in
            if let result = cache.materialized { return result }
            switch base {
            case .compact(let compact):
                let result = compact.scaled(by: factor)
                cache.bytes += result.materializedBytes
                let boxed = PreparedBaseStorage.compact(result)
                cache.materialized = boxed
                return boxed
            case .full(let full):
                let result = PreparedFullStorage.create(
                    core: full.core.scaled(by: factor, scaledWidths: cache.widths),
                    text: full.text,
                    vertical: full.vertical.scaled(by: factor),
                    sourceLength: full.sourceLength)
                cache.bytes += result.measurementBytes
                if full.core.measurements.palette != nil {
                    cache.bytes += result.core.measurements.sharedBytes
                }
                if case .direct(let widths, _) = result.core.measurements {
                    if cache.widths != nil { cache.bytes -= preparedBufferBytes(widths) }
                    cache.widths = widths
                }
                let boxed = PreparedBaseStorage.full(result)
                cache.materialized = boxed
                return boxed
            }
        }
    }
}

// MARK: - Prepared Attributed Text

/// The prepared form of an attributed string. Thread-safe and immutable.
///
/// Segment indices are shared with `LayoutCursor` and `LayoutLineRange`;
/// `utf16Range(of:)` maps a laid-out line back onto the source string.
public struct PreparedAttributedText: @unchecked Sendable {
    // Each storage's immutable fields are read lock-free; lazy projections use its inline lock.
    private enum Representation: @unchecked Sendable {
        case compact(CompactAttributedStorage)
        case full(PreparedFullStorage)
        case scaled(PreparedScaledStorage)
    }

    private let representation: Representation

    private var base: PreparedBaseStorage {
        switch representation {
        case .compact(let storage): return .compact(storage)
        case .full(let storage): return .full(storage)
        case .scaled(let scaled): return scaled.base
        }
    }

    private var materialized: PreparedBaseStorage {
        switch representation {
        case .compact(let storage): return .compact(storage)
        case .full(let storage): return .full(storage)
        case .scaled(let scaled): return scaled.materialized
        }
    }

    var scaleFactor: Float? {
        if case .scaled(let scaled) = representation { return scaled.factor }
        return nil
    }

    var measuredCore: PreparedCore { base.core }
    var core: PreparedCore { materialized.core }

    private func withProjections<Value: Sendable>(
        _ body: @Sendable (inout PreparedProjections) -> Value
    ) -> Value {
        switch representation {
        case .compact(let storage): return storage.withProjections(body)
        case .full(let storage): return storage.withProjections(body)
        case .scaled(let scaled): return scaled.withProjections(body)
        }
    }

    private init(representation: Representation) {
        self.representation = representation
    }

    init(core: PreparedCore, text: SegmentText, metrics: VerticalMetrics, sourceLength: Int) {
        if let compact = CompactAttributedStorage.create(
            core: core, text: text, metrics: metrics, sourceLength: sourceLength)
        {
            self.init(representation: .compact(compact))
        } else {
            let full = PreparedFullStorage.create(
                core: core, text: text, vertical: metrics, sourceLength: sourceLength)
            self.init(representation: .full(full))
        }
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
    var sharedPalette: AnyObject? { base.palette }
    var sharedPaletteBytes: Int { base.palette?.bytes ?? 0 }

    // Internal inspection hooks for representation and ownership tests.
    var usesCompactStorage: Bool {
        if case .compact = base { return true }
        return false
    }

    var hasCompactExtras: Bool {
        if case .compact(let storage) = base { return storage.extras != nil }
        return false
    }

    var spellingSnapshot: NSString { base.source }

    var storageAllocationBytes: Int {
        switch representation {
        case .compact(let storage): return storage.allocationBytes
        case .full: return PreparedFullStorage.headerBytes
        case .scaled: return PreparedScaledStorage.headerBytes
        }
    }

    /// Estimated retained storage for this preparation alone, including requested array
    /// projections. The caller's attributed string and layout geometry are outside this estimate.
    public var estimatedStorageBytes: Int {
        ownedStorageBytes + sharedPaletteBytes
    }

    var ownedStorageBytes: Int {
        switch representation {
        case .compact(let storage):
            return MemoryLayout<Self>.stride + storage.baseOwnedBytes + storage.projectedBytes
        case .full(let storage):
            return MemoryLayout<Self>.stride + storage.baseOwnedBytes + storage.projectedBytes
        case .scaled(let scaled):
            return MemoryLayout<Self>.stride + PreparedScaledStorage.headerBytes
                + scaled.base.ownedBytes + scaled.projectedBytes
        }
    }

    /// The text of each segment, in order.
    public var segments: [String] {
        let base = self.base
        return withProjections { cache in
            if let strings = cache.strings { return strings }
            let strings = (0..<base.segmentCount).map { index in
                let string = base.string(at: index)
                let bytes = string.utf8.count
                if bytes >= MemoryLayout<String>.size, !base.ownsSpelling(at: index) {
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
        let base = self.base
        return withProjections { cache in
            if let starts = cache.starts { return starts }
            let starts = (0..<base.segmentCount).map { base.start(at: $0) }
            cache.bytes += preparedBufferBytes(starts)
            cache.starts = starts
            return starts
        }
    }

    /// UTF-16 length of each segment.
    public var utf16Lengths: [Int] {
        let base = self.base
        return withProjections { cache in
            if let lengths = cache.lengths { return lengths }
            let lengths = (0..<base.segmentCount).map { base.length(at: $0) }
            cache.bytes += preparedBufferBytes(lengths)
            cache.lengths = lengths
            return lengths
        }
    }

    /// Typographic ascent of each segment, from the fonts its runs carry.
    public var ascents: [Float] {
        let base = self.base
        let scale = self.scaleFactor
        return withProjections { cache in
            if let ascents = cache.ascents { return ascents }
            let ascents = (0..<base.segmentCount).map {
                scaledMeasurement(base.metricPair(at: $0).ascent, by: scale)
            }
            cache.bytes += preparedBufferBytes(ascents)
            cache.ascents = ascents
            return ascents
        }
    }

    /// Typographic descent of each segment.
    public var descents: [Float] {
        let base = self.base
        let scale = self.scaleFactor
        return withProjections { cache in
            if let descents = cache.descents { return descents }
            let descents = (0..<base.segmentCount).map {
                scaledMeasurement(base.metricPair(at: $0).descent, by: scale)
            }
            cache.bytes += preparedBufferBytes(descents)
            cache.descents = descents
            return descents
        }
    }

    /// UTF-16 length of the source string.
    public var sourceLength: Int { base.sourceLength }

    public var segmentCount: Int { base.segmentCount }
    public var isEmpty: Bool { segmentCount == 0 }

    public var kinds: [SegmentBreakKind] {
        let base = self.base
        if let direct = base.directKinds { return direct }
        return withProjections { cache in
            if let kinds = cache.kinds { return kinds }
            let kinds = (0..<base.segmentCount).map { base.item(at: $0).kind }
            cache.bytes += preparedBufferBytes(kinds)
            cache.kinds = kinds
            return kinds
        }
    }

    public var widths: [Float] {
        let base = self.base
        let scale = self.scaleFactor
        if scale == nil, let direct = base.directWidths { return direct }
        return withProjections { cache in
            if let widths = cache.widths { return widths }
            let widths = (0..<base.segmentCount).map {
                scaledMeasurement(base.item(at: $0).width, by: scale)
            }
            cache.bytes += preparedBufferBytes(widths)
            cache.widths = widths
            return widths
        }
    }

    /// The break classification of one segment.
    public func kind(at index: Int) -> SegmentBreakKind {
        base.item(at: index).kind
    }

    /// The measured width of one segment.
    public func width(at index: Int) -> Float {
        scaledMeasurement(base.item(at: index).width, by: scaleFactor)
    }

    /// True when all characters of the segment are whitespace.
    public func isWhitespace(at index: Int) -> Bool {
        base.string(at: index).allSatisfy(\.isWhitespace)
    }

    /// The measured ascent and descent of one segment.
    public func metrics(at index: Int) -> (ascent: Float, descent: Float) {
        let base = self.base
        precondition(index >= 0 && index < base.segmentCount)
        let pair = base.metricPair(at: index)
        guard let scaleFactor else { return pair }
        return (pair.ascent * scaleFactor, pair.descent * scaleFactor)
    }

    /// The UTF-16 offset a cursor stands at. A cursor at or past the last
    /// segment is the end of the string.
    public func utf16Offset(of cursor: LayoutCursor) -> Int {
        let base = self.base
        guard cursor.segmentIndex < base.segmentCount else { return base.sourceLength }
        var offset = base.start(at: cursor.segmentIndex)
        if cursor.graphemeIndex > 0 {
            offset += base.prefixLength(at: cursor.segmentIndex, graphemes: cursor.graphemeIndex)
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
        let base = self.base
        var low = 0
        var high = base.segmentCount
        while low < high {
            let mid = (low + high) / 2
            if base.start(at: mid) < offset {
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
        let base = self.base
        let count = base.segmentCount
        let first = min(line.start.segmentIndex, count)
        var last = min(line.end.segmentIndex, count)
        if line.end.graphemeIndex > 0 { last = min(last + 1, count) }
        guard first < last else { return (0, 0) }
        if base.isUniformVertical {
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

    /// The same text at another scale: every width, advance, ascent, and
    /// descent multiplied by `factor` — pure arithmetic, no measuring — for
    /// a caller whose fonts scale uniformly, an interface zoom: the breaks
    /// the scaled text would take, from the prepare it already has.
    public func scaled(by factor: CGFloat) -> PreparedAttributedText {
        PreparedAttributedText(
            representation: .scaled(
                PreparedScaledStorage.create(base: materialized, factor: Float(factor))))
    }
}
