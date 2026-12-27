import Foundation

public struct ConfidenceSpan: Sendable, Equatable {
    public let location: Int
    public let length: Int
    public let value: Double

    public init(location: Int, length: Int, value: Double) {
        self.location = location
        self.length = length
        self.value = value
    }

    public var range: NSRange { NSRange(location: location, length: length) }
}

extension ConfidenceSpan {
    public static func average(for range: NSRange, in spans: [ConfidenceSpan]) -> Double? {
        guard range.length > 0 else { return nil }
        var weighted = 0.0
        var total = 0
        for span in spans {
            let overlap = NSIntersectionRange(range, span.range)
            guard overlap.length > 0 else { continue }
            weighted += span.value * Double(overlap.length)
            total += overlap.length
        }
        return total > 0 ? weighted / Double(total) : nil
    }
}
