import Foundation

/// How a `.vector` component is stored: the upper 32 bits of the `Double`, big-endian.
/// That keeps the full range and about 6 significant digits.
///
/// Every version has written these bytes. Versions up to 2.8.2 read them back as a `Float`, which
/// returned unrelated numbers. Keep this layout, so vectors they stored are read correctly now.
enum VectorComponent {
    static func encode(_ value: Double) -> UInt32 {
        guard value.isFinite else { return UInt32(truncatingIfNeeded: value.bitPattern >> 32) }
        // Round to nearest instead of cutting off, unless that would turn the largest values into infinity.
        let rounded = (value.bitPattern + 0x8000_0000) >> 32
        let result = UInt32(truncatingIfNeeded: rounded)
        return decode(result).isFinite ? result : UInt32(truncatingIfNeeded: value.bitPattern >> 32)
    }

    static func decode(_ bits: UInt32) -> Double {
        Double(bitPattern: UInt64(bits) << 32)
    }

    /// What reading `value` back from disk gives.
    static func stored(_ value: Double) -> Double { decode(encode(value)) }
}

extension Data {
    /// The floats stored in this data. It can be a slice of a page, so they need not be aligned.
    func floats() -> [Float] {
        let size = MemoryLayout<Float>.size
        return withUnsafeBytes { bytes in
            (0..<count / size).map { bytes.loadUnaligned(fromByteOffset: $0 * size, as: Float.self) }
        }
    }
}
