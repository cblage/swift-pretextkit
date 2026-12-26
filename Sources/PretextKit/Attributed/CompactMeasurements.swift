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
        private let bits: UInt32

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
        metrics: inout VerticalMetrics
    ) -> Self {
        let direct = Self.direct(widths: widths, kinds: kinds)
        let count = widths.count
        guard count > 0 else { return direct }
        let directBytes =
            direct.valueBytes + direct.sharedBytes + ends.bufferBytes + metrics.indexBytes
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

        // The growing dictionary and spare table capacity belong only to preparation.
        let result: Self
        if narrow {
            let items = table.map(PackedItem.init)
            result = words.isEmpty ? .packedBytes(bytes, items) : .packedWords(words, items)
        } else {
            let items = table.withUnsafeBufferPointer { Array($0) }
            result = words.isEmpty ? .bytes(bytes, items) : .words(words, items)
        }
        let boundaries = offsets.frozen
        guard result.valueBytes + result.sharedBytes + boundaries.bufferBytes < directBytes else {
            return direct
        }
        ends = boundaries
        if case .indexed(let pairs, _) = metrics { metrics = .inline(pairs) }
        return result
    }

    var startIndex: Int { 0 }

    var endIndex: Int {
        switch self {
        case .direct(let widths, _): return widths.count
        case .packedBytes(let codes, _), .bytes(let codes, _): return codes.count
        case .packedWords(let codes, _), .words(let codes, _): return codes.count
        }
    }

    @inline(__always)
    subscript(index: Int) -> Item {
        switch self {
        case .direct(let widths, let kinds):
            return Item(width: widths[index], units: 0, kind: kinds[index], metric: 0)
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
        case .packedBytes(_, let items), .packedWords(_, let items):
            return preparedBufferBytes(items)
        case .bytes(_, let items), .words(_, let items): return preparedBufferBytes(items)
        }
    }

    var sharedBytes: Int {
        switch self {
        case .direct(_, let kinds): return preparedBufferBytes(kinds)
        case .packedBytes(let codes, _), .bytes(let codes, _): return preparedBufferBytes(codes)
        case .packedWords(let codes, _), .words(let codes, _): return preparedBufferBytes(codes)
        }
    }

    func scaled(by factor: Float, scaledWidths: [Float]?) -> Self {
        switch self {
        case .direct(let widths, let kinds):
            return .direct(widths: scaledWidths ?? widths.map { $0 * factor }, kinds: kinds)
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
