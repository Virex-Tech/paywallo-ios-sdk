import Foundation

/// MurmurHash3 x86 32 bits, the same draw the server and the React Native SDK make
/// (CONTRATO §3).
enum Murmur3 {
    static func hash(_ text: String, seed: UInt32 = 0) -> UInt32 {
        let bytes = Array(text.utf8)
        let blocks = bytes.count & ~3
        var h = seed

        func mix(_ value: UInt32) -> UInt32 {
            let k = value &* 0xcc9e_2d51
            return ((k << 15) | (k >> 17)) &* 0x1b87_3593
        }

        for i in stride(from: 0, to: blocks, by: 4) {
            let k = UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8
                | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
            h ^= mix(k)
            h = (h << 13) | (h >> 19)
            h = h &* 5 &+ 0xe654_6b64
        }

        if bytes.count > blocks {
            var tail: UInt32 = 0
            for i in stride(from: bytes.count - 1, through: blocks, by: -1) {
                tail = (tail << 8) | UInt32(bytes[i])
            }
            h ^= mix(tail)
        }

        h ^= UInt32(truncatingIfNeeded: bytes.count)
        h = (h ^ (h >> 16)) &* 0x85eb_ca6b
        h = (h ^ (h >> 13)) &* 0xc2b2_ae35
        return h ^ (h >> 16)
    }

    static func bucket(distinctId: String, key: String) -> Int {
        Int(hash("\(distinctId):\(key)") % 100)
    }

    /// First variant whose running sum of `percentage` exceeds the bucket.
    static func pickVariant(_ variants: [ConfigVariant], bucket: Int) -> ConfigVariant? {
        var sum = 0.0
        for variant in variants {
            sum += variant.percentage
            if Double(bucket) < sum { return variant }
        }
        return nil
    }

    /// The stored variant wins while its epoch and itself are still in the config.
    static func assignVariant(
        _ variants: [ConfigVariant],
        epoch: Int,
        stored: (epoch: Int, variantId: String)?,
        bucket: Int
    ) -> ConfigVariant? {
        if let stored, stored.epoch == epoch, let kept = variants.first(where: { $0.id == stored.variantId }) {
            return kept
        }
        return pickVariant(variants, bucket: bucket)
    }
}
