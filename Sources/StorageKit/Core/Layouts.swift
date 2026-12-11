import CoreGraphics
import Foundation

/// What a chart segment stands for.
public enum Segment: Sendable, Hashable {
    case folder(Folder)
    /// The files directly inside a folder, as one block.
    case files(Folder)

    public var folder: Folder {
        switch self {
        case .folder(let f), .files(let f): f
        }
    }

    public var size: Int64 {
        switch self {
        case .folder(let f): f.size
        case .files(let f): f.looseBytes
        }
    }

    public var name: String {
        switch self {
        case .folder(let f): f.name
        case .files: String(localized: "Files")
        }
    }

    public var path: String {
        switch self {
        case .folder(let f): f.path
        case .files(let f): f.path
        }
    }

    public static func == (a: Segment, b: Segment) -> Bool {
        switch (a, b) {
        case (.folder(let x), .folder(let y)), (.files(let x), .files(let y)): x === y
        default: false
        }
    }

    public func hash(into h: inout Hasher) {
        switch self {
        case .folder(let f):
            h.combine(0)
            h.combine(ObjectIdentifier(f))
        case .files(let f):
            h.combine(1)
            h.combine(ObjectIdentifier(f))
        }
    }
}

/// The pieces of one folder worth drawing, largest first. Sizes are summed
/// from the parts rather than read from `size`, so a folder whose subtrees
/// are still streaming in charts what's known so far.
///
/// A finished folder keeps its contents largest first (`Folder.finish()`),
/// so the parts are taken in that order and sorted only when they aren't:
/// a folder of tens of thousands is charted on every step into it.
public func chartParts(of folder: Folder, include: (Folder) -> Bool = { _ in true }) -> [Segment] {
    var parts: [Segment] = []
    parts.reserveCapacity(folder.subfolders.count + 1)
    var ordered = true
    var previous = Int64.max
    for f in folder.subfolders where include(f) {
        let size = f.size
        guard size > 0 else { continue }
        if size > previous { ordered = false }
        previous = size
        parts.append(.folder(f))
    }
    let loose = folder.looseBytes
    if loose > 0 {
        if ordered {
            var low = 0, high = parts.count
            while low < high {
                let mid = (low + high) / 2
                if parts[mid].size >= loose { low = mid + 1 } else { high = mid }
            }
            parts.insert(.files(folder), at: low)
        } else {
            parts.append(.files(folder))
        }
    }
    return ordered ? parts : parts.sorted { $0.size > $1.size }
}

/// The first ranks plus the count and size of everything they stand for.
public struct RankedChartParts: Sendable {
    public let shown: [Segment]
    public let count: Int
    public let bytes: Int64

    public init(of folder: Folder, limit: Int, include: ((Folder) -> Bool)? = nil) {
        let limit = max(0, limit)
        guard include == nil, folder.isFinished else {
            let parts = chartParts(of: folder, include: include ?? { _ in true })
            shown = Array(parts.prefix(limit))
            count = parts.count
            bytes = parts.reduce(0) { $0 + $1.size }
            return
        }

        let children = folder.subfolders
        var firstEmpty = children.count
        if children.last?.size == 0 {
            var low = 0
            while low < firstEmpty {
                let mid = low + (firstEmpty - low) / 2
                if children[mid].size > 0 { low = mid + 1 } else { firstEmpty = mid }
            }
        }
        let loose = folder.looseBytes
        count = firstEmpty + (loose > 0 ? 1 : 0)
        bytes = folder.size
        var ranked = children.prefix(min(firstEmpty, limit)).map(Segment.folder)
        if loose > 0 {
            let rank = ranked.firstIndex { $0.size < loose } ?? ranked.count
            if rank < limit {
                if ranked.count == limit { ranked.removeLast() }
                ranked.insert(.files(folder), at: rank)
            }
        }
        shown = ranked
    }
}

// MARK: - Treemap

/// Squarified treemap (after Bruls, Huizing & van Wijk): lay rectangles out
/// in rows along the shorter side, growing a row only while that keeps its
/// cells closer to square.
public enum Squarify {
    /// Rectangles for `values` (any order) inside `rect`; zero values get an
    /// empty rect. Areas are proportional to the values.
    public static func layout(_ values: [Double], in rect: CGRect) -> [CGRect] {
        var out = Array(repeating: CGRect.zero, count: values.count)
        let total = values.reduce(0) { $0 + max($1, 0) }
        guard total > 0, rect.width > 0, rect.height > 0 else { return out }

        let scale = Double(rect.width * rect.height) / total
        // Largest first is what makes the rows square up.
        let order = values.indices.filter { values[$0] > 0 }.sorted { values[$0] > values[$1] }
        var free = rect
        var row: [Int] = []
        var rowArea = 0.0

        func worst(_ items: [Int], _ area: Double, side: Double) -> Double {
            guard area > 0, side > 0 else { return .infinity }
            var maxA = 0.0
            var minA = Double.infinity
            for i in items {
                let a = values[i] * scale
                maxA = max(maxA, a)
                minA = min(minA, a)
            }
            let s2 = side * side
            let a2 = area * area
            return max(s2 * maxA / a2, a2 / (s2 * minA))
        }

        func place(_ items: [Int], _ area: Double) {
            let horizontal = free.width >= free.height  // strip down the left edge
            let thickness = CGFloat(area / Double(horizontal ? free.height : free.width))
            var offset: CGFloat = 0
            for i in items {
                let length = CGFloat(values[i] * scale) / thickness
                out[i] =
                    horizontal
                    ? CGRect(x: free.minX, y: free.minY + offset, width: thickness, height: length)
                    : CGRect(x: free.minX + offset, y: free.minY, width: length, height: thickness)
                offset += length
            }
            free =
                horizontal
                ? CGRect(x: free.minX + thickness, y: free.minY, width: max(0, free.width - thickness), height: free.height)
                : CGRect(x: free.minX, y: free.minY + thickness, width: free.width, height: max(0, free.height - thickness))
        }

        for i in order {
            let side = Double(min(free.width, free.height))
            let area = values[i] * scale
            if row.isEmpty || worst(row + [i], rowArea + area, side: side) <= worst(row, rowArea, side: side) {
                row.append(i)
                rowArea += area
            } else {
                place(row, rowArea)
                row = [i]
                rowArea = area
            }
        }
        if !row.isEmpty { place(row, rowArea) }
        return out
    }
}

// MARK: - Sunburst

/// One ring segment. Angles in radians, clockwise from 12 o'clock.
public struct Arc: Sendable, Identifiable {
    public let segment: Segment
    public let depth: Int  // 1 = innermost ring
    public let start: Double
    public let end: Double
    /// Which top-level slice it belongs to, for coloring by folder.
    public let branch: Int
    public var id: Segment { segment }
}

public enum Sunburst {
    /// Rings for `folder` out to `rings` levels. Segments narrower than
    /// `minAngle` are dropped (they'd be sub-pixel) — their space stays empty
    /// rather than being reassigned, so angles stay true to size.
    ///
    /// `include` hides folders, such as those a running scan hasn't
    /// measured yet; without it, a finished folder is read in the order it
    /// keeps and only up to its first part too thin to draw, so the cost is
    /// what is drawn, not what the folders hold.
    public static func layout(
        _ folder: Folder, rings: Int = 4, minAngle: Double = 0.004, include: ((Folder) -> Bool)? = nil
    ) -> [Arc] {
        var arcs: [Arc] = []
        func walk(_ f: Folder, depth: Int, start: Double, span: Double, branch: Int?) {
            var a = start, i = 0
            /// Draws `p` if wide enough; false once parts are too thin.
            func place(_ p: Segment, of total: Double) -> Bool {
                let s = span * Double(p.size) / total
                // Largest first: every part after a too-thin one is thinner still.
                guard s >= minAngle else { return false }
                let b = branch ?? i
                arcs.append(Arc(segment: p, depth: depth, start: a, end: a + s, branch: b))
                if case .folder(let child) = p, depth < rings {
                    walk(child, depth: depth + 1, start: a, span: s, branch: b)
                }
                a += s
                i += 1
                return true
            }
            if include == nil, f.isFinished {
                // Its size is its files and folders together, its folders
                // largest first; the files go before the first smaller folder.
                let total = Double(f.size)
                guard total > 0 else { return }
                let loose = f.looseBytes
                var filesPlaced = loose <= 0
                for child in f.subfolders {
                    let size = child.size
                    guard size > 0 else { break }
                    if !filesPlaced, size < loose {
                        filesPlaced = true
                        guard place(.files(f), of: total) else { return }
                    }
                    guard place(.folder(child), of: total) else { return }
                }
                if !filesPlaced { _ = place(.files(f), of: total) }
                return
            }
            let parts = chartParts(of: f, include: include ?? { _ in true })
            let total = Double(parts.reduce(0) { $0 + $1.size })
            guard total > 0 else { return }
            for p in parts {
                guard place(p, of: total) else { return }
            }
        }
        walk(folder, depth: 1, start: 0, span: 2 * .pi, branch: nil)
        return arcs
    }

    /// The arc under a point given in polar form (angle clockwise from 12
    /// o'clock), with `ring` 1-based.
    public static func hit(_ arcs: [Arc], ring: Int, angle: Double) -> Arc? {
        arcs.first { $0.depth == ring && angle >= $0.start && angle < $0.end }
    }
}
