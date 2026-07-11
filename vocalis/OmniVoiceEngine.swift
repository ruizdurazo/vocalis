//
//  OmniVoiceEngine.swift
//  vocalis
//
//  OmniVoice speech engine — local FastAPI server (omnivoice/server.py).
//

import Foundation
import AVFoundation
import Darwin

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

        serverQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.ensureServerRunning()
                self.nextChunkIndex = 0
                self.networkQueue.sync { [weak self] in self?.purgePCMStaging() }
                let chunks = self.splitIntoChunks(text)
                self.chunkQueue = chunks
                self.activeRequestCount = 0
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
                self.audioQueue.async {
                    self.isSpeaking = false
                }
            }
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
            self.purgePCMStaging()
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
            self.chunkQueue.removeAll()
            self.activeRequestCount = 0
            self.nextChunkIndex = 0
            self.stopServer()
        }

        networkQueue.sync { [weak self] in
            guard let self else { return }
            for task in self.currentTasks {
                task.cancel()
            }
            self.currentTasks.removeAll()
            self.purgePCMStaging()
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

    private let serverQueue = DispatchQueue(label: "vocalis.omnivoice.server")
    private let networkQueue = DispatchQueue(label: "vocalis.omnivoice.network")
    private let audioQueue = DispatchQueue(label: "vocalis.omnivoice.audio")

    private var serverProcess: Process?
    private var serverPort: Int = 5055

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var sampleRate: Double = 24_000

    private var shouldInterruptNextBuffer = false

    private var sessionId = UUID()
    private var pendingBuffers = 0

    private var chunkQueue: [String] = []
    private var activeRequestCount = 0
    /// Several chunks may synthesize in parallel; PCM is always played in chunk index order.
    private let maxConcurrentRequests = 4
    private var currentTasks: [URLSessionDataTask] = []

    /// Monotonic index for each `/synthesize` request in the current utterance (0, 1, 2, …).
    private var nextChunkIndex: Int = 0
    /// Only `playbackChunkIndex` may be converted to audio; later chunks accumulate in `pcmStagingByChunk`.
    private var playbackChunkIndex: Int = 0
    private var pcmStagingByChunk: [Int: Data] = [:]
    private var synthesisCompleteForChunk: Set<Int> = []
    private var taskIdToChunkIndex: [Int: Int] = [:]

    private func purgePCMStaging() {
        playbackChunkIndex = 0
        pcmStagingByChunk.removeAll()
        synthesisCompleteForChunk.removeAll()
        taskIdToChunkIndex.removeAll()
    }

    /// Language hint for all chunks in the current `speak` session (BCP-47 or OmniVoice-supported name).
    private var chunkSynthesisLanguage: String?

    override init() {
        super.init()
        setupAudio(sampleRate: 24_000)
    }

    deinit {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: "[OmniVoice]")
    }

    private var serverURL: URL {
        URL(string: "http://127.0.0.1:\(serverPort)")!
    }

    private func ensureServerRunning() throws {
        if let process = serverProcess, process.isRunning, isServerHealthy() {
            return
        }

        stopServer()

        guard let scriptPath = locateServerScript() else {
            throw OmniVoiceError.scriptNotFound
        }

        serverPort = findFreePort(startingAt: 5055) ?? 5055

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
        } else if let uvPath = locateExecutable(named: "uv") {
            process.executableURL = URL(fileURLWithPath: uvPath)
            process.arguments = ["run", scriptPath] + args
        } else if let pythonPath = locateExecutable(named: "python3") {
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

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("[OmniVoice Server] \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("[OmniVoice Server] \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        try process.run()
        serverProcess = process

        print("[OmniVoice] Starting server on port \(serverPort)...")

        let healthy = waitForServerHealthy(timeout: 600.0)
        if !healthy {
            stopServer()
            throw OmniVoiceError.serverStartFailed
        }

        print("[OmniVoice] Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: "[OmniVoice]")
    }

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

    private func splitIntoChunks(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var sentences = [String]()
        trimmed.enumerateSubstrings(in: trimmed.startIndex..., options: [.bySentences, .localized]) { substring, _, _, _ in
            if let s = substring?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                sentences.append(s)
            }
        }
        if sentences.isEmpty {
            sentences = [trimmed]
        }

        let maxCharsPerChunk = 280
        var chunks = [String]()
        var current = ""

        for sentence in sentences {
            if current.isEmpty {
                current = sentence
                continue
            }
            if current.count + 1 + sentence.count <= maxCharsPerChunk {
                current += " " + sentence
            } else {
                chunks.append(current)
                current = sentence
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }

        return chunks
    }

    private func processNextChunk() {
        while activeRequestCount < maxConcurrentRequests, !chunkQueue.isEmpty {
            let text = chunkQueue.removeFirst()
            let chunkIndex = nextChunkIndex
            nextChunkIndex += 1
            activeRequestCount += 1
            synthesize(text: text, chunkIndex: chunkIndex)
        }

        if chunkQueue.isEmpty, activeRequestCount == 0 {
            finishSpeaking(session: sessionId)
        }
    }

    private func synthesize(text: String, chunkIndex: Int) {
        guard let url = URL(string: "/synthesize", relativeTo: serverURL) else {
            print("[OmniVoice] Invalid server URL")
            activeRequestCount -= 1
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
            print("[OmniVoice] Failed to encode request: \(error)")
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
            print("[OmniVoice] Server returned status code: \(http.statusCode)")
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
                print("[OmniVoice] Request failed: \(error)")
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
        }

        serverQueue.async { [weak self] in
            guard let self else { return }
            if mySession == self.sessionId {
                self.activeRequestCount = max(0, self.activeRequestCount - 1)
                self.processNextChunk()
            }
        }
    }

    private func ingestPCMChunk(chunkIndex: Int, data: Data) {
        pcmStagingByChunk[chunkIndex, default: Data()].append(data)
        flushPlaybackHeadIfPossible()
    }

    /// Emits PCM in strict chunk order: chunk `n+1` never reaches `playPCM` until chunk `n` is fully received and drained.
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

            // Single trailing byte waiting for another byte; or complete with odd tail.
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
        // Each chunk gets its own HTTP response with X-Sample-Rate. Rebuilding the engine here
        // would stop playback and drop queued buffers while earlier chunks are still playing.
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
            print("[OmniVoice] Audio engine start failed (\(error)); rebuilding graph")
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
