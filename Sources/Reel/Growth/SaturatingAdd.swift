import Foundation

extension Int64 {
    /// The sum of a byte position and a seek offset from a file or a stream, held to the Int64 range instead of trapping: a damaged file can ask
    /// FFmpeg for any offset, and the byte sources must answer with a position, not crash.
    static func saturatingSum(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? (b > 0 ? Int64.max : Int64.min) : sum
    }
}
