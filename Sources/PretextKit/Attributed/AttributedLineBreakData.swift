import CoreGraphics
import Darwin

extension PreparedAttributedText {
    /// Extract the measurements for repeated line walks at this scale. The result can
    /// outlive the preparation. Keep the source mapping separately if you need to draw.
    public func lineBreakData() -> AttributedLineBreakData {
        AttributedLineBreakData(storage: LineBreakStorage.make(self))
    }
}

/// Immutable line-breaking measurements with the preparation's segment and grapheme
/// indices. This value owns no spelling, UTF-16 offsets, fonts or measurement cache.
public struct AttributedLineBreakData: @unchecked Sendable {
    fileprivate let storage: LineBreakStorage

    public var segmentCount: Int { storage.header.count }

    /// The break classification of one segment.
    public func kind(at index: Int) -> SegmentBreakKind {
        storage.read { $0.measurement(at: index).kind }
    }

    /// The measured width at the preparation's scale, before dynamic tab placement.
    public func width(at index: Int) -> Float {
        storage.read { scaledMeasurement($0.measurement(at: index).width, by: $0.header.scale) }
    }

    /// The measured ascent and descent of one segment.
    public func metrics(at index: Int) -> (ascent: Float, descent: Float) {
        storage.read { $0.metrics(at: index) }
    }

    /// Independent maxima over every touched segment, including a partial final word.
    public func lineMetrics(of line: LayoutLineRange) -> (ascent: CGFloat, descent: CGFloat) {
        storage.read { input in
            let count = input.segmentCount
            let first = min(line.start.segmentIndex, count)
            var last = min(line.end.segmentIndex, count)
            if line.end.graphemeIndex > 0 { last = min(last + 1, count) }
            guard first < last else { return (0, 0) }
            if input.header.pairCount == 1 {
                let pair = input.metrics(at: first)
                return (CGFloat(max(0, pair.ascent)), CGFloat(max(0, pair.descent)))
            }
            var ascent: Float = 0
            var descent: Float = 0
            for index in first..<last {
                let pair = input.metrics(at: index)
                ascent = max(ascent, pair.ascent)
                descent = max(descent, pair.descent)
            }
            return (CGFloat(ascent), CGFloat(descent))
        }
    }

    /// This value, its numeric allocation and all retained exceptional buffer capacities.
    /// Copies of the value share the same immutable storage.
    public var estimatedStorageBytes: Int {
        MemoryLayout<Self>.stride + malloc_size(Unmanaged.passUnretained(storage).toOpaque())
            + (storage.header.extras?.bytes ?? 0)
    }
}

/// Walk one line from the same cursor as the attributed preparation. Pass the returned
/// end cursor to continue. The optional tab interval is in the line's final coordinates.
public func layoutNextLine(
    _ prepared: AttributedLineBreakData,
    start: LayoutCursor,
    maxWidth: CGFloat,
    tabStopAdvance: CGFloat? = nil
) -> LayoutLineRange? {
    prepared.storage.read { input in
        input.nextLine(
            start: start, maxWidth: Float(maxWidth), scale: input.header.scale,
            tabStopAdvance: tabStopAdvance.map { Float($0) })
    }
}

// MARK: - Numeric storage

/// A compact preparation stores its measurement table and spelling in one allocation.
/// Only the separate numeric buffers for overflow and exceptional advances can be shared.
private final class LineBreakExtras: Sendable {
    let widths: BreakableWidths
    let ends: LineEndAdvances

    init?(_ core: PreparedCore) {
        guard !core.measurements.isEmpty else { return nil }
        if case .sparse(_, let rows) = core.breakableWidths, rows.isEmpty,
            case .attributed(let hyphens, let zero) = core.lineEnds,
            hyphens.isEmpty, zero.bitPattern == 0
        {
            return nil
        }
        widths = core.breakableWidths
        ends = core.lineEnds
    }

    var bytes: Int {
        malloc_size(Unmanaged.passUnretained(self).toOpaque())
            + widths.bufferBytes + ends.bufferBytes
    }
}

private struct LineBreakHeader {
    let count: Int
    let rowOffset: Int
    let extras: LineBreakExtras?
    let tab: Float
    let hyphen: Float
    let scale: Float?
    // Zero denotes dense metrics, one denotes a uniform pair. Other counts use row selectors.
    let pairCount: UInt16
    let codeStride: UInt8
    let rowStride: UInt8
}

/// The creating worker initializes the tail once. All subsequent access borrows a read-only
/// pointer for the duration of a lookup or a complete line walk.
private final class LineBreakStorage: ManagedBuffer<LineBreakHeader, UInt8> {
    typealias Item = CompactMeasurements.Item
    typealias Packed = CompactMeasurements.PackedItem

    func read<Result>(_ body: (LineBreakReader) -> Result) -> Result {
        withUnsafeMutablePointerToElements { base in
            body(LineBreakReader(header: header, bytes: UnsafeRawPointer(base)))
        }
    }

    /// A code table pays for itself only if it saves more row bytes than the codes cost.
    /// Direct rows cover any number of distinct measurements.
    private static func index(_ items: [Item], stride: Int) -> (
        codes: [UInt16], rows: [Item], codeStride: Int
    ) {
        var slots: [UInt64: UInt16] = [:]
        var rows: [Item] = []
        var codes: [UInt16] = []
        codes.reserveCapacity(items.count)
        var codeStride = 1
        for item in items {
            let key = item.key
            if let slot = slots[key] {
                codes.append(slot)
            } else {
                if rows.count > Int(UInt8.max) { codeStride = 2 }
                guard let slot = UInt16(exactly: rows.count),
                    items.count * codeStride + (rows.count + 1) * stride < items.count * stride
                else { return ([], items, 0) }
                slots[key] = slot
                rows.append(item)
                codes.append(slot)
            }
        }
        return (codes, rows, codeStride)
    }

    /// Widths and hidden advances stay at the same scale as the walk's operands. The
    /// vertical pairs already include the final scale and compare by exact Float bits.
    static func make(_ prepared: PreparedAttributedText) -> LineBreakStorage {
        let core = prepared.measuredCore
        let count = core.measurements.count
        var items: [Item] = []
        items.reserveCapacity(count)
        var pairs: [UInt64] = []
        var selectors: [UInt64: UInt8] = [:]
        var dense = false
        var rowStride = 4
        for index in 0..<count {
            let pair = prepared.metrics(at: index)
            let bits = UInt64(pair.ascent.bitPattern) << 32 | UInt64(pair.descent.bitPattern)
            let selector: UInt8
            if dense {
                pairs.append(bits)
                selector = 0
            } else if pairs.first == bits {
                selector = 0
            } else if let known = selectors[bits] {
                selector = known
            } else if let slot = UInt8(exactly: pairs.count) {
                pairs.append(bits)
                selectors[bits] = slot
                selector = slot
            } else {
                // Every segment now has its own pair. No selector is needed for lookup.
                pairs = items.map { pairs[Int($0.metric)] }
                pairs.append(bits)
                dense = true
                selector = 0
            }
            let measured = core.measurements[index]
            let item = Item(width: measured.width, units: 0, kind: measured.kind, metric: selector)
            if !Packed.fits(item) { rowStride = 6 }
            items.append(item)
        }

        // Codes, metric pairs and rows occupy consecutive bytes. Neither the pairs nor
        // the rows require alignment. Wide rows keep the Float bits and both full tags.
        let table = index(items, stride: rowStride)
        let pairOffset = table.codes.count * table.codeStride
        let rowOffset = pairOffset + pairs.count * MemoryLayout<UInt64>.stride
        let size = rowOffset + table.rows.count * rowStride
        let header = LineBreakHeader(
            count: count, rowOffset: rowOffset, extras: LineBreakExtras(core),
            tab: core.tabStopAdvance, hyphen: core.discretionaryHyphenWidth,
            scale: prepared.scaleFactor, pairCount: dense ? 0 : UInt16(pairs.count),
            codeStride: UInt8(table.codeStride), rowStride: UInt8(rowStride))
        let buffer = create(minimumCapacity: size) { _ in header }
        let storage = unsafeDowncast(buffer, to: LineBreakStorage.self)
        storage.withUnsafeMutablePointerToElements { base in
            let raw = UnsafeMutableRawPointer(base)
            for index in table.codes.indices {
                if table.codeStride == 1 {
                    base[index] = UInt8(table.codes[index])
                } else {
                    raw.storeBytes(of: table.codes[index], toByteOffset: index * 2, as: UInt16.self)
                }
            }
            for index in pairs.indices {
                raw.storeBytes(
                    of: pairs[index], toByteOffset: pairOffset + index * 8, as: UInt64.self)
            }
            for index in table.rows.indices {
                let offset = rowOffset + index * rowStride
                let item = table.rows[index]
                if rowStride == 4 {
                    raw.storeBytes(of: Packed(item).rawBits, toByteOffset: offset, as: UInt32.self)
                } else {
                    raw.storeBytes(of: item.width.bitPattern, toByteOffset: offset, as: UInt32.self)
                    base[offset + 4] = item.kind.rawValue
                    base[offset + 5] = item.metric
                }
            }
        }
        return storage
    }
}

// MARK: - Borrowed line input

struct LineBreakReader: SingleLineInput {
    fileprivate let header: LineBreakHeader
    fileprivate let bytes: UnsafeRawPointer

    var segmentCount: Int { header.count }
    var tabStopAdvance: Float { header.tab }

    // A supplied table can override even a text or glue advance. Only an attributed
    // table shares one zero for all hanging breaks, including after repeated scaling.
    var attributedZero: Float? {
        guard let extras = header.extras else { return 0 }
        guard case .attributed(_, let zero) = extras.ends else { return nil }
        return zero
    }

    @inline(__always)
    private func rowOffset(at index: Int) -> Int {
        precondition(index >= 0 && index < segmentCount)
        let row: Int
        switch header.codeStride {
        case 0: row = index
        case 1: row = Int(bytes.load(fromByteOffset: index, as: UInt8.self))
        default: row = Int(bytes.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self))
        }
        return header.rowOffset + row * Int(header.rowStride)
    }

    @inline(__always)
    func measurement(at index: Int) -> CompactMeasurements.Item {
        let offset = rowOffset(at: index)
        let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        if header.rowStride == 4 {
            return CompactMeasurements.PackedItem(rawBits: bits).unpacked()
        }
        let kind = bytes.load(fromByteOffset: offset + 4, as: UInt8.self)
        let selector = bytes.load(fromByteOffset: offset + 5, as: UInt8.self)
        return CompactMeasurements.Item(
            width: Float(bitPattern: bits), units: 0, kind: SegmentBreakKind(rawValue: kind)!,
            metric: selector)
    }

    @inline(__always)
    func metrics(at index: Int) -> VerticalMetrics.Pair {
        precondition(index >= 0 && index < segmentCount)
        let pair: Int
        switch header.pairCount {
        case 0: pair = index
        case 1: pair = 0
        default:
            let offset = rowOffset(at: index)
            if header.rowStride == 4 {
                let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                pair = Int(CompactMeasurements.PackedItem(rawBits: bits).metric)
            } else {
                pair = Int(bytes.load(fromByteOffset: offset + 5, as: UInt8.self))
            }
        }
        let offset = segmentCount * Int(header.codeStride) + pair * MemoryLayout<UInt64>.stride
        let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
        return (
            Float(bitPattern: UInt32(bits >> 32)),
            Float(bitPattern: UInt32(truncatingIfNeeded: bits))
        )
    }

    func graphemeWidths(at index: Int) -> BreakableWidths.Row? {
        header.extras?.widths[index]
    }

    @inline(__always)
    func fitAdvance(at index: Int, item: CompactMeasurements.Item) -> Float {
        if case .supplied(let fit, _)? = header.extras?.ends { return fit[index] }
        switch item.kind {
        case .text, .glue: return item.width
        case .softHyphen:
            if case .attributed(let hyphens, _)? = header.extras?.ends {
                return hyphens[index] ?? header.hyphen
            }
            return header.hyphen
        case .space, .preservedSpace, .tab, .hardBreak, .zeroWidthBreak:
            if case .attributed(_, let zero)? = header.extras?.ends { return zero }
            return 0
        }
    }

    func paintAdvance(at index: Int, item: CompactMeasurements.Item) -> Float {
        if case .supplied(_, let paint)? = header.extras?.ends { return paint[index] }
        return fitAdvance(at: index, item: item)
    }
}
