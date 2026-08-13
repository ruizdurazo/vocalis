//
//  OmniVoiceEngine.swift
//  vocalis
//
//  OmniVoice speech engine — local FastAPI server (omnivoice/server.py).
//

import Foundation
import AVFoundation

enum OmniVoiceMode: String, CaseIterable, Identifiable {
    case auto
    case design
    case clone

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .design: return "Voice design"
        case .clone: return "Voice clone"
        }
    }
}

/// Presets for `num_step` in `/synthesize` (quality vs. speed).
enum OmniVoiceDiffusionStepsPreset: Int, CaseIterable, Identifiable {
    case veryLow = 8
    case low = 16
    case medium = 24
    case high = 32
    case ultraHigh = 64

    var id: Int { rawValue }

    var menuTitle: String {
        switch self {
        case .veryLow: return "8 — Very low"
        case .low: return "16 — Low"
        case .medium: return "24 — Medium"
        case .high: return "32 — High"
        case .ultraHigh: return "64 — Ultra high"
        }
    }

    /// Maps legacy or unknown stored values to the closest allowed step count.
    static func normalizedStepCount(_ steps: Int) -> Int {
        if OmniVoiceDiffusionStepsPreset(rawValue: steps) != nil { return steps }
        let values = OmniVoiceDiffusionStepsPreset.allCases.map(\.rawValue)
        return values.min(by: { abs($0 - steps) < abs($1 - steps) }) ?? Self.low.rawValue
    }
}

/// OmniVoice engine: starts `uv run omnivoice/server.py` and streams PCM from `/synthesize`.
final class OmniVoiceEngine: NSObject, SpeechEngine, URLSessionDataDelegate {

    // MARK: - Configuration

    var mode: OmniVoiceMode = .clone

    /// For clone mode: basename of `omnivoice/voices/<id>.wav` (+ optional `.txt`).
    var voiceId: String = "alice"

    /// Voice design instruction (e.g. `female, british accent`). Used when `mode == .design`.
    var instruct: String = ""

    /// Overrides transcript file for clone mode when non-empty.
    var referenceText: String = ""

    /// When non-empty, overrides NLLanguage-detected code passed into `speak`.
    var languageOverride: String = ""

    /// OmniVoice `speed` passed to `/synthesize`. Kept in sync with `SpeechManager.speechRate` (Settings → Speech Speed).
    var speed: Float = 1.0

    /// 0 = omit `num_step` (model default).
    var numStep: Int = OmniVoiceDiffusionStepsPreset.low.rawValue

    /// PyTorch device passed to the server: `"cpu"` (stable) or `"mps"` (faster but may crash on some setups).
    var backendDevice: String = "cpu"

    /// With MPS, pass `--mps-fp16` for faster float16 (may crash); default server behavior is float32 on MPS.
    var mpsUseFloat16: Bool = false

    // MARK: - SpeechEngine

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
                    self.chunkSynthesisLanguage = override
                } else if let lang = language, !lang.isEmpty {
                    self.chunkSynthesisLanguage = lang
                } else {
                    self.chunkSynthesisLanguage = nil
                }
                print("[OmniVoice] Split text into \(chunks.count) chunks")
                self.processNextChunk()
            } catch {
                print("[OmniVoice] Failed to start server: \(error.localizedDescription)")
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

    /// Stops the child server so the next `speak` picks up a new `--device` (e.g. after toggling MPS in Settings).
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

    private let logPrefix = "[OmniVoice]"
    private let serverQueue = DispatchQueue(label: "vocalis.omnivoice.server")
    private let networkQueue = DispatchQueue(label: "vocalis.omnivoice.network")

    private let pcmPlayer = PCMStreamingPlayer(
        logPrefix: "[OmniVoice]",
        initialSampleRate: 24_000,
        queueLabel: "vocalis.omnivoice.audio"
    )
    private let orderedPCM = OrderedInt16PCMPlayback()
    private let synthesisCoordinator = ChunkedSynthesisCoordinator(
        maxConcurrentRequests: 4,
        logPrefix: "[OmniVoice]"
    )

    private var serverProcess: Process?
    private var serverPort: Int = 5055

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

  /// Language hint for all chunks in the current `speak` session (BCP-47 or OmniVoice-supported name).
    private var chunkSynthesisLanguage: String?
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
        if let process = serverProcess, process.isRunning,
           LocalDevEnvironment.isServerHealthy(healthURL: healthURL) {
            return
        }

        stopServer()

        guard let scriptPath = locateServerScript() else {
            throw OmniVoiceError.scriptNotFound
        }

        serverPort = LocalDevEnvironment.findFreePort(startingAt: 5055) ?? 5055

        let deviceArg = (backendDevice == "mps") ? "mps" : "cpu"

        var args: [String] = [
            "--host", "127.0.0.1",
            "--port", String(serverPort),
            "--device", deviceArg
        ]
        if deviceArg == "mps", mpsUseFloat16 {
            args.append("--mps-fp16")
        }

        let process = Process()
        let projectRoot = (scriptPath as NSString).deletingLastPathComponent
        if let pythonPath = LocalPythonServerLifecycle.locateProjectPython(in: projectRoot) {
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = [scriptPath] + args
        } else if let uvPath = LocalDevEnvironment.locateExecutable(named: "uv") {
            process.executableURL = URL(fileURLWithPath: uvPath)
            process.arguments = ["run", scriptPath] + args
        } else if let pythonPath = LocalDevEnvironment.locateExecutable(named: "python3") {
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = [scriptPath] + args
        } else {
            throw OmniVoiceError.pythonNotFound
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
            logPrefix: "[OmniVoice Server]"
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
            throw OmniVoiceError.serverStartFailed
        }

        print("\(logPrefix) Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: logPrefix)
    }

    private func locateServerScript() -> String? {
        if let bundlePath = Bundle.main.path(forResource: "server", ofType: "py", inDirectory: "omnivoice") {
            return bundlePath
        }

        let projectPaths = [
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("omnivoice/server.py").path,
            FileManager.default.currentDirectoryPath + "/omnivoice/server.py",
            NSHomeDirectory() + "/Documents/Code/vocalis/omnivoice/server.py"
        ]

        for path in projectPaths where FileManager.default.fileExists(atPath: path) {
            return path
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
        guard let url = URL(string: "/synthesize", relativeTo: serverURL) else {
            print("\(logPrefix) Invalid server URL")
            synthesisCoordinator.recordSynthesisStartFailure()
            processNextChunk()
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var payload: [String: Any] = [
            "text": text,
            "mode": mode.rawValue,
            "voice": voiceId,
            "speed": Double(speed)
        ]

        let trimmedInstruct = instruct.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedInstruct.isEmpty {
            payload["instruct"] = trimmedInstruct
        }

        let trimmedRef = referenceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRef.isEmpty {
            payload["reference_text"] = trimmedRef
        }

        if let lang = chunkSynthesisLanguage, !lang.isEmpty {
            payload["language"] = lang
        }

        if numStep > 0 {
            payload["num_step"] = numStep
        }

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
                self.synthesisCoordinator.synthesisTaskFinished(
                    sessionMatches: taskSession == self.pcmPlayer.sessionId,
                    processNext: { self.processNextChunk() }
                )
            }
        }
    }
}

enum OmniVoiceError: LocalizedError {
    case scriptNotFound
    case pythonNotFound
    case serverStartFailed

    var errorDescription: String? {
        switch self {
        case .scriptNotFound:
            return "OmniVoice server script not found. Ensure omnivoice/server.py exists and run `uv sync` in omnivoice/."
        case .pythonNotFound:
            return "Python not found. Install Python 3.11+ and uv (brew install uv)."
        case .serverStartFailed:
            return "Failed to start OmniVoice server (first load can take several minutes while the model downloads)."
        }
    }
}
