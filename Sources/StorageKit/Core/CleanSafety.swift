import Foundation

/// How sure MyMole is that removing a candidate costs nothing.
public enum CleanSafety: Int, Sendable, Codable, Comparable {
    /// Rebuilt automatically. Chosen by default.
    case safe
    /// Usually fine, but may cost a download or a sign-in. Not chosen by default.
    case review

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var label: String { self == .safe ? "Safe" : "Review" }
}
