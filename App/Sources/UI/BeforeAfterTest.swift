import AVFoundation
import SwiftUI

struct VoiceClip {
    let audio: Data
    let peaks: [Float]

    init(samples: [Float]) {
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
        let gain: Float = peak > 1e-4 ? 0.89 / peak : 1
        let step = max(1, samples.count / 40)
        peaks = stride(from: 0, to: samples.count, by: step).map { start in
            samples[start..<min(start + step, samples.count)].reduce(Float.zero) { max($0, abs($1)) } * gain
        }
        // avaudioPlayer accepts a wav in memory
        let rate = UInt32(VoiceEngine.sampleRate)
        let bytes = UInt32(samples.count * 2)
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) }
        }
        append(bytes + 36)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(rate)
        append(rate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(bytes)
        let pcm = samples.map { Int16(max(-1, min(1, $0 * gain)) * 32767).littleEndian }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        audio = data
    }
}

@MainActor
final class BeforeAfterTest: ObservableObject {
    enum Phase: Equatable {
        case idle, warmingUp(remaining: Int), recordingWith, recordingWithout, done, failed
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var playing: Version?
    enum Version { case with, without }

    private(set) var clips: [Version: VoiceClip] = [:]
    private var player: AVAudioPlayer?
    private var task: Task<Void, Never>?
    private var playback: Task<Void, Never>?
    private weak var controller: EngineController?
    private var engine: VoiceEngine?

    func start(controller: EngineController) {
        guard !isHeadless, task == nil, let source = controller.selectedSource, controller.beginTest(self) else { return }
        self.controller = controller
        stopPlayback()
        clips.removeAll()
        let engine = VoiceEngine()
        self.engine = engine
        phase = .warmingUp(remaining: 3)
        task = Task {
            do {
                try Task.checkCancellation()
                engine.setVoiceLevel(automatic: controller.voiceLevel == "auto", fixedDB: Float(controller.voiceLevel) ?? 0)
                // keep test audio off the virtual microphone
                try engine.start(.init(inputDevice: source.id, keepAppleDucking: controller.keepAppleDucking), shm: nil)
                for remaining in (1...3).reversed() {
                    phase = .warmingUp(remaining: remaining)
                    try await Task.sleep(for: .seconds(1))
                }
                let clean = try await record(engine, version: .with)
                engine.stop()
                // voice processing attenuates concurrent raw inputs
                try engine.startRawMonitor(device: source.id)
                try await Task.sleep(for: .milliseconds(300))
                let raw = try await record(engine, version: .without)
                engine.stopRawMonitor()
                clips = [.with: VoiceClip(samples: clean), .without: VoiceClip(samples: raw)]
                phase = .done
            } catch {
                if Task.isCancelled { return }
                phase = .failed
            }
            finish()
        }
    }

    func cancel() {
        task?.cancel()
        stopPlayback()
        clips.removeAll()
        phase = .idle
        finish()
    }

    private func finish() {
        engine?.stop()
        engine?.stopRawMonitor()
        engine = nil
        task = nil
        controller?.endTest(self)
        controller = nil
    }

    private func record(_ engine: VoiceEngine, version: Version) async throws -> [Float] {
        progress = 0
        phase = version == .with ? .recordingWith : .recordingWithout
        let frames = UInt32(5 * VoiceEngine.sampleRate)
        hush_rt_record_start(engine.rt, version == .with ? 0 : 1, frames)
        let deadline = ContinuousClock.now + .seconds(8)
        while hush_rt_record_done(engine.rt) == 0 {
            progress = Double(hush_rt_record_progress(engine.rt)) / Double(frames)
            if ContinuousClock.now > deadline { throw HushError.voiceProcessingFailed }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        progress = 1
        return Array(UnsafeBufferPointer(start: hush_rt_record_buffer(engine.rt), count: Int(frames)))
    }

    func play(_ version: Version) {
        let stopping = playing == version
        stopPlayback()
        guard !stopping, let clip = clips[version], let p = try? AVAudioPlayer(data: clip.audio), p.play() else { return }
        player = p
        playing = version
        playback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(p.duration))
            if !Task.isCancelled { self?.stopPlayback() }
        }
    }

    func stopPlayback() {
        playback?.cancel()
        playback = nil
        player?.stop()
        player = nil
        playing = nil
    }
}
