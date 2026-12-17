@preconcurrency import AVFoundation
import Foundation

enum Audio {
    static let sampleRate = 16_000.0

    /// Reads any format AVAudioFile understands and returns 16 kHz mono Float32 samples.
    static func load(_ url: URL) throws -> [Float] {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw ToolError("cannot read audio \(url.path): \(error.localizedDescription)")
        }
        let source = file.processingFormat
        guard file.length > 0 else { throw ToolError("audio file is empty: \(url.path)") }
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ToolError("cannot allocate audio buffer")
        }
        try file.read(into: input)

        guard
            let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
        else { throw ToolError("cannot create target audio format") }

        if source.commonFormat == .pcmFormatFloat32, source.sampleRate == sampleRate, source.channelCount == 1,
            let data = input.floatChannelData
        {
            return Array(UnsafeBufferPointer(start: data[0], count: Int(input.frameLength)))
        }

        guard let converter = AVAudioConverter(from: source, to: target) else {
            throw ToolError("cannot convert audio from \(source) to 16 kHz mono")
        }
        converter.downmix = true
        let capacity = AVAudioFrameCount((Double(input.frameLength) * sampleRate / source.sampleRate).rounded(.up)) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw ToolError("cannot allocate audio buffer")
        }
        nonisolated(unsafe) var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw ToolError("audio conversion failed: \(conversionError?.localizedDescription ?? "unknown error")")
        }
        guard let data = output.floatChannelData else { throw ToolError("audio conversion produced no data") }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}
