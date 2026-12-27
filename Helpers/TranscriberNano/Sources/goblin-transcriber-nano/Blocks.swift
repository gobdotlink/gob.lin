import Foundation

/// Cuts the sound that comes in into blocks. They are the same however it was delivered, so the words are too.
struct Blocks {
    /// How much sound is worked on at a time: enough to tell a room from what is said in it, and little enough for any Mac
    /// and any length. While the app sends nothing, nothing runs, so this is also what dictation can have to wait for.
    static let longest = 300 * Sound.rate

    private var samples: [Float] = [], raw = Data(), ended = false

    /// The next block, which ends in a pause when there is more after it; nil once there are none. `read` gives some bytes
    /// of 32-bit float samples, and nil or nothing at the end.
    mutating func next(read: () throws -> Data?) throws -> [Float]? {
        while !ended, samples.count < Self.longest {
            guard let more = try read(), !more.isEmpty else {
                if !raw.isEmpty { throw Refused(code: "audio", message: "the sound ends inside a sample") }
                ended = true
                break
            }
            raw.append(more)
            let whole = raw.count / 4 * 4
            raw.withUnsafeBytes { bytes in
                for at in stride(from: 0, to: whole, by: 4) {
                    let sample = Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)))
                    // One broken number would spoil the features of its whole piece.
                    samples.append(sample.isFinite ? sample : 0)
                }
            }
            raw = Data(raw.dropFirst(whole))
        }
        if samples.isEmpty { return nil }
        let end = samples.count < Self.longest ? samples.count
            : Sound.quietest(samples, Self.longest - 20 * Sound.rate..<Self.longest, for: 3 * Sound.rate / 10)
        defer { samples.removeFirst(end) }
        return Array(samples[..<end])
    }
}
