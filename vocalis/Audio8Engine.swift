//
//  Audio8Engine.swift
//  vocalis
//
//  Audio8-TTS Realistic 0.6B — local MLX-Audio server. See audio8/pyproject.toml.
//

import AVFoundation
import Foundation

private let audio8ModelID = "nativ-community/Audio8-TTS-Realistic-0.6b-8bit"
private let audio8SampleRate: Double = 44_100

/// Built-in Audio8 voice. `builtin` uses the model voice (no reference clip).
/// Clone IDs map to `audio8/voices/<id>.wav` + `.txt` (shared with Qwen3).
/// `auto` picks a language-specific sample from the detected language.
enum Audio8BuiltinVoice: String, CaseIterable, Identifiable {
    case builtin = "builtin"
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
        case .builtin: return "Built-in (no reference)"
        case .auto: return "Auto (clone by language)"
        case .defaultVoice: return "Default (clone)"
        case .english: return "English (en)"
        case .german: return "German (de)"
        case .spanish: return "Spanish (es)"
        case .french: return "French (fr)"
        case .italian: return "Italian (it)"
        }
    }

    /// Voice IDs that have dedicated `audio8/voices/<id>.wav` samples for routing.
    static let languageSampleIDs: Set<String> = [
        english.rawValue,
        german.rawValue,
        spanish.rawValue,
        french.rawValue,
        italian.rawValue,
    ]

    /// Resolve the concrete voice id for synthesis. Never returns `"auto"`.
    static func resolveVoiceId(detectedLanguage: String?, voiceSelection: String) -> String {
        let selection = Audio8BuiltinVoice(rawValue: voiceSelection) ?? .builtin
        if selection == .builtin {
            return builtin.rawValue
        }
        if selection != .auto {
            return selection.rawValue
        }

        let baseCode = detectedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .components(separatedBy: "-")
            .first
        if let baseCode, languageSampleIDs.contains(baseCode) {
            return baseCode
        }
        return defaultVoice.rawValue
    }
}

/// Audio8-TTS: starts `audio8/server.py` and plays PCM16 from `POST /v1/audio/speech`.
/// The model returns one waveform per request, so text is split into short chunks.
final class Audio8Engine: NSObject, SpeechEngine, URLSessionDataDelegate {

    /// Settings voice selection. `builtin` skips cloning; `auto` routes to a language sample.
    var voiceName: String = Audio8BuiltinVoice.builtin.rawValue

    var isSpeaking: Bool { pcmPlayer.isSpeaking }

    func speak(text: String, language: String?) {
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
                self.pendingVoice = Audio8BuiltinVoice.resolveVoiceId(
                    detectedLanguage: speakLanguage,
                    voiceSelection: self.voiceName
                )
                try self.prepareVoiceProfileIfNeeded()
                self.activeUtteranceSession = self.pcmPlayer.prepareNewUtterance()
                // One waveform per request. Short chunks let playback start sooner.
                let chunks = Utils.chunkText(text: text, maxLength: 160, maxWords: nil)
                self.synthesisCoordinator.prepareForUtterance(chunks: chunks)
                print(
                    "[Audio8] Split text into \(chunks.count) chunks "
                        + "(lang=\(speakLanguage ?? "nil"), voice=\(self.pendingVoice))"
                )
                self.processNextChunk()
            } catch {
                print("[Audio8] Failed to start server: \(error.localizedDescription)")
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

    private let logPrefix = "[Audio8]"
    private let serverQueue = DispatchQueue(label: "vocalis.audio8.server")
    private let networkQueue = DispatchQueue(label: "vocalis.audio8.network")

    private let pcmPlayer = PCMStreamingPlayer(
        logPrefix: "[Audio8]",
        initialSampleRate: audio8SampleRate,
        queueLabel: "vocalis.audio8.audio"
    )
    private let orderedPCM = OrderedInt16PCMPlayback()
    private let synthesisCoordinator = ChunkedSynthesisCoordinator(
        maxConcurrentRequests: 1,
        logPrefix: "[Audio8]"
    )

    private var serverProcess: Process?
    private var serverPort: Int = 8090

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var lastPreparedVoice: String?
    /// Concrete voice id for the current speak session (never `"auto"`).
    private var pendingVoice: String = Audio8BuiltinVoice.builtin.rawValue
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
        throw Audio8Error.unsupportedPlatform
        #endif

        if let process = serverProcess, process.isRunning,
           LocalDevEnvironment.isServerHealthy(healthURL: healthURL) {
            return
        }

        stopServer()
        lastPreparedVoice = nil

        guard let projectRoot = locateAudio8ProjectRoot() else {
            throw Audio8Error.projectNotFound
        }

        guard let scriptPath = locateServerScript(in: projectRoot) else {
            throw Audio8Error.scriptNotFound
        }

        serverPort = LocalDevEnvironment.findFreePort(startingAt: 8090) ?? 8090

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
            throw Audio8Error.runnerNotFound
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
            logPrefix: "[Audio8 Server]"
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
            throw Audio8Error.serverStartFailed
        }

        print("\(logPrefix) Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: logPrefix)
    }

    private func locateAudio8ProjectRoot() -> String? {
        if let bundled = Bundle.main.path(forResource: "pyproject", ofType: "toml", inDirectory: "audio8") {
            return URL(fileURLWithPath: bundled).deletingLastPathComponent().path
        }

        let projectPaths = [
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("audio8").path,
            FileManager.default.currentDirectoryPath + "/audio8",
            NSHomeDirectory() + "/Documents/Code/vocalis/audio8"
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
        if let bundled = Bundle.main.path(forResource: "server", ofType: "py", inDirectory: "audio8") {
            return bundled
        }

        let candidates = [
            (projectRoot as NSString).appendingPathComponent("server.py"),
            FileManager.default.currentDirectoryPath + "/audio8/server.py",
            NSHomeDirectory() + "/Documents/Code/vocalis/audio8/server.py"
        ]

        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return path
        }
        return nil
    }

    private func prepareVoiceProfileIfNeeded() throws {
        if lastPreparedVoice == pendingVoice {
            return
        }
        try prepareVoiceProfile(voice: pendingVoice)
        lastPreparedVoice = pendingVoice
    }

    private func prepareVoiceProfile(voice: String) throws {
        guard let url = URL(string: "/v1/voice/prepare", relativeTo: serverURL) else {
            throw Audio8Error.serverStartFailed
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
            throw Audio8Error.serverStartFailed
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

        let payload: [String: Any] = [
            "model": audio8ModelID,
            "input": text,
            "voice": pendingVoice,
            "response_format": "pcm",
            "release_memory": releaseMemory,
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

enum Audio8Error: LocalizedError {
    case unsupportedPlatform
    case projectNotFound
    case scriptNotFound
    case runnerNotFound
    case serverStartFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "Audio8-TTS requires Apple Silicon (MLX). Use the native macOS voice on this Mac."
        case .projectNotFound:
            return "Audio8 project not found. Ensure audio8/pyproject.toml exists and run `uv sync` in audio8/."
        case .scriptNotFound:
            return "Audio8 server script not found. Ensure audio8/server.py exists and run `uv sync` in audio8/."
        case .runnerNotFound:
            return "Could not run Audio8 server. Install uv (brew install uv) and run `uv sync` in audio8/, or use python3."
        case .serverStartFailed:
            return "Failed to start Audio8 server (first load can take several minutes while the model downloads)."
        }
    }
}
