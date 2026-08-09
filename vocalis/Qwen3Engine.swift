//
//  Qwen3Engine.swift
//  vocalis
//
//  Qwen3-TTS 0.6B Base — local MLX-Audio server (voice clone). See qwen3/pyproject.toml.
//

import AVFoundation
import Darwin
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

    private(set) var isSpeaking: Bool = false

    func speak(text: String, language: String?) {
        stop()

        audioQueue.async { [weak self] in
            guard let self else { return }
            self.isSpeaking = true
            self.shouldInterruptNextBuffer = true
            self.sessionId = UUID()
            self.pendingBuffers = 0
        }

        let speakLanguage = language
        serverQueue.async { [weak self] in
            guard let self else { return }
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
                self.nextChunkIndex = 0
                self.networkQueue.sync { [weak self] in
                    self?.purgeStaging()
                }
                let chunks = Utils.chunkText(text: text, maxLength: 240, maxWords: nil)
                self.chunkQueue = chunks
                self.activeRequestCount = 0
                print(
                    "[Qwen3] Split text into \(chunks.count) chunks "
                        + "(lang=\(self.pendingLanguage ?? "nil"), voice=\(self.pendingVoice))"
                )
                self.processNextChunk()
            } catch {
                print("[Qwen3] Failed to start server: \(error.localizedDescription)")
                self.audioQueue.async {
                    self.isSpeaking = false
                }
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
        serverQueue.async { [weak self] in
            self?.chunkQueue.removeAll()
            self?.activeRequestCount = 0
            self?.nextChunkIndex = 0
        }

        audioQueue.async { [weak self] in
            guard let self else { return }
            self.sessionId = UUID()
            self.playerNode?.stop()
            self.audioEngine?.stop()
            self.isSpeaking = false
            self.pendingBuffers = 0
        }

        networkQueue.async { [weak self] in
            guard let self else { return }
            for task in self.currentTasks {
                task.cancel()
            }
            self.currentTasks.removeAll()
            self.purgeStaging()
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
            self.chunkQueue.removeAll()
            self.activeRequestCount = 0
            self.nextChunkIndex = 0
            self.lastPreparedVoice = nil
            self.stopServer()
        }

        networkQueue.sync { [weak self] in
            guard let self else { return }
            for task in self.currentTasks {
                task.cancel()
            }
            self.currentTasks.removeAll()
            self.purgeStaging()
        }

        audioQueue.sync { [weak self] in
            guard let self else { return }
            self.sessionId = UUID()
            self.playerNode?.stop()
            self.audioEngine?.stop()
            self.isSpeaking = false
            self.pendingBuffers = 0
        }
    }

    // MARK: - Private

    private let serverQueue = DispatchQueue(label: "vocalis.qwen3.server")
    private let networkQueue = DispatchQueue(label: "vocalis.qwen3.network")
    private let audioQueue = DispatchQueue(label: "vocalis.qwen3.audio")

    private var serverProcess: Process?
    private var serverPort: Int = 8080

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var sampleRate: Double = qwen3SampleRate

    private var shouldInterruptNextBuffer = false

    private var sessionId = UUID()
    private var pendingBuffers = 0

    private var chunkQueue: [String] = []
    private var activeRequestCount = 0
    private let maxConcurrentRequests = 1
    private var currentTasks: [URLSessionDataTask] = []

    private var nextChunkIndex = 0
    private var playbackChunkIndex = 0
    private var pcmStagingByChunk: [Int: Data] = [:]
    private var synthesisCompleteForChunk: Set<Int> = []
    private var taskIdToChunkIndex: [Int: Int] = [:]
    private var lastPreparedVoice: String?
    private var pendingLanguage: String?
    /// Concrete `voices/<id>` used for the current speak session (never `"auto"`).
    private var pendingVoice: String = Qwen3BuiltinVoice.defaultVoice.rawValue

    override init() {
        super.init()
        setupAudio(sampleRate: qwen3SampleRate)
    }

    deinit {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: "[Qwen3]")
    }

    private var serverURL: URL {
        URL(string: "http://127.0.0.1:\(serverPort)")!
    }

    private func purgeStaging() {
        playbackChunkIndex = 0
        pcmStagingByChunk.removeAll()
        synthesisCompleteForChunk.removeAll()
        taskIdToChunkIndex.removeAll()
    }

    private func ensureServerRunning() throws {
        #if !arch(arm64)
        throw Qwen3Error.unsupportedPlatform
        #endif

        if let process = serverProcess, process.isRunning, isServerHealthy() {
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

        serverPort = findFreePort(startingAt: 8080) ?? 8080

        let serveArgs = [
            "--host", "127.0.0.1",
            "--port", String(serverPort),
        ]

        let process = Process()
        if let pythonPath = LocalPythonServerLifecycle.locateProjectPython(in: projectRoot) {
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = [scriptPath] + serveArgs
        } else if let uvPath = locateExecutable(named: "uv") {
            process.executableURL = URL(fileURLWithPath: uvPath)
            process.arguments = ["run", scriptPath] + serveArgs
        } else if let pythonPath = locateExecutable(named: "python3") {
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

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("[Qwen3 Server] \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("[Qwen3 Server] \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        try process.run()
        serverProcess = process

        print("[Qwen3] Starting server on port \(serverPort)...")

        let healthy = waitForServerHealthy(timeout: 600.0)
        if !healthy {
            stopServer()
            throw Qwen3Error.serverStartFailed
        }

        print("[Qwen3] Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: "[Qwen3]")
    }

    /// Returns true when the server responds HTTP 200 on `/health` (503 while model loads).
    private func isServerHealthy() -> Bool {
        let url = serverURL.appendingPathComponent("health")
        var request = URLRequest(url: url)
        request.timeoutInterval = 5.0

        let semaphore = DispatchSemaphore(value: 0)
        var isHealthy = false

        let task = URLSession.shared.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                isHealthy = true
            }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 5.0)
        return isHealthy
    }

    private func waitForServerHealthy(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if let process = serverProcess, !process.isRunning {
                return false
            }
            if isServerHealthy() {
                return true
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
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

    private func locateExecutable(named name: String) -> String? {
        let paths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            NSHomeDirectory() + "/.local/bin/\(name)",
            NSHomeDirectory() + "/.cargo/bin/\(name)"
        ]

        for path in paths where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        process.arguments = [name]
        let pipe = Pipe()
        process.standardOutput = pipe

        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty {
                return path
            }
        } catch {}

        return nil
    }

    private func findFreePort(startingAt start: Int) -> Int? {
        for port in start..<(start + 100) where isPortFree(port) {
            return port
        }
        return nil
    }

    private func isPortFree(_ port: Int) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                Darwin.bind(sock, ptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        return result == 0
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
            print("[Qwen3] Voice prepare failed with status \(statusCode)")
            throw Qwen3Error.serverStartFailed
        }
    }

    private func processNextChunk() {
        while activeRequestCount < maxConcurrentRequests, !chunkQueue.isEmpty {
            let text = chunkQueue.removeFirst()
            let chunkIndex = nextChunkIndex
            nextChunkIndex += 1
            let isLastChunk = chunkQueue.isEmpty
            activeRequestCount += 1
            synthesize(text: text, chunkIndex: chunkIndex, releaseMemory: isLastChunk)
        }

        if chunkQueue.isEmpty, activeRequestCount == 0 {
            finishSpeaking(session: sessionId)
        }
    }

    private func synthesize(text: String, chunkIndex: Int, releaseMemory: Bool) {
        guard let url = URL(string: "/v1/audio/speech", relativeTo: serverURL) else {
            print("[Qwen3] Invalid server URL")
            activeRequestCount -= 1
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
            print("[Qwen3] Failed to encode request: \(error)")
            activeRequestCount -= 1
            processNextChunk()
            return
        }

        let task = urlSession.dataTask(with: request)
        networkQueue.sync { [weak self] in
            guard let self else { return }
            self.taskIdToChunkIndex[task.taskIdentifier] = chunkIndex
            self.currentTasks.append(task)
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        if !(200..<300).contains(http.statusCode) {
            print("[Qwen3] Server returned status code: \(http.statusCode)")
            completionHandler(.cancel)
            return
        }

        if let srStr = http.value(forHTTPHeaderField: "X-Sample-Rate"),
           let sr = Double(srStr), sr > 1000 {
            audioQueue.sync { [weak self] in
                self?.setupAudio(sampleRate: sr)
            }
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }

        networkQueue.async { [weak self] in
            guard let self else { return }
            guard let chunkIndex = self.taskIdToChunkIndex[dataTask.taskIdentifier] else { return }
            self.ingestPCMChunk(chunkIndex: chunkIndex, data: data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let mySession = sessionId

        if let error = error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                // Expected for stop() or failed chunks.
            } else {
                print("[Qwen3] Request failed: \(error)")
            }
        }

        networkQueue.async { [weak self] in
            guard let self else { return }
            self.currentTasks.removeAll { $0.taskIdentifier == task.taskIdentifier }

            let finishedIndex = self.taskIdToChunkIndex.removeValue(forKey: task.taskIdentifier)
            if let idx = finishedIndex {
                self.synthesisCompleteForChunk.insert(idx)
                self.flushPlaybackHeadIfPossible()
            }

            self.serverQueue.async { [weak self] in
                guard let self else { return }
                if mySession == self.sessionId {
                    self.activeRequestCount = max(0, self.activeRequestCount - 1)
                    self.processNextChunk()
                }
            }
        }
    }

    private func ingestPCMChunk(chunkIndex: Int, data: Data) {
        pcmStagingByChunk[chunkIndex, default: Data()].append(data)
        flushPlaybackHeadIfPossible()
    }

    private func flushPlaybackHeadIfPossible() {
        while true {
            let index = playbackChunkIndex
            var buf = pcmStagingByChunk[index] ?? Data()

            let fullByteLength = (buf.count / 2) * 2
            if fullByteLength > 0 {
                let aligned = Data(buf.prefix(fullByteLength))
                buf.removeFirst(fullByteLength)
                if buf.isEmpty {
                    pcmStagingByChunk.removeValue(forKey: index)
                } else {
                    pcmStagingByChunk[index] = buf
                }
                audioQueue.sync { [weak self] in
                    self?.playPCM(aligned)
                }
                continue
            }

            if buf.isEmpty {
                if synthesisCompleteForChunk.contains(index) {
                    pcmStagingByChunk.removeValue(forKey: index)
                    playbackChunkIndex += 1
                    continue
                }
                return
            }

            if synthesisCompleteForChunk.contains(index) {
                pcmStagingByChunk.removeValue(forKey: index)
                playbackChunkIndex += 1
                continue
            }

            pcmStagingByChunk[index] = buf
            return
        }
    }

    private func setupAudio(sampleRate: Double) {
        if audioEngine != nil, playerNode != nil, abs(sampleRate - self.sampleRate) < 0.5 {
            return
        }

        self.sampleRate = sampleRate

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
            print("[Qwen3] Audio engine start failed (\(error)); rebuilding graph")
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

    private func finishSpeaking(session: UUID) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            guard session == self.sessionId else { return }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.audioQueue.async {
                    guard session == self.sessionId else { return }
                    if self.pendingBuffers == 0 {
                        self.playerNode?.stop()
                        self.audioEngine?.stop()
                        self.isSpeaking = false
                    }
                }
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
