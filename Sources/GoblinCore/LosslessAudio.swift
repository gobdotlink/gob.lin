import AVFAudio

/// Makes History's recordings smaller without losing a sample.
enum LosslessAudio {
    /// Writes the 16-bit mono recording at `source` to `flac`. True only once that's on disk and has read back as the
    /// same samples; otherwise the caller deletes whatever was written.
    @concurrent static func write(_ source: URL, to flac: URL) async -> Bool {
        (try? writeAndCompare(source, flac)) ?? false
    }

    private static func writeAndCompare(_ source: URL, _ flac: URL) throws -> Bool {
        let original = try AVAudioFile(forReading: source, commonFormat: .pcmFormatInt16, interleaved: true)
        let format = original.processingFormat
        // Apple's decoder can't open a FLAC shorter than one of its 4,608-sample blocks.
        guard original.fileFormat.commonFormat == .pcmFormatInt16, format.channelCount == 1, original.length >= 4_608,
              let wanted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536),
              let kept = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { return false }
        let output = try AVAudioFile(forWriting: flac, settings: [
            AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
        ], commonFormat: .pcmFormatInt16, interleaved: true)
        while original.framePosition < original.length {
            try original.read(into: wanted)
            guard wanted.frameLength > 0 else { return false }
            try output.write(from: wanted)
        }
        output.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: flac.path)
        // The original is deleted once this is known to be safe, so its data and its name both have to survive a power cut.
        guard reachedTheDisk(flac), reachedTheDisk(flac.deletingLastPathComponent()) else { return false }

        let copy = try AVAudioFile(forReading: flac, commonFormat: .pcmFormatInt16, interleaved: true)
        guard copy.length == original.length, copy.processingFormat == format else { return false }
        original.framePosition = 0
        while original.framePosition < original.length {
            try original.read(into: wanted)
            try copy.read(into: kept, frameCount: wanted.frameLength)
            guard wanted.frameLength > 0, kept.frameLength == wanted.frameLength,
                  memcmp(kept.int16ChannelData![0], wanted.int16ChannelData![0], Int(wanted.frameLength) * 2) == 0 else { return false }
        }
        return true
    }

    /// `fsync` alone leaves writes in the drive's own cache on macOS.
    private static func reachedTheDisk(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return fcntl(descriptor, F_FULLFSYNC) == 0
    }
}
