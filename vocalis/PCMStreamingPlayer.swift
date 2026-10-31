//
//  PCMStreamingPlayer.swift
//  vocalis
//

import AVFoundation
import Foundation

/// Ordered int16 PCM playback via `AVAudioEngine` for local streaming TTS engines.
final class PCMStreamingPlayer {
    let logPrefix: String
    private let audioQueue: DispatchQueue

    private(set) var isSpeaking = false
    /// Rotated on each utterance and on `stop()`; compare against this when finishing async work.
    var sessionId = UUID()

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var sampleRate: Double

    private var shouldInterruptNextBuffer = false
    private var pendingBuffers = 0

    init(logPrefix: String, initialSampleRate: Double, queueLabel: String) {
        self.logPrefix = logPrefix
        self.sampleRate = initialSampleRate
        self.audioQueue = DispatchQueue(label: queueLabel)
        audioQueue.sync {
            setupAudio(sampleRate: initialSampleRate)
        }
    }

    /// Starts a new utterance session. Returns the session id for stale-completion guards.
    @discardableResult
    func prepareNewUtterance() -> UUID {
        let newSession = UUID()
        audioQueue.sync { [weak self] in
            guard let self else { return }
            self.sessionId = newSession
            self.isSpeaking = true
            self.shouldInterruptNextBuffer = true
            self.pendingBuffers = 0
        }
        return newSession
    }

    func stopPlayback() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.sessionId = UUID()
            self.playerNode?.stop()
            self.audioEngine?.stop()
            self.isSpeaking = false
            self.pendingBuffers = 0
        }
    }

    func stopPlaybackSynchronously() {
        audioQueue.sync { [weak self] in
            guard let self else { return }
            self.sessionId = UUID()
            self.playerNode?.stop()
            self.audioEngine?.stop()
            self.isSpeaking = false
            self.pendingBuffers = 0
        }
    }

    func setupAudio(sampleRate newRate: Double) {
        if audioEngine != nil, playerNode != nil, abs(newRate - sampleRate) < 0.5 {
            return
        }

        sampleRate = newRate

        audioEngine?.stop()
        audioEngine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()

        guard let audioEngine, let playerNode else { return }

        audioEngine.attach(playerNode)

        let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )

        audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: format)
    }

    func setupAudioSynchronously(sampleRate newRate: Double) {
        audioQueue.sync { [weak self] in
            self?.setupAudio(sampleRate: newRate)
        }
    }

    func playPCMSynchronously(_ pcmBytes: Data) {
        audioQueue.sync { [weak self] in
            self?.playPCM(pcmBytes)
        }
    }

    private func playPCM(_ pcmBytes: Data) {
        guard let playerNode, audioEngine != nil else { return }
        let mySession = sessionId

        ensureEngineRunning()

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else { return }

        let frameCount = pcmBytes.count / 2
        guard frameCount > 0 else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else { return }

        buffer.frameLength = AVAudioFrameCount(frameCount)

        guard let channels = buffer.int16ChannelData else { return }

        pcmBytes.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.baseAddress else { return }
            memcpy(channels[0], srcBase, pcmBytes.count)
        }

        let options: AVAudioPlayerNodeBufferOptions = shouldInterruptNextBuffer ? .interrupts : []
        shouldInterruptNextBuffer = false
        pendingBuffers += 1

        playerNode.scheduleBuffer(buffer, at: nil, options: options) { [weak self] in
            self?.audioQueue.async {
                guard let self else { return }
                guard mySession == self.sessionId else { return }
                if self.pendingBuffers > 0 {
                    self.pendingBuffers -= 1
                }
            }
        }

        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    func finishSpeaking(session: UUID) {
        audioQueue.async { [weak self] in
            self?.finishSpeakingWhenDrained(session: session)
        }
    }

    /// Waits until scheduled buffers have played. A single check misses engines that
    /// hand over one long PCM buffer (Audio8) after synthesis has already returned.
    private func finishSpeakingWhenDrained(session: UUID) {
        guard session == sessionId else { return }
        if pendingBuffers > 0 {
            audioQueue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.finishSpeakingWhenDrained(session: session)
            }
            return
        }

        audioQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, session == self.sessionId else { return }
            if self.pendingBuffers > 0 {
                self.finishSpeakingWhenDrained(session: session)
                return
            }
            self.playerNode?.stop()
            self.audioEngine?.stop()
            self.isSpeaking = false
        }
    }

    var currentSampleRate: Double {
        audioQueue.sync { sampleRate }
    }

    private func ensureEngineRunning() {
        prepareAudioEngineForPlayback()
    }

    private func prepareAudioEngineForPlayback() {
        if audioEngine == nil || playerNode == nil {
            setupAudio(sampleRate: sampleRate)
        }
        guard let audioEngine else { return }
        if audioEngine.isRunning { return }
        do {
            try audioEngine.start()
        } catch {
            print("\(logPrefix) Audio engine start failed (\(error)); rebuilding graph")
            tearDownAudioGraph()
            setupAudio(sampleRate: sampleRate)
            try? self.audioEngine?.start()
        }
    }

    private func tearDownAudioGraph() {
        playerNode?.stop()
        audioEngine?.stop()
        audioEngine = nil
        playerNode = nil
    }
}
