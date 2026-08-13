//
//  Qwen3Engine.swift
//  vocalis
//
//  Qwen3-TTS 0.6B Base — local MLX-Audio server (voice clone). See qwen3/pyproject.toml.
//

import AVFoundation
import Foundation

private let qwen3ModelID = "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit"
private let qwen3SampleRate: Double = 24_000

/// Built-in Qwen3 clone voice. Maps to bundled `qwen3/voices/<id>.wav` + `.txt`.
/// `auto` picks a language-specific sample from detected / overridden language.
enum Qwen3BuiltinVoice: String, CaseIterable, Identifiable {
    case auto = "auto"
    case defaultVoice = "default"
    case english = "en"
    case german = "de"
    case spanish = "es"
    case french = "fr"
    case italian = "it"

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .auto: return "Auto (by language)"
        case .defaultVoice: return "Default (fallback)"
        case .english: return "English (en)"
        case .german: return "German (de)"
        case .spanish: return "Spanish (es)"
        case .french: return "French (fr)"
        case .italian: return "Italian (it)"
        }
    }

    /// Voice IDs that have dedicated `qwen3/voices/<id>.wav` samples for routing.
    static let languageSampleIDs: Set<String> = [
        english.rawValue,
        german.rawValue,
        spanish.rawValue,
        french.rawValue,
        italian.rawValue,
    ]

    /// Resolve the concrete `voices/<id>` basename to use for synthesis.
    static func resolveVoiceId(
        detectedLanguage: String?,
        languageOverride: Qwen3LanguageOverride,
        voiceSelection: String
    ) -> String {
        let selection = Qwen3BuiltinVoice(rawValue: voiceSelection) ?? .auto
        if selection != .auto {
            return selection.rawValue
        }

        let baseCode: String?
        switch languageOverride {
        case .auto:
            baseCode = detectedLanguage?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .components(separatedBy: "-")
                .first
        case .english: baseCode = english.rawValue
        case .german: baseCode = german.rawValue
        case .spanish: baseCode = spanish.rawValue
        case .french: baseCode = french.rawValue
        case .italian: baseCode = italian.rawValue
        case .chinese, .japanese, .korean, .russian, .portuguese:
            baseCode = nil
        }

        if let baseCode, languageSampleIDs.contains(baseCode) {
            return baseCode
        }
        return defaultVoice.rawValue
    }
}

/// Language passed to Qwen3-TTS `lang_code`. `auto` uses detection (or model auto when unknown).
enum Qwen3LanguageOverride: String, CaseIterable, Identifiable {
    case auto = "auto"
    case english = "English"
    case chinese = "Chinese"
    case japanese = "Japanese"
    case korean = "Korean"
    case german = "German"
    case french = "French"
    case russian = "Russian"
    case portuguese = "Portuguese"
    case spanish = "Spanish"
    case italian = "Italian"

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .auto: return "Auto (detect)"
        case .english: return "English"
        case .chinese: return "Chinese"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .german: return "German"
        case .french: return "French"
        case .russian: return "Russian"
        case .portuguese: return "Portuguese"
        case .spanish: return "Spanish"
        case .italian: return "Italian"
        }
    }

    static func normalized(_ raw: String) -> Qwen3LanguageOverride {
        Qwen3LanguageOverride(rawValue: raw) ?? .auto
    }
}

/// Qwen3-TTS: starts `qwen3/server.py` and streams PCM16 from `POST /v1/audio/speech`.
final class Qwen3Engine: NSObject, SpeechEngine, URLSessionDataDelegate {

    /// Settings voice selection. `auto` routes to a language sample; otherwise forces that clip.
    var voiceName: String = Qwen3BuiltinVoice.auto.rawValue

    /// Settings language override. `auto` uses `speak(language:)` detection; otherwise forces that Qwen lang_code.
    var languageOverride: String = Qwen3LanguageOverride.auto.rawValue

    var isSpeaking: Bool { pcmPlayer.isSpeaking }

    func speak(text: String, language: String?) {
        // Stop audio immediately; cancel prior network work inside serverQueue before new tasks.
        pcmPlayer.stopPlayback()

        let speakLanguage = language
        serverQueue.async { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.clearSchedulingState()
            self.networkQueue.sync {
                self.synthesisCoordinator.cancelAllTasks()
                self.orderedPCM.purge()
            }
            do {
                try self.ensureServerRunning()
                let override = Qwen3LanguageOverride.normalized(self.languageOverride)
                self.pendingLanguage = self.resolveSynthesisLanguage(detected: speakLanguage)
                self.pendingVoice = Qwen3BuiltinVoice.resolveVoiceId(
                    detectedLanguage: speakLanguage,
                    languageOverride: override,
                    voiceSelection: self.voiceName
                )
                try self.prepareVoiceProfileIfNeeded()
                self.activeUtteranceSession = self.pcmPlayer.prepareNewUtterance()
                let chunks = Utils.chunkText(text: text, maxLength: 240, maxWords: nil)
                self.synthesisCoordinator.prepareForUtterance(chunks: chunks)
                print(
                    "[Qwen3] Split text into \(chunks.count) chunks "
                        + "(lang=\(self.pendingLanguage ?? "nil"), voice=\(self.pendingVoice))"
                )
                self.processNextChunk()
            } catch {
                print("[Qwen3] Failed to start server: \(error.localizedDescription)")
                self.pcmPlayer.stopPlayback()
            }
        }
    }

    /// Prefer Settings override; when `auto`, use detected BCP-47 (server maps it) or `"auto"`.
    private func resolveSynthesisLanguage(detected: String?) -> String {
        let override = Qwen3LanguageOverride.normalized(languageOverride)
        switch override {
        case .auto:
            if let detected, !detected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return detected
            }
            return Qwen3LanguageOverride.auto.rawValue
        default:
            return override.rawValue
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
            self?.lastPreparedVoice = nil
            self?.stopServer()
        }
    }

    func shutdown() {
        serverQueue.sync { [weak self] in
            guard let self else { return }
            self.synthesisCoordinator.clearSchedulingState()
            self.lastPreparedVoice = nil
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

    private let logPrefix = "[Qwen3]"
    private let serverQueue = DispatchQueue(label: "vocalis.qwen3.server")
    private let networkQueue = DispatchQueue(label: "vocalis.qwen3.network")

    private let pcmPlayer = PCMStreamingPlayer(
        logPrefix: "[Qwen3]",
        initialSampleRate: qwen3SampleRate,
        queueLabel: "vocalis.qwen3.audio"
    )
    private let orderedPCM = OrderedInt16PCMPlayback()
    private let synthesisCoordinator = ChunkedSynthesisCoordinator(
        maxConcurrentRequests: 1,
        logPrefix: "[Qwen3]"
    )

    private var serverProcess: Process?
    private var serverPort: Int = 8080

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var lastPreparedVoice: String?
    private var pendingLanguage: String?
    /// Concrete `voices/<id>` used for the current speak session (never `"auto"`).
    private var pendingVoice: String = Qwen3BuiltinVoice.defaultVoice.rawValue
    /// Session id for the in-flight utterance (set when synthesis starts).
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
        serverURL.appendingPathComponent("health")
    }

    private func ensureServerRunning() throws {
        #if !arch(arm64)
        throw Qwen3Error.unsupportedPlatform
        #endif

        if let process = serverProcess, process.isRunning,
           LocalDevEnvironment.isServerHealthy(healthURL: healthURL) {
            return
        }

        stopServer()
        lastPreparedVoice = nil

        guard let projectRoot = locateQwen3ProjectRoot() else {
            throw Qwen3Error.projectNotFound
        }

        guard let scriptPath = locateServerScript(in: projectRoot) else {
            throw Qwen3Error.scriptNotFound
        }

        serverPort = LocalDevEnvironment.findFreePort(startingAt: 8080) ?? 8080

        let serveArgs = [
            "--host", "127.0.0.1",
            "--port", String(serverPort),
        ]

        let process = Process()
        if let pythonPath = LocalPythonServerLifecycle.locateProjectPython(in: projectRoot) {
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = [scriptPath] + serveArgs
        } else if let uvPath = LocalDevEnvironment.locateExecutable(named: "uv") {
            process.executableURL = URL(fileURLWithPath: uvPath)
            process.arguments = ["run", scriptPath] + serveArgs
        } else if let pythonPath = LocalDevEnvironment.locateExecutable(named: "python3") {
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = [scriptPath] + serveArgs
        } else {
            throw Qwen3Error.runnerNotFound
        }

        let scriptURL = URL(fileURLWithPath: scriptPath)
        process.currentDirectoryURL = scriptURL.deletingLastPathComponent()

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        LocalDevEnvironment.attachServerLogHandlers(
            stdout: outPipe,
            stderr: errPipe,
            logPrefix: "[Qwen3 Server]"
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
            throw Qwen3Error.serverStartFailed
        }

        print("\(logPrefix) Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: logPrefix)
    }

    private func locateQwen3ProjectRoot() -> String? {
        if let bundled = Bundle.main.path(forResource: "pyproject", ofType: "toml", inDirectory: "qwen3") {
            return URL(fileURLWithPath: bundled).deletingLastPathComponent().path
        }

        let projectPaths = [
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("qwen3").path,
            FileManager.default.currentDirectoryPath + "/qwen3",
            NSHomeDirectory() + "/Documents/Code/vocalis/qwen3"
        ]

        for path in projectPaths {
            let py = (path as NSString).appendingPathComponent("pyproject.toml")
            if FileManager.default.fileExists(atPath: py) {
                return path
            }
        }
        return nil
    }

    private func locateServerScript(in projectRoot: String) -> String? {
        if let bundled = Bundle.main.path(forResource: "server", ofType: "py", inDirectory: "qwen3") {
            return bundled
        }

        let candidates = [
            (projectRoot as NSString).appendingPathComponent("server.py"),
            FileManager.default.currentDirectoryPath + "/qwen3/server.py",
            NSHomeDirectory() + "/Documents/Code/vocalis/qwen3/server.py"
        ]

        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return path
        }
        return nil
    }

    /// Warms the server-side voice profile (reference clip paths) before chunk synthesis.
    private func prepareVoiceProfileIfNeeded() throws {
        if lastPreparedVoice == pendingVoice {
            return
        }
        try prepareVoiceProfile(voice: pendingVoice)
        lastPreparedVoice = pendingVoice
    }

    private func prepareVoiceProfile(voice: String) throws {
        guard let url = URL(string: "/v1/voice/prepare", relativeTo: serverURL) else {
            throw Qwen3Error.serverStartFailed
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["voice": voice])
        request.timeoutInterval = 300

        let semaphore = DispatchSemaphore(value: 0)
        var statusCode = 0
        var requestError: Error?

        let task = urlSession.dataTask(with: request) { _, response, error in
            requestError = error
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
            }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 300)

        if let requestError {
            throw requestError
        }
        guard (200..<300).contains(statusCode) else {
            print("\(logPrefix) Voice prepare failed with status \(statusCode)")
            throw Qwen3Error.serverStartFailed
        }
    }

    private func processNextChunk() {
        let session = activeUtteranceSession ?? pcmPlayer.sessionId
        synthesisCoordinator.processNextChunk(
            startSynthesis: { [weak self] text, chunkIndex in
                guard let self else { return }
                let isLastChunk = self.synthesisCoordinator.chunkQueue.isEmpty
                self.synthesize(text: text, chunkIndex: chunkIndex, releaseMemory: isLastChunk)
            },
            onAllWorkComplete: { [weak self] in
                self?.pcmPlayer.finishSpeaking(session: session)
            }
        )
    }

    private func synthesize(text: String, chunkIndex: Int, releaseMemory: Bool) {
        guard let url = URL(string: "/v1/audio/speech", relativeTo: serverURL) else {
            print("\(logPrefix) Invalid server URL")
            synthesisCoordinator.recordSynthesisStartFailure()
            processNextChunk()
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var payload: [String: Any] = [
            "model": qwen3ModelID,
            "input": text,
            "voice": pendingVoice,
            "response_format": "pcm",
            "stream": true,
            "release_memory": releaseMemory,
            "language": pendingLanguage ?? Qwen3LanguageOverride.auto.rawValue,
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
                accumulateResponseBody: false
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
            guard let chunkIndex = self.synthesisCoordinator.taskIdToChunkIndex[dataTask.taskIdentifier] else { return }
            self.orderedPCM.ingestPCM(chunkIndex: chunkIndex, data: data)
            self.orderedPCM.flushPlaybackHead { pcm in
                self.pcmPlayer.playPCMSynchronously(pcm)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            synthesisCoordinator.logRequestFailure(error)
        }

        networkQueue.async { [weak self] in
            guard let self else { return }
            let (finishedIndex, _, taskSession) = self.synthesisCoordinator.removeTask(
                taskIdentifier: task.taskIdentifier
            )
            if let idx = finishedIndex {
                self.orderedPCM.markSynthesisComplete(chunkIndex: idx)
                self.orderedPCM.flushPlaybackHead { pcm in
                    self.pcmPlayer.playPCMSynchronously(pcm)
                }
            }

            self.serverQueue.async { [weak self] in
                guard let self else { return }
                let sessionMatches = taskSession == self.pcmPlayer.sessionId
                self.synthesisCoordinator.synthesisTaskFinished(
                    sessionMatches: sessionMatches,
                    processNext: { self.processNextChunk() }
                )
            }
        }
    }
}

enum Qwen3Error: LocalizedError {
    case unsupportedPlatform
    case projectNotFound
    case scriptNotFound
    case runnerNotFound
    case serverStartFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "Qwen3-TTS requires Apple Silicon (MLX). Use Native, OmniVoice, or Supertonic on this Mac."
        case .projectNotFound:
            return "Qwen3 project not found. Ensure qwen3/pyproject.toml exists and run `uv sync` in qwen3/."
        case .scriptNotFound:
            return "Qwen3 server script not found. Ensure qwen3/server.py exists and run `uv sync` in qwen3/."
        case .runnerNotFound:
            return "Could not run Qwen3 server. Install uv (brew install uv) and run `uv sync` in qwen3/, or use python3."
        case .serverStartFailed:
            return "Failed to start Qwen3 server (first load can take several minutes while the model downloads)."
        }
    }
}
