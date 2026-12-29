import Foundation
import os

// MARK: - Width-independent measurements

/// Plain text and high-diversity inputs keep their direct arrays. An attributed preparation
/// can instead index exact, repeated combinations of width, length, kind and metric selector.
enum CompactMeasurements: RandomAccessCollection, Sendable {
    struct Item: Sendable {
        let width: Float
        let units: UInt16
        let kind: SegmentBreakKind
        let metric: UInt8

        // Float equality would merge signed zeros and would never match a NaN.
        var key: UInt64 {
            UInt64(width.bitPattern) | (UInt64(units) << 32)
                | (UInt64(kind.rawValue) << 48) | (UInt64(metric) << 56)
        }

        func scaled(by factor: Float) -> Self {
            Self(width: width * factor, units: units, kind: kind, metric: metric)
        }
    }

    /// When every width leaves the same bits clear, bits 0...4 hold the
    /// UTF-16 length, 26...28 the kind, and 29 and 31 the metric selector. Clearing these
    /// fields recovers every original Float bit. Other tables retain full items.
    struct PackedItem: Sendable {
        private static let widthMask: UInt32 = 0x43FF_FFE0
        fileprivate let bits: UInt32

        init(rawBits: UInt32) {
            self.bits = rawBits
        }

        var rawBits: UInt32 { bits }

        fileprivate init(bits: UInt32) {
            self.bits = bits
        }

        static func fits(_ item: Item) -> Bool {
            item.width.bitPattern & ~widthMask == 0 && item.units < 32
                && item.kind.rawValue < 8 && item.metric < 4
        }

        init(_ item: Item) {
            let metric = UInt32(item.metric)
            let fields = UInt32(item.units) | (UInt32(item.kind.rawValue) << 26)
            bits = item.width.bitPattern | fields | ((metric & 1) << 29) | ((metric & 2) << 30)
        }

        var units: UInt16 { UInt16(bits & 31) }
        var metric: UInt8 { UInt8(((bits >> 29) & 1) | ((bits >> 30) & 2)) }

        @inline(__always)
        func unpacked() -> Item {
            let kind = SegmentBreakKind(rawValue: UInt8((bits >> 26) & 7))!
            return Item(
                width: Float(bitPattern: bits & Self.widthMask), units: units,
                kind: kind, metric: metric)
        }
    }

    case direct(widths: [Float], kinds: [SegmentBreakKind])
    case shared(SharedCodes)
    case compact(CompactStorageRef)
    case packedBytes([UInt8], [PackedItem])
    case packedWords([UInt16], [PackedItem])
    case bytes([UInt8], [Item])
    case words([UInt16], [Item])

    // Each group starts at a stored UTF-16 offset. A random lookup sums at most seven lengths.
    private static let group = 8

    /// Only contiguous source ranges enter here. Keep the original buffers unless the complete
    /// replacement, including its table and offsets, needs fewer bytes.
    static func pack(
        widths: [Float], kinds: [SegmentBreakKind], ends: inout TextEnds,
        metrics: inout VerticalMetrics, memo: AttributedMeasurementMemo? = nil
    ) -> Self {
        let direct = Self.direct(widths: widths, kinds: kinds)
        let count = widths.count
        guard count > 0 else { return direct }
        let directBytes =
            direct.valueBytes + direct.sharedBytes + ends.bufferBytes + metrics.indexBytes
        let builder = memo?.measurementPalette
        builder?.begin()
        var selectors: [UInt8] = []
        if case .indexed(_, let indices) = metrics { selectors = indices }

        var offsets = TextEnds.Builder(count: count / group, maximum: ends.boundary(count))
        var slots: [UInt64: UInt16] = [:]
        var table: [Item] = []
        var narrow = true
        var bytes: [UInt8] = []
        var words: [UInt16] = []
        bytes.reserveCapacity(count)
        var start = 0
        for index in widths.indices {
            let end = ends.boundary(index + 1)
            guard let units = UInt16(exactly: end - start) else { return direct }
            let item = Item(
                width: widths[index], units: units, kind: kinds[index],
                metric: selectors.isEmpty ? 0 : selectors[index])
            let key = item.key
            let slot: UInt16
            if let existing = slots[key] {
                slot = existing
            } else {
                guard let next = UInt16(exactly: table.count) else { return direct }
                let indexBytes = UInt8(exactly: next) == nil ? count * 2 : count
                narrow = narrow && PackedItem.fits(item)
                let stride = narrow ? MemoryLayout<PackedItem>.stride : MemoryLayout<Item>.stride
                // Further distinct items can only increase the cost.
                guard indexBytes + (table.count + 1) * stride < directBytes else { return direct }
                slot = next
                slots[key] = slot
                table.append(item)
                // Probe once per distinct row, using the exact key already computed above.
                if UInt8(exactly: slot) != nil { builder?.record(key) }
            }

            if words.isEmpty, let byte = UInt8(exactly: slot) {
                bytes.append(byte)
            } else {
                if words.isEmpty {
                    words.reserveCapacity(count)
                    for byte in bytes { words.append(UInt16(byte)) }
                    bytes = []
                }
                words.append(slot)
            }
            if (index + 1) % group == 0 { offsets.append(end) }
            start = end
        }

        // A shared buffer keeps its byte indices and exceptions in a single allocation.
        let boundaries = offsets.frozen
        let result: Self
        if words.isEmpty, let builder,
            let shared = builder.encode(
                table: table, codes: bytes, narrow: narrow,
                availableBytes: directBytes - boundaries.bufferBytes)
        {
            result = .shared(shared)
        } else if narrow {
            let items = table.map(PackedItem.init)
            result = words.isEmpty ? .packedBytes(bytes, items) : .packedWords(words, items)
        } else {
            let items = table.withUnsafeBufferPointer { Array($0) }
            result = words.isEmpty ? .bytes(bytes, items) : .words(words, items)
        }
        guard result.valueBytes + result.sharedBytes + boundaries.bufferBytes < directBytes else {
            return direct
        }
        ends = boundaries
        if case .indexed(let pairs, _) = metrics { metrics = .inline(pairs) }
        return result
    }

    var palette: Palette? {
        switch self {
        case .shared(let shared): return shared.palette
        case .compact(let ref): return ref.storage.palette
        default: return nil
        }
    }

    var startIndex: Int { 0 }

    var endIndex: Int {
        switch self {
        case .direct(let widths, _): return widths.count
        case .shared(let shared): return shared.count
        case .compact(let ref): return ref.storage.segmentCount
        case .packedBytes(let codes, _), .bytes(let codes, _): return codes.count
        case .packedWords(let codes, _), .words(let codes, _): return codes.count
        }
    }

    @inline(__always)
    subscript(index: Int) -> Item {
        switch self {
        case .direct(let widths, let kinds):
            return Item(width: widths[index], units: 0, kind: kinds[index], metric: 0)
        case .shared(let shared): return shared.item(Int(shared.storage[index]))
        case .compact(let ref): return ref.storage.item(at: index)
        case .packedBytes(let codes, let items): return items[Int(codes[index])].unpacked()
        case .packedWords(let codes, let items): return items[Int(codes[index])].unpacked()
        case .bytes(let codes, let items): return items[Int(codes[index])]
        case .words(let codes, let items): return items[Int(codes[index])]
        }
    }

    @inline(__always)
    private static func boundary<Code: FixedWidthInteger>(
        _ index: Int, ends: TextEnds, codes: [Code], units: (Int) -> UInt16
    ) -> Int {
        let block = index / group
        var offset = ends.boundary(block)
        for i in (block * group)..<index { offset += Int(units(Int(codes[i]))) }
        return offset
    }

    func boundary(_ index: Int, ends: TextEnds) -> Int {
        switch self {
        case .direct: return ends.boundary(index)
        case .shared(let shared):
            return Self.boundary(index, ends: ends, codes: shared.storage) { shared.item($0).units }
        case .compact(let ref):
            return ref.storage.boundary(index)
        case .packedBytes(let codes, let items):
            return Self.boundary(index, ends: ends, codes: codes) { items[$0].units }
        case .packedWords(let codes, let items):
            return Self.boundary(index, ends: ends, codes: codes) { items[$0].units }
        case .bytes(let codes, let items):
            return Self.boundary(index, ends: ends, codes: codes) { items[$0].units }
        case .words(let codes, let items):
            return Self.boundary(index, ends: ends, codes: codes) { items[$0].units }
        }
    }

    func length(at index: Int, ends: TextEnds) -> Int {
        if case .direct = self { return ends.boundary(index + 1) - ends.boundary(index) }
        return Int(self[index].units)
    }

    /// The widths or item table change with scale. The segment indices and kinds stay shared.
    var valueBytes: Int {
        switch self {
        case .direct(let widths, _): return preparedBufferBytes(widths)
        case .shared, .compact: return 0
        case .packedBytes(_, let items), .packedWords(_, let items):
            return preparedBufferBytes(items)
        case .bytes(_, let items), .words(_, let items): return preparedBufferBytes(items)
        }
    }

    var sharedBytes: Int {
        switch self {
        case .direct(_, let kinds): return preparedBufferBytes(kinds)
        case .shared(let shared): return preparedBufferBytes(shared.storage)
        case .compact: return 0
        case .packedBytes(let codes, _), .bytes(let codes, _): return preparedBufferBytes(codes)
        case .packedWords(let codes, _), .words(let codes, _): return preparedBufferBytes(codes)
        }
    }

    func scaled(by factor: Float, scaledWidths: [Float]?) -> Self {
        switch self {
        case .direct(let widths, let kinds):
            return .direct(widths: scaledWidths ?? widths.map { $0 * factor }, kinds: kinds)
        case .shared(let shared):
            let slots = shared.palette.items.count + shared.exceptionCount
            let items = (0..<slots).map { shared.item($0).scaled(by: factor) }
            return .bytes(Array(shared.storage.prefix(shared.count)), items)
        case .compact(let ref):
            return ref.storage.scaledMeasurements(by: factor)
        case .packedBytes(let codes, let items):
            return .bytes(codes, items.map { $0.unpacked().scaled(by: factor) })
        case .packedWords(let codes, let items):
            return .words(codes, items.map { $0.unpacked().scaled(by: factor) })
        case .bytes(let codes, let items):
            return .bytes(codes, items.map { $0.scaled(by: factor) })
        case .words(let codes, let items):
            return .words(codes, items.map { $0.scaled(by: factor) })
        }
    }
}

// MARK: - Shared arithmetic

extension CompactMeasurements {
    /// Only numeric rows cross preparations. In particular a metric selector indexes the
    /// reading message's own pairs. The worker's mutable lookup never enters this object.
    final class Palette: Sendable {
        let items: [Item]

        init(_ items: [Item]) { self.items = items }

        var bytes: Int {
            16 + MemoryLayout<[Item]>.stride + preparedBufferBytes(items)
        }
    }

    /// The first bytes are the token codes, then the private rows, then two bytes for the
    /// number of private rows and their stride. A palette hit never touches the private tail.
    struct SharedCodes: Sendable {
        let storage: [UInt8]
        let palette: Palette

        var exceptionCount: Int { Int(storage[storage.count - 2]) }
        private var stride: Int { Int(storage[storage.count - 1]) }
        var exceptionStride: Int { stride }
        var count: Int { storage.count - 2 - exceptionCount * stride }

        @inline(__always)
        func item(_ slot: Int) -> Item {
            if slot < palette.items.count { return palette.items[slot] }
            return exception(slot - palette.items.count)
        }

        private func exception(_ index: Int) -> Item {
            let offset = count + index * stride
            // The token count need not align the numeric tail. Both encoding and reading
            // use native byte order, and neither pointer outlives its buffer access.
            return storage.withUnsafeBytes { bytes in
                if stride == MemoryLayout<UInt32>.stride {
                    let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    return PackedItem(bits: bits).unpacked()
                }
                let key = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                return Item(
                    width: Float(bitPattern: UInt32(truncatingIfNeeded: key)),
                    units: UInt16(truncatingIfNeeded: key >> 32),
                    kind: SegmentBreakKind(rawValue: UInt8(truncatingIfNeeded: key >> 48))!,
                    metric: UInt8(truncatingIfNeeded: key >> 56))
            }
        }
    }

    /// One worker learns a prefix of the byte address space. A full memo reset releases the
    /// builder. Readers keep the frozen palette alive independently of the worker.
    final class PaletteBuilder {
        private static let addressCount = Int(UInt8.max) + 1
        private var positions: [UInt64: UInt16] = [:]
        private var draft: [Item] = []
        private var matches: [UInt16] = []
        private var published: Palette?
        private var remainingCost = 0
        private(set) var reservedBytes = 0

        init?(availableBytes: Int) {
            guard availableBytes > Self.addressCount * MemoryLayout<Item>.stride else {
                return nil
            }
            positions.reserveCapacity(Self.addressCount)
            draft.reserveCapacity(Self.addressCount)
            matches.reserveCapacity(Self.addressCount)
            // The full address space bounds both the worker lookup and its single palette.
            // The bucket charge includes spare buckets and the allocation headers.
            reservedBytes =
                160 + positions.capacity * 16
                + preparedBufferBytes(draft) + preparedBufferBytes(matches)
            guard reservedBytes < availableBytes else { return nil }
        }

        // All caller callbacks finish before packing. Only this worker uses the remapping
        // scratch, and even an early return from packing starts the next text with no matches.
        func begin() { matches.removeAll(keepingCapacity: true) }

        func record(_ key: UInt64) {
            matches.append(positions[key] ?? UInt16.max)
        }

        private func freeze(_ table: [Item]) -> Palette? {
            if let published { return published }
            let complete = !matches.contains(UInt16.max)
            if !complete, draft.count + table.count <= Self.addressCount {
                for i in table.indices where matches[i] == UInt16.max {
                    positions[table[i].key] = UInt16(draft.count)
                    draft.append(table[i])
                }
                return nil
            }
            // Leave room for the incoming table's local rows. A complete match can use
            // every slot. No existing text ever observes a change to its palette.
            let prefix = complete ? draft.count : Self.addressCount - table.count
            guard prefix > 0 else { return nil }
            let palette = Palette(draft.withUnsafeBufferPointer { Array($0.prefix(prefix)) })
            draft = []
            published = palette
            remainingCost = palette.bytes
            return palette
        }

        func encode(
            table: [Item], codes: [UInt8], narrow: Bool, availableBytes: Int
        ) -> SharedCodes? {
            guard let palette = freeze(table) else { return nil }
            let shared = palette.items.count
            var exceptions = 0
            for index in matches.indices where Int(matches[index]) >= shared {
                matches[index] = UInt16(shared + exceptions)
                exceptions += 1
            }
            guard exceptions < table.count, shared + exceptions <= Self.addressCount else {
                return nil
            }

            let stride = narrow ? MemoryLayout<UInt32>.stride : MemoryLayout<UInt64>.stride
            let localCost = preparedBufferBytes(codes) + 32 + table.count * stride
            let required = codes.count + exceptions * stride + 2
            var storage: [UInt8] = []
            storage.reserveCapacity(required)
            let cost = preparedBufferBytes(storage)
            guard cost < localCost, cost < availableBytes else { return nil }
            // Require enough observed reuse to offset the palette before retaining it in
            // messages. One-off matches on small texts should not pin a large table.
            if remainingCost > 0 {
                remainingCost -= localCost - cost
                return nil
            }
            for code in codes { storage.append(UInt8(matches[Int(code)])) }
            for index in table.indices where Int(matches[index]) >= shared {
                if narrow {
                    Swift.withUnsafeBytes(of: PackedItem(table[index]).bits) {
                        storage.append(contentsOf: $0)
                    }
                } else {
                    Swift.withUnsafeBytes(of: table[index].key) { storage.append(contentsOf: $0) }
                }
            }
            storage.append(UInt8(exceptions))
            storage.append(UInt8(stride))
            return SharedCodes(storage: storage, palette: palette)
        }
    }
}

// MARK: - Compact Attributed Storage

/// Rare per-message state kept out of ordinary single-font, single-chunk messages.
final class CompactAttributedExtras: Sendable {
    let vertical: VerticalMetrics?
    let chunks: PreparedLineChunks?
    let lineEnds: LineEndAdvances?
    let breakableWidths: BreakableWidths?
    let graphemeEnds: [Int: TextEnds]

    init(
        vertical: VerticalMetrics?,
        chunks: PreparedLineChunks?,
        lineEnds: LineEndAdvances?,
        breakableWidths: BreakableWidths?,
        graphemeEnds: [Int: TextEnds]
    ) {
        self.vertical = vertical
        self.chunks = chunks
        self.lineEnds = lineEnds
        self.breakableWidths = breakableWidths
        self.graphemeEnds = graphemeEnds
    }

    static func make(
        vertical: VerticalMetrics?,
        chunks: PreparedLineChunks?,
        lineEnds: LineEndAdvances?,
        breakableWidths: BreakableWidths?,
        graphemeEnds: [Int: TextEnds]
    ) -> CompactAttributedExtras? {
        guard
            vertical != nil || chunks != nil || lineEnds != nil
                || breakableWidths != nil || !graphemeEnds.isEmpty
        else { return nil }
        return CompactAttributedExtras(
            vertical: vertical, chunks: chunks, lineEnds: lineEnds,
            breakableWidths: breakableWidths, graphemeEnds: graphemeEnds)
    }

    private static var headerBytes: Int {
        16
            + MemoryLayout<
                (
                    VerticalMetrics?, PreparedLineChunks?, LineEndAdvances?,
                    BreakableWidths?, [Int: TextEnds]
                )
            >.stride
    }

    private var graphemeEndsBytes: Int {
        guard !graphemeEnds.isEmpty else { return 0 }
        let table = 64 + graphemeEnds.capacity * MemoryLayout<(Int, TextEnds)>.stride
        return graphemeEnds.values.reduce(table) { $0 + $1.bufferBytes }
    }

    var bytes: Int {
        Self.headerBytes
            + (vertical.map { $0.pairBytes + $0.indexBytes } ?? 0)
            + (chunks?.bufferBytes ?? 0)
            + (lineEnds?.bufferBytes ?? 0)
            + (breakableWidths?.bufferBytes ?? 0)
            + graphemeEndsBytes
    }

    var materializedBytes: Int {
        Self.headerBytes
            + (vertical?.pairBytes ?? 0)
            + (lineEnds?.bufferBytes ?? 0)
            + (breakableWidths?.bufferBytes ?? 0)
    }
}

struct CompactAttributedHeader {
    let source: NSString
    let palette: CompactMeasurements.Palette?
    let extras: CompactAttributedExtras?
    var projections: PreparedProjectionBox?
    let tabStopAdvance: Float
    let discretionaryHyphenWidth: Float
    let ascent: Float
    let descent: Float
    let sourceLength: UInt32
    let segmentCount: UInt32
    var lock: os_unfair_lock
    let localCount: UInt16
    let flags: UInt16
}

/// Single-reference wrapper confining the `Sendable` contract for `CompactAttributedStorage`.
/// Header fields and tail bytes are immutable after creation; projections use the inline lock.
struct CompactStorageRef: @unchecked Sendable {
    let storage: CompactAttributedStorage
}

/// Single-allocation storage for ordinary attributed messages.
///
/// The tail stores `segmentCount` byte codes, then `localCount` local items (4 or 8 bytes each),
/// then `segmentCount / 8` UTF-16 group-boundary offsets (1, 2 or 4 bytes each). The inline lock
/// guards lazy projections only; reflow and indexed reads never take it.
final class CompactAttributedStorage: ManagedBuffer<CompactAttributedHeader, UInt8> {
    private static let narrowLocalBit: UInt16 = 1 << 0
    private static let endWidthShift: UInt16 = 1
    private static let endWidthMask: UInt16 = 0x3 << 1
    private static let simpleFastPathBit: UInt16 = 1 << 3
    private static let trailingHardBreakBit: UInt16 = 1 << 4
    private static let contiguousUTF8Bit: UInt16 = 1 << 5
    private static let matchesUTF8Bit: UInt16 = 1 << 6
    private static let emptyChunksBit: UInt16 = 1 << 7

    @inline(__always)
    private func field<Value>(_ keyPath: KeyPath<CompactAttributedHeader, Value>) -> Value {
        withUnsafeMutablePointerToHeader { UnsafePointer($0).pointer(to: keyPath)!.pointee }
    }

    var source: NSString { field(\.source) }
    var palette: CompactMeasurements.Palette? { field(\.palette) }
    var extras: CompactAttributedExtras? { field(\.extras) }
    var tabStopAdvance: Float { field(\.tabStopAdvance) }
    var discretionaryHyphenWidth: Float { field(\.discretionaryHyphenWidth) }
    var ascent: Float { field(\.ascent) }
    var descent: Float { field(\.descent) }
    var sourceLength: Int { Int(field(\.sourceLength)) }
    var segmentCount: Int { Int(field(\.segmentCount)) }
    var localCount: Int { Int(field(\.localCount)) }
    var flags: UInt16 { field(\.flags) }

    var narrowLocal: Bool { (flags & Self.narrowLocalBit) != 0 }
    var endWidth: Int { Int((flags & Self.endWidthMask) >> Self.endWidthShift) }
    var simpleLineWalkFastPath: Bool { (flags & Self.simpleFastPathBit) != 0 }
    var trailingHardBreak: Bool { (flags & Self.trailingHardBreakBit) != 0 }
    var sourceIsContiguousUTF8: Bool { (flags & Self.contiguousUTF8Bit) != 0 }
    var sourceMatchesUTF8: Bool { (flags & Self.matchesUTF8Bit) != 0 }
    var emptyChunks: Bool { (flags & Self.emptyChunksBit) != 0 }
    var itemStride: Int {
        narrowLocal ? MemoryLayout<UInt32>.stride : MemoryLayout<UInt64>.stride
    }
    var endStride: Int { endWidth == 0 ? 0 : (1 << (endWidth - 1)) }
    var totalSlotCount: Int { (palette?.items.count ?? 0) + localCount }

    var allocationBytes: Int {
        16 + MemoryLayout<CompactAttributedHeader>.stride + capacity
    }

    var spellingBytes: Int {
        let length = sourceLength
        guard length > 0 else { return 0 }
        let bytes: Int
        if sourceIsContiguousUTF8 {
            bytes = sourceMatchesUTF8 ? length : (source as String).utf8.count
        } else {
            bytes = length * 2
        }
        return bytes == 0 ? 0 : 32 + bytes
    }

    var baseOwnedBytes: Int {
        allocationBytes + spellingBytes + (extras?.bytes ?? 0)
    }

    var materializedBytes: Int {
        allocationBytes + (extras?.materializedBytes ?? 0)
    }

    private static func writeValue<T>(
        _ value: T, to dest: UnsafeMutableRawPointer, at offset: Int
    ) {
        Swift.withUnsafeBytes(of: value) { bytes in
            dest.advanced(by: offset).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
    }

    static func create(
        core: PreparedCore, text: SegmentText, metrics: VerticalMetrics, sourceLength: Int
    ) -> CompactAttributedStorage? {
        guard !text.hasExceptions,
            sourceLength == text.source.length,
            let sourceLen = UInt32(exactly: sourceLength),
            let segCount = UInt32(exactly: core.measurements.count)
        else { return nil }

        let count = Int(segCount)
        let groupCount = count / 8
        if count > 0, text.ends.count != groupCount { return nil }

        let extraLineEnds: LineEndAdvances?
        switch core.lineEnds {
        case .attributed(let hyphens, let zero):
            extraLineEnds = (hyphens.isEmpty && zero.bitPattern == 0) ? nil : core.lineEnds
        case .supplied(let fit, let paint):
            guard count == 0 && fit.isEmpty && paint.isEmpty else { return nil }
            extraLineEnds = nil
        }

        let extraChunks: PreparedLineChunks?
        let trailingHardBreak: Bool
        let emptyChunks: Bool
        switch core.chunks {
        case .single(let chunkCount, let trailing):
            guard chunkCount == count else { return nil }
            extraChunks = nil
            trailingHardBreak = trailing
            emptyChunks = false
        case .multiple:
            extraChunks = core.chunks
            trailingHardBreak = false
            emptyChunks = false
        case .supplied(let list):
            guard count == 0 && list.isEmpty else { return nil }
            extraChunks = nil
            trailingHardBreak = false
            emptyChunks = true
        }

        let extraBreakable: BreakableWidths?
        switch core.breakableWidths {
        case .sparse(_, let rows):
            extraBreakable = rows.isEmpty ? nil : core.breakableWidths
        case .dense(let rows):
            extraBreakable = (count == 0 && rows.isEmpty) ? nil : core.breakableWidths
        }

        let ascent: Float
        let descent: Float
        let extraVertical: VerticalMetrics?
        if case .uniform(let pair) = metrics {
            ascent = pair.ascent
            descent = pair.descent
            extraVertical = nil
        } else if count == 0 {
            ascent = 0
            descent = 0
            extraVertical = nil
        } else {
            ascent = 0
            descent = 0
            extraVertical = metrics
        }

        let palette: CompactMeasurements.Palette?
        let localCount: Int
        let narrowLocal: Bool
        switch core.measurements {
        case .shared(let shared):
            palette = shared.palette
            localCount = shared.exceptionCount
            narrowLocal = shared.exceptionStride == MemoryLayout<UInt32>.stride
        case .packedBytes(_, let items):
            palette = nil
            localCount = items.count
            narrowLocal = true
        case .bytes(_, let items):
            palette = nil
            localCount = items.count
            narrowLocal = false
        case .direct(let widths, _):
            guard count == 0 && widths.isEmpty && sourceLen == 0 else { return nil }
            palette = nil
            localCount = 0
            narrowLocal = true
        case .packedWords, .words, .compact:
            return nil
        }
        guard let localCount16 = UInt16(exactly: localCount) else { return nil }

        let endWidth: UInt16
        if groupCount == 0 {
            endWidth = 0
        } else {
            switch text.ends {
            case .bytes: endWidth = 1
            case .short: endWidth = 2
            case .medium: endWidth = 3
            case .wide: return nil
            }
        }

        let itemStride = narrowLocal ? MemoryLayout<UInt32>.stride : MemoryLayout<UInt64>.stride
        let endStride = endWidth == 0 ? 0 : (1 << (Int(endWidth) - 1))
        let tailBytes = count + localCount * itemStride + groupCount * endStride

        let extras = CompactAttributedExtras.make(
            vertical: extraVertical, chunks: extraChunks, lineEnds: extraLineEnds,
            breakableWidths: extraBreakable, graphemeEnds: text.graphemeEndsTable)

        var flags: UInt16 = endWidth << Self.endWidthShift
        if narrowLocal { flags |= Self.narrowLocalBit }
        if core.simpleLineWalkFastPath { flags |= Self.simpleFastPathBit }
        if trailingHardBreak { flags |= Self.trailingHardBreakBit }
        if text.sourceIsContiguousUTF8 { flags |= Self.contiguousUTF8Bit }
        if text.sourceMatchesUTF8 { flags |= Self.matchesUTF8Bit }
        if emptyChunks { flags |= Self.emptyChunksBit }

        let header = CompactAttributedHeader(
            source: text.source, palette: palette, extras: extras, projections: nil,
            tabStopAdvance: core.tabStopAdvance,
            discretionaryHyphenWidth: core.discretionaryHyphenWidth,
            ascent: ascent, descent: descent, sourceLength: sourceLen, segmentCount: segCount,
            lock: os_unfair_lock(), localCount: localCount16, flags: flags)

        let buffer = CompactAttributedStorage.create(minimumCapacity: tailBytes) { _ in header }
        let storage = unsafeDowncast(buffer, to: CompactAttributedStorage.self)
        storage.withUnsafeMutablePointerToElements { dest in
            let rawDest = UnsafeMutableRawPointer(dest)
            switch core.measurements {
            case .shared(let shared):
                let copyBytes = count + localCount * itemStride
                if copyBytes > 0 {
                    shared.storage.withUnsafeBytes { bytes in
                        rawDest.copyMemory(from: bytes.baseAddress!, byteCount: copyBytes)
                    }
                }
            case .packedBytes(let codes, let items):
                if count > 0 {
                    codes.withUnsafeBytes { bytes in
                        rawDest.copyMemory(from: bytes.baseAddress!, byteCount: count)
                    }
                }
                for i in 0..<localCount {
                    Self.writeValue(items[i].rawBits, to: rawDest, at: count + i * itemStride)
                }
            case .bytes(let codes, let items):
                if count > 0 {
                    codes.withUnsafeBytes { bytes in
                        rawDest.copyMemory(from: bytes.baseAddress!, byteCount: count)
                    }
                }
                for i in 0..<localCount {
                    Self.writeValue(items[i].key, to: rawDest, at: count + i * itemStride)
                }
            case .direct, .packedWords, .words, .compact:
                break
            }

            guard groupCount > 0 else { return }
            let endOffset = count + localCount * itemStride
            let byteCount = groupCount * endStride
            switch text.ends {
            case .bytes(let values):
                values.withUnsafeBytes {
                    rawDest.advanced(by: endOffset)
                        .copyMemory(from: $0.baseAddress!, byteCount: byteCount)
                }
            case .short(let values):
                values.withUnsafeBytes {
                    rawDest.advanced(by: endOffset)
                        .copyMemory(from: $0.baseAddress!, byteCount: byteCount)
                }
            case .medium(let values):
                values.withUnsafeBytes {
                    rawDest.advanced(by: endOffset)
                        .copyMemory(from: $0.baseAddress!, byteCount: byteCount)
                }
            case .wide:
                preconditionFailure("Unexpected wide TextEnds in compact storage")
            }
        }
        return storage
    }

    @inline(__always)
    private func localItem(at localIndex: Int) -> CompactMeasurements.Item {
        let offset = segmentCount + localIndex * itemStride
        return withUnsafeMutablePointerToElements { base in
            let raw = UnsafeRawPointer(base)
            if narrowLocal {
                let bits = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                return CompactMeasurements.PackedItem(rawBits: bits).unpacked()
            }
            let key = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            return CompactMeasurements.Item(
                width: Float(bitPattern: UInt32(truncatingIfNeeded: key)),
                units: UInt16(truncatingIfNeeded: key >> 32),
                kind: SegmentBreakKind(rawValue: UInt8(truncatingIfNeeded: key >> 48))!,
                metric: UInt8(truncatingIfNeeded: key >> 56))
        }
    }

    @inline(__always)
    func slotItem(_ slot: Int) -> CompactMeasurements.Item {
        if let palette {
            let items = palette.items
            if slot < items.count { return items[slot] }
            return localItem(at: slot - items.count)
        }
        return localItem(at: slot)
    }

    @inline(__always)
    func item(at index: Int) -> CompactMeasurements.Item {
        precondition(index >= 0 && index < segmentCount)
        let slot = withUnsafeMutablePointerToElements { Int($0[index]) }
        return slotItem(slot)
    }

    @inline(__always)
    private func groupBoundary(_ block: Int) -> Int {
        if block == 0 { return 0 }
        let baseOffset = segmentCount + localCount * itemStride
        let elementIndex = block - 1
        return withUnsafeMutablePointerToElements { base in
            let raw = UnsafeRawPointer(base)
            switch endWidth {
            case 1: return Int(base[baseOffset + elementIndex])
            case 2:
                return Int(
                    raw.loadUnaligned(
                        fromByteOffset: baseOffset + elementIndex * 2, as: UInt16.self))
            case 3:
                return Int(
                    raw.loadUnaligned(
                        fromByteOffset: baseOffset + elementIndex * 4, as: UInt32.self))
            default:
                preconditionFailure("Unexpected group boundary lookup")
            }
        }
    }

    func boundary(_ index: Int) -> Int {
        let block = index / 8
        var offset = groupBoundary(block)
        for i in (block * 8)..<index { offset += Int(item(at: i).units) }
        return offset
    }

    func length(at index: Int) -> Int { Int(item(at: index).units) }

    func string(at index: Int) -> String {
        let start = boundary(index)
        let length = Int(item(at: index).units)
        return source.substring(with: NSRange(location: start, length: length))
    }

    func prefixLength(at index: Int, graphemes: Int) -> Int {
        guard let extras, extras.breakableWidths?[index] != nil else {
            return string(at: index).prefix(graphemes).utf16.count
        }
        if !extras.graphemeEnds.isEmpty, let offsets = extras.graphemeEnds[index] {
            return offsets.boundary(min(graphemes, offsets.count))
        }
        return min(graphemes, length(at: index))
    }

    func metricPair(at index: Int) -> VerticalMetrics.Pair {
        if let vertical = extras?.vertical {
            return vertical.pair(at: index, in: .compact(CompactStorageRef(storage: self)))
        }
        return (ascent, descent)
    }

    var core: PreparedCore {
        let count = segmentCount
        let extras = self.extras
        let lineEnds = extras?.lineEnds ?? .attributed(hyphens: [:], zero: 0)
        let breakableWidths = extras?.breakableWidths ?? .sparse(count: count, rows: [:])
        let chunks: PreparedLineChunks
        if let stored = extras?.chunks {
            chunks = stored
        } else if emptyChunks {
            chunks = .supplied([])
        } else {
            chunks = .single(count, trailingHardBreak)
        }
        return PreparedCore(
            measurements: .compact(CompactStorageRef(storage: self)), lineEnds: lineEnds,
            simpleLineWalkFastPath: simpleLineWalkFastPath, breakableWidths: breakableWidths,
            discretionaryHyphenWidth: discretionaryHyphenWidth, tabStopAdvance: tabStopAdvance,
            chunks: chunks)
    }

    func scaledMeasurements(by factor: Float) -> CompactMeasurements {
        let count = segmentCount
        let codes = withUnsafeMutablePointerToElements { base in
            Array(UnsafeBufferPointer(start: base, count: count))
        }
        let items = (0..<totalSlotCount).map { slotItem($0).scaled(by: factor) }
        return .bytes(codes, items)
    }

    func scaled(by factor: Float) -> CompactAttributedStorage {
        let count = segmentCount
        let slots = totalSlotCount
        var items: [CompactMeasurements.Item] = []
        items.reserveCapacity(slots)
        var narrow = true
        for slot in 0..<slots {
            let scaled = slotItem(slot).scaled(by: factor)
            narrow = narrow && CompactMeasurements.PackedItem.fits(scaled)
            items.append(scaled)
        }
        let oldLocalCount = localCount
        let oldItemStride = itemStride
        let newItemStride = narrow ? MemoryLayout<UInt32>.stride : MemoryLayout<UInt64>.stride
        let groupCount = count / 8
        let endStride = self.endStride
        let tailBytes = count + slots * newItemStride + groupCount * endStride

        let oldExtras = extras
        let newLineEnds: LineEndAdvances?
        if let existing = oldExtras?.lineEnds {
            newLineEnds = existing.scaled(by: factor)
        } else {
            let zero = Float(0) * factor
            newLineEnds = zero.bitPattern == 0 ? nil : .attributed(hyphens: [:], zero: zero)
        }
        let newExtras = CompactAttributedExtras.make(
            vertical: oldExtras?.vertical?.scaled(by: factor),
            chunks: oldExtras?.chunks,
            lineEnds: newLineEnds,
            breakableWidths: oldExtras?.breakableWidths?.scaled(by: factor),
            graphemeEnds: oldExtras?.graphemeEnds ?? [:])

        var newFlags = flags & ~Self.narrowLocalBit
        if narrow { newFlags |= Self.narrowLocalBit }

        let header = CompactAttributedHeader(
            source: source, palette: nil, extras: newExtras, projections: nil,
            tabStopAdvance: tabStopAdvance * factor,
            discretionaryHyphenWidth: discretionaryHyphenWidth * factor,
            ascent: ascent * factor, descent: descent * factor,
            sourceLength: UInt32(sourceLength), segmentCount: UInt32(count),
            lock: os_unfair_lock(), localCount: UInt16(slots), flags: newFlags)

        let buffer = CompactAttributedStorage.create(minimumCapacity: tailBytes) { _ in header }
        let result = unsafeDowncast(buffer, to: CompactAttributedStorage.self)
        withUnsafeMutablePointerToElements { src in
            result.withUnsafeMutablePointerToElements { dst in
                let rawSrc = UnsafeRawPointer(src)
                let rawDst = UnsafeMutableRawPointer(dst)
                if count > 0 { rawDst.copyMemory(from: rawSrc, byteCount: count) }
                for i in 0..<slots {
                    let offset = count + i * newItemStride
                    if narrow {
                        Self.writeValue(
                            CompactMeasurements.PackedItem(items[i]).rawBits,
                            to: rawDst, at: offset)
                    } else {
                        Self.writeValue(items[i].key, to: rawDst, at: offset)
                    }
                }
                let endBytes = groupCount * endStride
                if endBytes > 0 {
                    let oldEndOffset = count + oldLocalCount * oldItemStride
                    let newEndOffset = count + slots * newItemStride
                    rawDst.advanced(by: newEndOffset)
                        .copyMemory(from: rawSrc.advanced(by: oldEndOffset), byteCount: endBytes)
                }
            }
        }
        return result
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
