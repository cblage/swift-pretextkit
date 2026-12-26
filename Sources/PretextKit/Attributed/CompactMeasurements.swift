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

        @inline(__always)
        func unpacked() -> Item {
            let kind = SegmentBreakKind(rawValue: UInt8((bits >> 26) & 7))!
            let metric = UInt8(((bits >> 29) & 1) | ((bits >> 30) & 2))
            return Item(
                width: Float(bitPattern: bits & Self.widthMask), units: units,
                kind: kind, metric: metric)
        }
    }

    case direct(widths: [Float], kinds: [SegmentBreakKind])
    case shared(SharedCodes)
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
        if case .shared(let shared) = self { return shared.palette }
        return nil
    }

    var startIndex: Int { 0 }

    var endIndex: Int {
        switch self {
        case .direct(let widths, _): return widths.count
        case .shared(let shared): return shared.count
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
        case .shared: return 0
        case .packedBytes(_, let items), .packedWords(_, let items):
            return preparedBufferBytes(items)
        case .bytes(_, let items), .words(_, let items): return preparedBufferBytes(items)
        }
    }

    var sharedBytes: Int {
        switch self {
        case .direct(_, let kinds): return preparedBufferBytes(kinds)
        case .shared(let shared): return preparedBufferBytes(shared.storage)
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
