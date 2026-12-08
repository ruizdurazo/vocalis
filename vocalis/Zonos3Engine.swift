//
//  Zonos3Engine.swift
//  vocalis
//
//  ZONOS3-Mini (PTQ + keep2_plain) — local MLX-Audio streaming server.
//  See zonos3/pyproject.toml.
//

import AVFoundation
import Foundation

private let zonos3ModelID = "mlx-community/ZONOS3-Mini"
private let zonos3SampleRate: Double = 44_100
private let zonos3IdleUnloadTimeout: TimeInterval = 600.0 // 10 minutes
private let zonos3MinSpeed: Float = 0.5
private let zonos3MaxSpeed: Float = 2.0

/// ZONOS3-Mini voice selection.
/// Built-in voices use precomputed 192-d speaker embeddings inside the checkpoint
/// (zero speaker-encoder RAM). Clone entries map to `zonos3/voices/<id>.wav`
/// (shared with `qwen3/voices`, no `.txt` transcript required).
enum Zonos3Voice: String, CaseIterable, Identifiable {
    case autoBuiltin = "auto_builtin"
    case autoClone = "auto_clone"
    case cloneDefault = "clone:default"
    case savannah = "savannah"
    case wyatt = "wyatt"
    case imogen = "imogen"
    case rupert = "rupert"
    case jett = "jett"
    case gaspard = "gaspard"
    case liesel = "liesel"
    case wolfgang = "wolfgang"
    case ximena = "ximena"
    case rodrigo = "rodrigo"
    case ginevra = "ginevra"
    case lorenzo = "lorenzo"
    case leonor = "leonor"
    case thiago = "thiago"
    case meilin = "meilin"
    case haoran = "haoran"
    case seoyeon = "seoyeon"
    case minjun = "minjun"
    case ananya = "ananya"
    case arjun = "arjun"
    case cloneEn = "clone:en"
    case cloneDe = "clone:de"
    case cloneEs = "clone:es"
    case cloneFr = "clone:fr"
    case cloneIt = "clone:it"

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .autoBuiltin: return "Auto (built-in by language)"
        case .autoClone: return "Auto (clone by language)"
        case .cloneDefault: return "Default (clone)"
        case .savannah: return "Savannah (English US, F)"
        case .wyatt: return "Wyatt (English US, M)"
        case .imogen: return "Imogen (English UK, F)"
        case .rupert: return "Rupert (English UK, M)"
        case .jett: return "Jett (English, M)"
        case .gaspard: return "Gaspard (French, M)"
        case .liesel: return "Liesel (German, F)"
        case .wolfgang: return "Wolfgang (German, M)"
        case .ximena: return "Ximena (Spanish, F)"
        case .rodrigo: return "Rodrigo (Spanish, M)"
        case .ginevra: return "Ginevra (Italian, F)"
        case .lorenzo: return "Lorenzo (Italian, M)"
        case .leonor: return "Leonor (Portuguese, F)"
        case .thiago: return "Thiago (Portuguese, M)"
        case .meilin: return "Meilin (Chinese, F)"
        case .haoran: return "Haoran (Chinese, M)"
        case .seoyeon: return "Seoyeon (Korean, F)"
        case .minjun: return "Minjun (Korean, M)"
        case .ananya: return "Ananya (Hindi, F)"
        case .arjun: return "Arjun (Hindi, M)"
        case .cloneEn: return "Clone: English (en)"
        case .cloneDe: return "Clone: German (de)"
        case .cloneEs: return "Clone: Spanish (es)"
        case .cloneFr: return "Clone: French (fr)"
        case .cloneIt: return "Clone: Italian (it)"
        }
    }

    private static let builtinVoiceByBaseLanguage: [String: String] = [
        "en": savannah.rawValue,
        "de": liesel.rawValue,
        "es": ximena.rawValue,
        "fr": gaspard.rawValue,
        "it": ginevra.rawValue,
        "pt": leonor.rawValue,
        "zh": meilin.rawValue,
        "ko": seoyeon.rawValue,
        "hi": ananya.rawValue,
    ]

    private static let cloneSampleIDs: Set<String> = [
        "en", "de", "es", "fr", "it",
    ]

    /// Resolve a concrete server voice id (`<builtin>` or `clone:<id>`).
    static func resolveVoiceId(detectedLanguage: String?, voiceSelection: String) -> String {
        let selection = Zonos3Voice(rawValue: voiceSelection) ?? .autoBuiltin
        let baseCode = detectedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .components(separatedBy: "-")
            .first

        switch selection {
        case .autoBuiltin:
            if let baseCode, let matched = builtinVoiceByBaseLanguage[baseCode] {
                return matched
            }
            return savannah.rawValue
        case .autoClone:
            if let baseCode, cloneSampleIDs.contains(baseCode) {
                return "clone:\(baseCode)"
            }
            return cloneDefault.rawValue
        default:
            return selection.rawValue
        }
    }
}

/// ZONOS3-Mini: starts `zonos3/server.py` and streams 44.1 kHz PCM16 from `POST /v1/audio/speech`.
/// Automatically stops the local server after 10 minutes of inactivity to free RAM.
final class Zonos3Engine: NSObject, SpeechEngine, URLSessionDataDelegate {

    /// Settings voice selection. Defaults to `auto_builtin` for lowest RAM usage.
    var voiceName: String = Zonos3Voice.autoBuiltin.rawValue

    /// Speech speed multiplier from Settings (clamped to ZONOS3's natural 0.5–2.0 range).
    var speechRate: Float = 1.0

    var isSpeaking: Bool { pcmPlayer.isSpeaking }

    func speak(text: String, language: String?) {
        pcmPlayer.stopPlayback()

        let speakLanguage = language
        let requestedSpeed = min(zonos3MaxSpeed, max(zonos3MinSpeed, speechRate))
        serverQueue.async { [weak self] in
            guard let self else { return }
            self.cancelIdleUnloadTimerLocked()
            self.synthesisCoordinator.clearSchedulingState()
            self.networkQueue.sync {
                self.synthesisCoordinator.cancelAllTasks()
                self.orderedPCM.purge()
            }
            do {
                try self.ensureServerRunning()
                self.pendingLanguage = speakLanguage
                self.pendingSpeed = requestedSpeed
                self.pendingVoice = Zonos3Voice.resolveVoiceId(
                    detectedLanguage: speakLanguage,
                    voiceSelection: self.voiceName
                )
                try self.prepareVoiceProfileIfNeeded()
                self.activeUtteranceSession = self.pcmPlayer.prepareNewUtterance()
                // Streaming delivers first audio in ~100 ms; longer chunks give smoother prosody.
                let chunks = Utils.chunkText(text: text, maxLength: 400, maxWords: nil)
                self.synthesisCoordinator.prepareForUtterance(chunks: chunks)
                print(
                    "[Zonos3] Split text into \(chunks.count) chunks "
                        + "(lang=\(speakLanguage ?? "nil"), voice=\(self.pendingVoice), "
                        + "speed=\(String(format: "%.2f", requestedSpeed)))"
                )
                self.processNextChunk()
            } catch {
                print("[Zonos3] Failed to start server: \(error.localizedDescription)")
                self.pcmPlayer.stopPlayback()
                self.scheduleIdleUnloadTimerLocked()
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
            self.scheduleIdleUnloadTimerLocked()
        }
    }

    /// Asynchronously stops the Python server (e.g. when switching to another engine).
    func discardRunningServer() {
        serverQueue.async { [weak self] in
            guard let self else { return }
            self.cancelIdleUnloadTimerLocked()
            self.lastPreparedVoice = nil
            self.stopServer()
        }
    }

    func shutdown() {
        serverQueue.sync { [weak self] in
            guard let self else { return }
            self.cancelIdleUnloadTimerLocked()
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

    private let logPrefix = "[Zonos3]"
    private let serverQueue = DispatchQueue(label: "vocalis.zonos3.server")
    private let networkQueue = DispatchQueue(label: "vocalis.zonos3.network")

    private let pcmPlayer = PCMStreamingPlayer(
        logPrefix: "[Zonos3]",
        initialSampleRate: zonos3SampleRate,
        queueLabel: "vocalis.zonos3.audio"
    )
    private let orderedPCM = OrderedInt16PCMPlayback()
    private let synthesisCoordinator = ChunkedSynthesisCoordinator(
        maxConcurrentRequests: 1,
        logPrefix: "[Zonos3]"
    )

    private var serverProcess: Process?
    private var serverPort: Int = 8100
    private var idleUnloadWorkItem: DispatchWorkItem?

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var lastPreparedVoice: String?
    private var pendingLanguage: String?
    private var pendingSpeed: Float = 1.0
    /// Concrete server voice id (`<builtin>` or `clone:<id>`).
    private var pendingVoice: String = Zonos3Voice.savannah.rawValue
    private var activeUtteranceSession: UUID?

    override init() {
        super.init()
    }

    deinit {
        idleUnloadWorkItem?.cancel()
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: logPrefix)
    }

    private var serverURL: URL {
        URL(string: "http://127.0.0.1:\(serverPort)")!
    }

    private var healthURL: URL {
        serverURL.appendingPathComponent("health")
    }

    /// Must be called on `serverQueue`.
    private func cancelIdleUnloadTimerLocked() {
        idleUnloadWorkItem?.cancel()
        idleUnloadWorkItem = nil
    }

    /// Must be called on `serverQueue`.
    private func scheduleIdleUnloadTimerLocked() {
        cancelIdleUnloadTimerLocked()
        guard serverProcess != nil else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idleUnloadWorkItem = nil
            guard self.serverProcess != nil else { return }
            if self.pcmPlayer.isSpeaking
                || self.synthesisCoordinator.activeRequestCount > 0
                || !self.synthesisCoordinator.chunkQueue.isEmpty {
                self.scheduleIdleUnloadTimerLocked()
                return
            }
            print("\(self.logPrefix) Idle for 10 minutes; unloading server to free RAM.")
            self.lastPreparedVoice = nil
            self.stopServer()
        }
        idleUnloadWorkItem = workItem
        serverQueue.asyncAfter(deadline: .now() + zonos3IdleUnloadTimeout, execute: workItem)
    }

    private func ensureServerRunning() throws {
        #if !arch(arm64)
        throw Zonos3Error.unsupportedPlatform
        #endif

        if let process = serverProcess, process.isRunning,
           LocalDevEnvironment.isServerHealthy(healthURL: healthURL) {
            return
        }

        stopServer()
        lastPreparedVoice = nil

        guard let projectRoot = locateZonos3ProjectRoot() else {
            throw Zonos3Error.projectNotFound
        }

        guard let scriptPath = locateServerScript(in: projectRoot) else {
            throw Zonos3Error.scriptNotFound
        }

        serverPort = LocalDevEnvironment.findFreePort(startingAt: 8100) ?? 8100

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
            throw Zonos3Error.runnerNotFound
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
            logPrefix: "[Zonos3 Server]"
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
            throw Zonos3Error.serverStartFailed
        }

        print("\(logPrefix) Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: logPrefix)
    }

    private func locateZonos3ProjectRoot() -> String? {
        if let bundled = Bundle.main.path(forResource: "pyproject", ofType: "toml", inDirectory: "zonos3") {
            return URL(fileURLWithPath: bundled).deletingLastPathComponent().path
        }

        let sourceRepoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("zonos3").path

        let projectPaths = [
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("zonos3").path,
            FileManager.default.currentDirectoryPath + "/zonos3",
            sourceRepoRoot,
            NSHomeDirectory() + "/Documents/Code/vocalis/zonos3",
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
        if let bundled = Bundle.main.path(forResource: "server", ofType: "py", inDirectory: "zonos3") {
            return bundled
        }

        let candidates = [
            (projectRoot as NSString).appendingPathComponent("server.py"),
            FileManager.default.currentDirectoryPath + "/zonos3/server.py",
            NSHomeDirectory() + "/Documents/Code/vocalis/zonos3/server.py",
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
            throw Zonos3Error.serverStartFailed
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
            throw Zonos3Error.serverStartFailed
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
                guard let self else { return }
                self.pcmPlayer.finishSpeaking(session: session)
                self.scheduleIdleUnloadTimerLocked()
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
            "model": zonos3ModelID,
            "input": text,
            "voice": pendingVoice,
            "language": pendingLanguage ?? "auto",
            "speed": pendingSpeed,
            "response_format": "pcm",
            "stream": true,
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

enum Zonos3Error: LocalizedError {
    case unsupportedPlatform
    case projectNotFound
    case scriptNotFound
    case runnerNotFound
    case serverStartFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "ZONOS3-Mini requires Apple Silicon (MLX). Use the native macOS voice on this Mac."
        case .projectNotFound:
            return "ZONOS3-Mini project not found. Ensure zonos3/pyproject.toml exists and run `uv sync` in zonos3/."
        case .scriptNotFound:
            return "ZONOS3-Mini server script not found. Ensure zonos3/server.py exists and run `uv sync` in zonos3/."
        case .runnerNotFound:
            return "Could not run ZONOS3-Mini server. Install uv (brew install uv) and run `uv sync` in zonos3/, or use python3."
        case .serverStartFailed:
            return "Failed to start ZONOS3-Mini server (first load can take several minutes while the model downloads)."
        }
    }
}
