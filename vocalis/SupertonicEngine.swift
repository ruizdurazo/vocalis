//
//  SupertonicEngine.swift
//  vocalis
//
//  Supertonic 3 — local `supertonic serve` (ONNX). See supertonic/pyproject.toml.
//

import AVFoundation
import Foundation

/// Built-in voice styles (Supertonic 3): M1–M5, F1–F5.
enum SupertonicBuiltinVoice: String, CaseIterable, Identifiable {
    case m1 = "M1"
    case m2 = "M2"
    case m3 = "M3"
    case m4 = "M4"
    case m5 = "M5"
    case f1 = "F1"
    case f2 = "F2"
    case f3 = "F3"
    case f4 = "F4"
    case f5 = "F5"

    var id: String { rawValue }

    var menuTitle: String { rawValue }
}

/// Maps to HTTP `steps` (server → `total_steps`). 8 (lower) … 16 (high quality); 12 is default.
enum SupertonicStepsPreset: Int, CaseIterable, Identifiable {
    case s8 = 8
    case s12 = 12
    case s16 = 16

    var id: Int { rawValue }

    var menuTitle: String {
        switch self {
        case .s8: return "8 — Faster"
        case .s12: return "12 — Default"
        case .s16: return "16 — Higher quality"
        }
    }

    static func normalized(_ steps: Int) -> Int {
        if SupertonicStepsPreset(rawValue: steps) != nil { return steps }
        let values = SupertonicStepsPreset.allCases.map(\.rawValue)
        return values.min(by: { abs($0 - steps) < abs($1 - steps) }) ?? Self.s12.rawValue
    }
}

/// Maps BCP-47 / NLLanguage codes to Supertonic `lang` (see `supertonic.config.AVAILABLE_LANGUAGES`).
enum SupertonicLanguageMapper {
    private static let supported: Set<String> = [
        "en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr",
        "hi", "hr", "hu", "id", "it", "lt", "lv", "nl", "pl", "pt", "ro", "ru", "sk",
        "sl", "sv", "tr", "uk", "vi", "na"
    ]

    /// Returns a Supertonic language code, or `na` when unknown / unsupported.
    static func supertonicLang(fromBCP47OrNil code: String?) -> String {
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "na"
        }
        let lower = raw.lowercased()
        let base = lower.split(separator: "-").first.map(String.init) ?? lower
        if supported.contains(base) { return base }
        return "na"
    }
}

/// Parses WAV (PCM 16-bit from Supertonic `soundfile`) into mono int16 PCM for `AVAudioEngine`.
private enum SupertonicWAVDecoder {
    static func pcm16Mono(from wav: Data) -> (pcm: Data, sampleRate: Double)? {
        guard wav.count >= 12 else { return nil }
        var o = 12
        var sampleRate: UInt32 = 0
        var numChannels: UInt16 = 0
        var bitsPerSample: UInt16 = 0
        var audioFormat: UInt16 = 0
        var pcmPayload: Data?

        func readU16(_ i: Int) -> UInt16 {
            wav.withUnsafeBytes { buf in
                guard i + 2 <= buf.count else { return 0 }
                return UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: i, as: UInt16.self))
            }
        }
        func readU32(_ i: Int) -> UInt32 {
            wav.withUnsafeBytes { buf in
                guard i + 4 <= buf.count else { return 0 }
                return UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: i, as: UInt32.self))
            }
        }

        while o + 8 <= wav.count {
            let id = wav.subdata(in: o..<(o + 4))
            let size = Int(readU32(o + 4))
            let contentStart = o + 8
            let end = contentStart + size
            guard end <= wav.count, size >= 0 else { break }

            if id == Data("fmt ".utf8) {
                if size >= 16 {
                    audioFormat = readU16(contentStart)
                    numChannels = readU16(contentStart + 2)
                    sampleRate = readU32(contentStart + 4)
                    bitsPerSample = readU16(contentStart + 14)
                }
            } else if id == Data("data".utf8) {
                pcmPayload = wav.subdata(in: contentStart..<end)
            }

            o = end + (size & 1) // word-align
        }

        guard audioFormat == 1, bitsPerSample == 16, sampleRate > 0, let raw = pcmPayload, !raw.isEmpty else {
            return nil
        }

        let ch = max(1, Int(numChannels))
        let frameCount = raw.count / (2 * ch)
        guard frameCount > 0 else { return nil }

        if ch == 1 {
            return (raw, Double(sampleRate))
        }

        var mono = Data(count: frameCount * 2)
        mono.withUnsafeMutableBytes { dstPtr in
            guard let dst = dstPtr.bindMemory(to: Int16.self).baseAddress else { return }
            raw.withUnsafeBytes { srcRaw in
                guard let srcBase = srcRaw.bindMemory(to: Int16.self).baseAddress else { return }
                for f in 0..<frameCount {
                    var acc: Int32 = 0
                    for c in 0..<ch {
                        acc += Int32(srcBase[f * ch + c])
                    }
                    let avg = Int16(clamping: acc / Int32(ch))
                    dst[f] = avg
                }
            }
        }
        return (mono, Double(sampleRate))
    }
}

/// Supertonic 3: starts `uv run supertonic serve` and plays audio from `POST /v1/tts` (WAV → PCM16).
final class SupertonicEngine: NSObject, SpeechEngine, URLSessionDataDelegate {

    var voiceName: String = SupertonicBuiltinVoice.m1.rawValue

    /// When non-empty, overrides NLLanguage-detected code passed into `speak`.
    var languageOverride: String = ""

    /// Kept in sync with `SpeechManager.speechRate`; clamped to 0.7…2.0 for the server.
    var speed: Float = 1.0

    /// Maps to HTTP `steps` → server `total_steps` (quality). Typical range 8…16.
    var steps: Int = 12

    var isSpeaking: Bool { pcmPlayer.isSpeaking }

    func speak(text: String, language: String?) {
        pcmPlayer.stopPlayback()

        serverQueue.async { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.clearSchedulingState()
            self.networkQueue.sync {
                self.synthesisCoordinator.cancelAllTasks()
                self.orderedPCM.purge()
            }
            do {
                try self.ensureServerRunning()
                self.activeUtteranceSession = self.pcmPlayer.prepareNewUtterance()
                let chunks = Utils.chunkText(text: text, maxLength: 280, maxWords: nil)
                self.synthesisCoordinator.prepareForUtterance(chunks: chunks)
                let override = self.languageOverride.trimmingCharacters(in: .whitespacesAndNewlines)
                if !override.isEmpty {
                    self.chunkSynthesisLang = SupertonicLanguageMapper.supertonicLang(fromBCP47OrNil: override)
                } else if let lang = language, !lang.isEmpty {
                    self.chunkSynthesisLang = SupertonicLanguageMapper.supertonicLang(fromBCP47OrNil: lang)
                } else {
                    self.chunkSynthesisLang = "na"
                }
                print("[Supertonic] Split text into \(chunks.count) chunks")
                self.processNextChunk()
            } catch {
                print("[Supertonic] Failed to start server: \(error.localizedDescription)")
                self.pcmPlayer.stopPlayback()
            }
        }
    }

    func stop() {
        pcmPlayer.stopPlayback()
        serverQueue.async { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.clearSchedulingState()
            self.networkQueue.sync {
                self.synthesisCoordinator.cancelAllTasks()
                self.orderedPCM.purge()
            }
        }
    }

    func discardRunningServer() {
        serverQueue.async { [weak self] in
            self?.stopServer()
        }
    }

    func shutdown() {
        serverQueue.sync { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.clearSchedulingState()
            self.stopServer()
        }
        networkQueue.sync { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.cancelAllTasks()
            self.orderedPCM.purge()
        }
        pcmPlayer.stopPlaybackSynchronously()
    }

    // MARK: - Private

    private let logPrefix = "[Supertonic]"
    private let serverQueue = DispatchQueue(label: "vocalis.supertonic.server")
    private let networkQueue = DispatchQueue(label: "vocalis.supertonic.network")

    private let pcmPlayer = PCMStreamingPlayer(
        logPrefix: "[Supertonic]",
        initialSampleRate: 44_100,
        queueLabel: "vocalis.supertonic.audio"
    )
    private let orderedPCM = OrderedInt16PCMPlayback()
    private let synthesisCoordinator = ChunkedSynthesisCoordinator(
        maxConcurrentRequests: 1,
        logPrefix: "[Supertonic]"
    )

    private var serverProcess: Process?
    private var serverPort: Int = 6060

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var chunkSynthesisLang: String = "na"
    private var activeUtteranceSession: UUID?

    override init() {
        super.init()
    }

    deinit {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: logPrefix)
    }

    private var serverURL: URL {
        URL(string: "http://127.0.0.1:\(serverPort)")!
    }

    private var healthURL: URL {
        serverURL.appendingPathComponent("v1/health")
    }

    private func ensureServerRunning() throws {
        if let process = serverProcess, process.isRunning,
           LocalDevEnvironment.isServerHealthy(healthURL: healthURL) {
            return
        }

        stopServer()

        guard let projectRoot = locateSupertonicProjectRoot() else {
            throw SupertonicError.projectNotFound
        }

        serverPort = LocalDevEnvironment.findFreePort(startingAt: 6060) ?? 6060

        let projectURL = URL(fileURLWithPath: projectRoot, isDirectory: true)
        let serveArgs = [
            "serve",
            "--host", "127.0.0.1",
            "--port", String(serverPort),
            "--model", "supertonic-3",
            "--log-level", "warning"
        ]

        let process = Process()
        let venvBin = (projectURL.appendingPathComponent(".venv/bin/supertonic")).path
        if FileManager.default.isExecutableFile(atPath: venvBin) {
            process.executableURL = URL(fileURLWithPath: venvBin)
            process.arguments = serveArgs
        } else if let uvPath = LocalDevEnvironment.locateExecutable(named: "uv") {
            process.executableURL = URL(fileURLWithPath: uvPath)
            process.arguments = ["run", "supertonic"] + serveArgs
        } else if let global = LocalDevEnvironment.locateExecutable(named: "supertonic") {
            process.executableURL = URL(fileURLWithPath: global)
            process.arguments = serveArgs
        } else {
            throw SupertonicError.runnerNotFound
        }

        process.currentDirectoryURL = projectURL

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        LocalDevEnvironment.attachServerLogHandlers(
            stdout: outPipe,
            stderr: errPipe,
            logPrefix: "[Supertonic Server]"
        )

        try process.run()
        serverProcess = process

        print("\(logPrefix) Starting server on port \(serverPort)...")

        let healthy = LocalDevEnvironment.waitForServerHealthy(
            healthURL: healthURL,
            timeout: 600.0,
            isChildProcessRunning: { [weak self] in
                guard let process = self?.serverProcess else { return false }
                return process.isRunning
            }
        )
        if !healthy {
            stopServer()
            throw SupertonicError.serverStartFailed
        }

        print("\(logPrefix) Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: logPrefix)
    }

    private func locateSupertonicProjectRoot() -> String? {
        if let bundled = Bundle.main.path(forResource: "pyproject", ofType: "toml", inDirectory: "supertonic") {
            return URL(fileURLWithPath: bundled).deletingLastPathComponent().path
        }

        let projectPaths = [
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("supertonic").path,
            FileManager.default.currentDirectoryPath + "/supertonic",
            NSHomeDirectory() + "/Documents/Code/vocalis/supertonic"
        ]

        for path in projectPaths {
            let py = (path as NSString).appendingPathComponent("pyproject.toml")
            if FileManager.default.fileExists(atPath: py) {
                return path
            }
        }
        return nil
    }

    private func processNextChunk() {
        let session = activeUtteranceSession ?? pcmPlayer.sessionId
        synthesisCoordinator.processNextChunk(
            startSynthesis: { [weak self] text, chunkIndex in
                self?.synthesize(text: text, chunkIndex: chunkIndex)
            },
            onAllWorkComplete: { [weak self] in
                self?.pcmPlayer.finishSpeaking(session: session)
            }
        )
    }

    private func synthesize(text: String, chunkIndex: Int) {
        guard let url = URL(string: "/v1/tts", relativeTo: serverURL) else {
            print("\(logPrefix) Invalid server URL")
            synthesisCoordinator.recordSynthesisStartFailure()
            processNextChunk()
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let clampedSpeed = Double(min(2.0, max(0.7, speed)))
        let clampedSteps = min(100, max(1, steps))

        let payload: [String: Any] = [
            "text": text,
            "voice": voiceName,
            "lang": chunkSynthesisLang,
            "speed": clampedSpeed,
            "steps": clampedSteps,
            "response_format": "wav"
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        } catch {
            print("\(logPrefix) Failed to encode request: \(error)")
            synthesisCoordinator.recordSynthesisStartFailure()
            processNextChunk()
            return
        }

        let utteranceSession = activeUtteranceSession ?? pcmPlayer.sessionId
        let task = urlSession.dataTask(with: request)
        networkQueue.sync { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.registerTask(
                task,
                chunkIndex: chunkIndex,
                utteranceSession: utteranceSession,
                accumulateResponseBody: true
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        if !(200..<300).contains(http.statusCode) {
            print("\(logPrefix) Server returned status code: \(http.statusCode)")
            completionHandler(.cancel)
            return
        }

        if let srStr = http.value(forHTTPHeaderField: "X-Sample-Rate"),
           let sr = Double(srStr), sr > 1000 {
            pcmPlayer.setupAudioSynchronously(sampleRate: sr)
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.appendResponseData(taskIdentifier: dataTask.taskIdentifier, data: data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            synthesisCoordinator.logRequestFailure(error)
        }

        networkQueue.async { [weak self] in
            guard let self else { return }
            let (finishedIndex, wavData, taskSession) = self.synthesisCoordinator.removeTask(
                taskIdentifier: task.taskIdentifier
            )

            if let idx = finishedIndex, error == nil, !wavData.isEmpty {
                if let decoded = SupertonicWAVDecoder.pcm16Mono(from: wavData) {
                    self.orderedPCM.appendDecodedPCM(chunkIndex: idx, pcm: decoded.pcm)
                    if abs(self.pcmPlayer.currentSampleRate - decoded.sampleRate) >= 0.5 {
                        self.pcmPlayer.setupAudioSynchronously(sampleRate: decoded.sampleRate)
                    }
                } else {
                    print("\(logPrefix) Failed to decode WAV for chunk \(idx) (\(wavData.count) bytes)")
                }
            }

            if let idx = finishedIndex {
                self.orderedPCM.markSynthesisComplete(chunkIndex: idx)
                self.orderedPCM.flushPlaybackHead { pcm in
                    self.pcmPlayer.playPCMSynchronously(pcm)
                }
            }

            self.serverQueue.async { [weak self] in
                guard let self else { return }
                self.synthesisCoordinator.synthesisTaskFinished(
                    sessionMatches: taskSession == self.pcmPlayer.sessionId,
                    processNext: { self.processNextChunk() }
                )
            }
        }
    }
}

enum SupertonicError: LocalizedError {
    case projectNotFound
    case runnerNotFound
    case serverStartFailed

    var errorDescription: String? {
        switch self {
        case .projectNotFound:
            return "Supertonic project not found. Ensure supertonic/pyproject.toml exists and run `uv sync` in supertonic/."
        case .runnerNotFound:
            return "Could not run Supertonic. Install uv (brew install uv) and run `uv sync` in supertonic/, or install the supertonic CLI in PATH."
        case .serverStartFailed:
            return "Failed to start Supertonic server (first load can take several minutes while the model downloads)."
        }
    }
}
