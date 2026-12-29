import CoreGraphics

/// Retained native array storage, including the allocation header when there is a buffer.
func preparedBufferBytes<Element>(_ array: [Element]) -> Int {
    array.capacity == 0 ? 0 : 32 + array.capacity * MemoryLayout<Element>.stride
}

/// Scale each measured operand before a line adds or compares it. A native walk reads it as-is.
func scaledMeasurement(_ value: Float, by factor: Float?) -> Float {
    guard let factor else { return value }
    return value * factor
}

// MARK: - Internal Core

/// Plain and caller-supplied cores can have distinct fit and paint advances. Attributed
/// preparations need only the exceptions to the first font's soft-hyphen measurement.
enum LineEndAdvances: Sendable {
    case supplied(fit: [Float], paint: [Float])
    case attributed(hyphens: [Int: Float], zero: Float = 0)

    private static func shared(_ fit: [Float], _ paint: [Float]) -> Bool {
        fit.withUnsafeBufferPointer { left in
            paint.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    var bufferBytes: Int {
        switch self {
        case .supplied(let fit, let paint):
            return preparedBufferBytes(fit)
                + (Self.shared(fit, paint) ? 0 : preparedBufferBytes(paint))
        case .attributed(let hyphens, _):
            return hyphens.isEmpty ? 0 : 64 + hyphens.capacity * MemoryLayout<(Int, Float)>.stride
        }
    }

    func scaled(by factor: Float) -> Self {
        switch self {
        case .supplied(let fit, let paint):
            let scaled = fit.map { $0 * factor }
            return .supplied(
                fit: scaled, paint: Self.shared(fit, paint) ? scaled : paint.map { $0 * factor })
        case .attributed(let hyphens, let zero):
            // Carry the actual product even for zero to preserve the sign at each scale.
            return .attributed(hyphens: hyphens.mapValues { $0 * factor }, zero: zero * factor)
        }
    }
}

/// Internal storage shared by both `PreparedText` and `PreparedTextWithSegments`.
/// Contains all cached segment widths and metadata needed for arithmetic reflow.
struct PreparedCore: @unchecked Sendable {
    /// Direct or indexed widths and break kinds in the same segment space.
    let measurements: CompactMeasurements

    /// Width of a visible hyphen `-` in the current font.
    /// Used when a soft-hyphen break is chosen.
    let discretionaryHyphenWidth: Float

    let lineEnds: LineEndAdvances

    /// Tab stop advance: `spaceWidth * 8`.
    let tabStopAdvance: Float

    /// Per-grapheme widths for segments that may need overflow-wrap breaking.
    /// `nil` for segments that don't need grapheme-level breaking.
    let breakableWidths: BreakableWidths

    /// True if all segments are text, space, or zero-width-break —
    /// enables a stripped-down fast-path line walker.
    let simpleLineWalkFastPath: Bool

    /// Hard-break chunk boundaries. Normal text has one chunk covering everything.
    /// Pre-wrap text with `\n` characters splits into multiple chunks.
    let chunks: PreparedLineChunks

    init(
        measurements: CompactMeasurements,
        lineEnds: LineEndAdvances,
        simpleLineWalkFastPath: Bool,
        breakableWidths: BreakableWidths,
        discretionaryHyphenWidth: Float,
        tabStopAdvance: Float,
        chunks: PreparedLineChunks
    ) {
        self.measurements = measurements
        self.discretionaryHyphenWidth = discretionaryHyphenWidth
        self.lineEnds = lineEnds
        self.tabStopAdvance = tabStopAdvance
        self.breakableWidths = breakableWidths
        self.simpleLineWalkFastPath = simpleLineWalkFastPath
        self.chunks = chunks
    }

    @inline(__always)
    func fitAdvance(at index: Int, item: CompactMeasurements.Item) -> Float {
        switch lineEnds {
        case .supplied(let fit, _): return fit[index]
        case .attributed(let hyphens, let zero):
            switch item.kind {
            case .text, .glue: return item.width
            case .softHyphen: return hyphens[index] ?? discretionaryHyphenWidth
            case .space, .preservedSpace, .tab, .hardBreak, .zeroWidthBreak: return zero
            }
        }
    }

    func fitAdvance(at index: Int) -> Float {
        fitAdvance(at: index, item: measurements[index])
    }

    func paintAdvance(at index: Int, item: CompactMeasurements.Item) -> Float {
        if case .supplied(_, let paint) = lineEnds { return paint[index] }
        return fitAdvance(at: index, item: item)
    }

    func paintAdvance(at index: Int) -> Float {
        paintAdvance(at: index, item: measurements[index])
    }

    /// An indexed view shares the supplied array or derives each attributed advance on demand.
    enum AdvanceView: RandomAccessCollection, Sendable {
        case supplied([Float])
        case attributed(PreparedCore)

        var startIndex: Int { 0 }

        var endIndex: Int {
            switch self {
            case .supplied(let values): return values.count
            case .attributed(let core): return core.measurements.count
            }
        }

        subscript(index: Int) -> Float {
            switch self {
            case .supplied(let values): return values[index]
            case .attributed(let core): return core.fitAdvance(at: index)
            }
        }
    }

    var lineEndFitAdvances: AdvanceView {
        if case .supplied(let fit, _) = lineEnds { return .supplied(fit) }
        return .attributed(self)
    }

    var lineEndPaintAdvances: AdvanceView {
        if case .supplied(_, let paint) = lineEnds { return .supplied(paint) }
        return .attributed(self)
    }

    var measurementBytes: Int {
        measurements.valueBytes + lineEnds.bufferBytes + breakableWidths.bufferBytes
    }

    /// The same core at another size: every width and advance multiplied by
    /// `factor` — pure arithmetic, no measuring — for text whose fonts scale
    /// uniformly. Kinds, chunks, and the fast-path flag are unchanged.
    func scaled(by factor: Float, scaledWidths: [Float]? = nil) -> PreparedCore {
        PreparedCore(
            measurements: measurements.scaled(by: factor, scaledWidths: scaledWidths),
            lineEnds: lineEnds.scaled(by: factor),
            simpleLineWalkFastPath: simpleLineWalkFastPath,
            breakableWidths: breakableWidths.scaled(by: factor),
            discretionaryHyphenWidth: discretionaryHyphenWidth * factor,
            tabStopAdvance: tabStopAdvance * factor,
            chunks: chunks
        )
    }
}

extension PreparedCore {
    init(
        widths: [Float], lineEndFitAdvances: [Float], lineEndPaintAdvances: [Float],
        kinds: [SegmentBreakKind], simpleLineWalkFastPath: Bool,
        breakableWidths: BreakableWidths, discretionaryHyphenWidth: Float,
        tabStopAdvance: Float, chunks: [PreparedLineChunk]
    ) {
        self.init(
            measurements: .direct(widths: widths, kinds: kinds),
            lineEnds: .supplied(fit: lineEndFitAdvances, paint: lineEndPaintAdvances),
            simpleLineWalkFastPath: simpleLineWalkFastPath,
            breakableWidths: breakableWidths, discretionaryHyphenWidth: discretionaryHyphenWidth,
            tabStopAdvance: tabStopAdvance, chunks: .supplied(chunks))
    }

    /// The plain-text builder supplies a dense array, including unbreakable positions.
    init(
        widths: [Float], lineEndFitAdvances: [Float], lineEndPaintAdvances: [Float],
        kinds: [SegmentBreakKind], simpleLineWalkFastPath: Bool,
        breakableWidths: [ContiguousArray<Float>?], discretionaryHyphenWidth: Float,
        tabStopAdvance: Float, chunks: [PreparedLineChunk]
    ) {
        self.init(
            widths: widths, lineEndFitAdvances: lineEndFitAdvances,
            lineEndPaintAdvances: lineEndPaintAdvances, kinds: kinds,
            simpleLineWalkFastPath: simpleLineWalkFastPath,
            breakableWidths: .dense(breakableWidths),
            discretionaryHyphenWidth: discretionaryHyphenWidth, tabStopAdvance: tabStopAdvance,
            chunks: chunks)
    }
}

/// Only segments with a measured overflow break need a row. A dense array costs less
/// when most segments have one. Both representations index the same segment space.
enum BreakableWidths: RandomAccessCollection, Sendable {
    typealias Row = ContiguousArray<Float>

    /// Only the builder for one preparation holds the lookup. A row has no spelling or style.
    struct RowPool {
        private struct Key: Hashable {
            let row: Row

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.row.count == rhs.row.count
                    && lhs.row.elementsEqual(rhs.row) {
                        $0.bitPattern == $1.bitPattern
                    }
            }

            func hash(into hasher: inout Hasher) {
                row.withUnsafeBufferPointer { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
            }
        }

        private var first: Key?
        private var known: Set<Key> = []

        mutating func share(_ row: Row) -> Row {
            let key = Key(row: row)
            // A single distinct row needs no hash table, even when it occurs many times.
            guard let first else {
                self.first = key
                return row
            }
            if known.isEmpty {
                if first == key { return first.row }
                known.insert(first)
            }
            return known.insert(key).memberAfterInsert.row
        }
    }

    case dense([Row?])
    case sparse(count: Int, rows: [Int: Row])

    init(count: Int, rows: [Int: Row]) {
        let denseBytes = 32 + count * MemoryLayout<Row?>.stride
        if Self.tableBytes(rows) < denseBytes {
            self = .sparse(count: count, rows: rows)
        } else {
            var dense = [Row?](repeating: nil, count: count)
            for (index, row) in rows { dense[index] = row }
            self = .dense(dense)
        }
    }

    var startIndex: Int { 0 }

    var endIndex: Int {
        switch self {
        case .dense(let rows): return rows.count
        case .sparse(let count, _): return count
        }
    }

    subscript(index: Int) -> Row? {
        switch self {
        case .dense(let rows): return rows[index]
        case .sparse(_, let rows): return rows.isEmpty ? nil : rows[index]
        }
    }

    private static func tableBytes(_ rows: [Int: Row]) -> Int {
        rows.isEmpty ? 0 : 64 + rows.capacity * MemoryLayout<(Int, Row)>.stride
    }

    // The collection keeps all native buffers alive throughout a count or scale. Equal
    // elements in separately supplied buffers still occupy separate allocations.
    private static func bufferID(_ row: Row) -> UInt {
        row.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
    }

    var bufferBytes: Int {
        var first: UInt?
        var others = Set<UInt>()
        func bytes(_ row: Row) -> Int {
            guard row.capacity > 0 else { return 0 }
            let id = Self.bufferID(row)
            if let first {
                guard first != id, others.insert(id).inserted else { return 0 }
            } else {
                first = id
            }
            return 32 + row.capacity * MemoryLayout<Float>.stride
        }
        switch self {
        case .dense(let rows):
            var size = preparedBufferBytes(rows)
            for case let row? in rows { size += bytes(row) }
            return size
        case .sparse(_, let rows):
            return rows.values.reduce(Self.tableBytes(rows)) { $0 + bytes($1) }
        }
    }

    func scaled(by factor: Float) -> Self {
        var copies: [UInt: Row] = [:]
        func scale(_ row: Row) -> Row {
            let id = Self.bufferID(row)
            if let copy = copies[id] { return copy }
            var result = Row()
            result.reserveCapacity(row.count)
            for width in row { result.append(width * factor) }
            copies[id] = result
            return result
        }
        switch self {
        case .dense(let rows): return .dense(rows.map { $0.map(scale) })
        case .sparse(let count, let rows):
            return .sparse(count: count, rows: rows.mapValues(scale))
        }
    }
}

/// Each attributed chunk starts at the preceding consumed end. All but the last consume a
/// hard break, and the final flag distinguishes a trailing hard break from ordinary text.
enum PreparedLineChunks: RandomAccessCollection, Sendable {
    case supplied([PreparedLineChunk])
    case single(Int, Bool)
    case multiple(TextEnds, Bool)

    init(attributed kinds: [SegmentBreakKind]) {
        let count = kinds.count
        guard count > 0 else {
            self = .supplied([])
            return
        }
        let trailingBreak = kinds.last == .hardBreak
        guard let first = kinds.firstIndex(of: .hardBreak), first + 1 < count else {
            self = .single(count, trailingBreak)
            return
        }
        var ends = TextEnds.Builder(count: 0, maximum: count)
        for index in first..<count where kinds[index] == .hardBreak {
            ends.append(index + 1)
        }
        if !trailingBreak { ends.append(count) }
        self = .multiple(ends.frozen, trailingBreak)
    }

    var startIndex: Int { 0 }

    var endIndex: Int {
        switch self {
        case .supplied(let chunks): return chunks.count
        case .single: return 1
        case .multiple(let ends, _): return ends.count
        }
    }

    subscript(index: Int) -> PreparedLineChunk {
        let start: Int
        let consumed: Int
        let hardBreak: Bool
        switch self {
        case .supplied(let chunks): return chunks[index]
        case .single(let count, let trailingBreak):
            precondition(index == 0)
            start = 0
            consumed = count
            hardBreak = trailingBreak
        case .multiple(let ends, let trailingBreak):
            start = ends.boundary(index)
            consumed = ends.boundary(index + 1)
            hardBreak = index + 1 < ends.count || trailingBreak
        }
        return PreparedLineChunk(
            startSegmentIndex: start, endSegmentIndex: hardBreak ? consumed - 1 : consumed,
            consumedEndSegmentIndex: consumed)
    }

    var bufferBytes: Int {
        switch self {
        case .supplied(let chunks): return preparedBufferBytes(chunks)
        case .single: return 0
        case .multiple(let ends, _): return ends.bufferBytes
        }
    }
}

/// A contiguous region between hard breaks.
struct PreparedLineChunk: Sendable {
    let startSegmentIndex: Int
    let endSegmentIndex: Int
    /// Includes the hard-break segment itself (for the line walker to consume it).
    let consumedEndSegmentIndex: Int
}

// MARK: - Public Types

/// The opaque result of `prepare()`.
///
/// Contains all cached segment widths and metadata needed for `layout()` to
/// compute line count and height using pure arithmetic — no CoreText calls,
/// no string work, no allocations.
///
/// Thread-safe and immutable after creation.
public struct PreparedText: @unchecked Sendable {
    let core: PreparedCore
}

/// Rich variant of `PreparedText` that also exposes segment text arrays
/// for custom rendering via `layoutWithLines()`, `walkLineRanges()`, and `layoutNextLine()`.
public struct PreparedTextWithSegments: @unchecked Sendable {
    let core: PreparedCore

    /// The text of each segment, in order.
    public let segments: [String]

    /// The break kind of each segment.
    public var kinds: [SegmentBreakKind] {
        if case .direct(_, let kinds) = core.measurements { return kinds }
        return core.measurements.map(\.kind)
    }

    /// The measured width of each segment.
    public var widths: [Float] {
        if case .direct(let widths, _) = core.measurements { return widths }
        return core.measurements.map(\.width)
    }
}
