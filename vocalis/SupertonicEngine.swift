//
//  SupertonicEngine.swift
//  vocalis
//
//  Supertonic 3 — local `supertonic serve` (ONNX). See supertonic/pyproject.toml.
//

import AVFoundation
import Darwin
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
                self.networkQueue.sync { [weak self] in
                    self?.purgeStaging()
                }
                let prepared = Utils.sanitizeForSupertonic(text)
                let chunks = Utils.chunkText(text: prepared, maxLength: 280, maxWords: nil)
                self.chunkQueue = chunks
                self.activeRequestCount = 0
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
            self.purgeStaging()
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

    private let serverQueue = DispatchQueue(label: "vocalis.supertonic.server")
    private let networkQueue = DispatchQueue(label: "vocalis.supertonic.network")
    private let audioQueue = DispatchQueue(label: "vocalis.supertonic.audio")

    private var serverProcess: Process?
    private var serverPort: Int = 6060

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var sampleRate: Double = 44_100

    private var shouldInterruptNextBuffer = false

    private var sessionId = UUID()
    private var pendingBuffers = 0

    private var chunkQueue: [String] = []
    private var activeRequestCount = 0
    /// Server serializes synthesis; keep client concurrency low to limit WAV buffering.
    private let maxConcurrentRequests = 1
    private var currentTasks: [URLSessionDataTask] = []

    private var nextChunkIndex = 0
    private var playbackChunkIndex = 0
    private var wavStagingByChunk: [Int: Data] = [:]
    private var synthesisCompleteForChunk: Set<Int> = []
    private var taskIdToChunkIndex: [Int: Int] = [:]
    private var responseDataByTask: [Int: Data] = [:]

    private var chunkSynthesisLang: String = "na"

    override init() {
        super.init()
        setupAudio(sampleRate: 44_100)
    }

    deinit {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: "[Supertonic]")
    }

    private var serverURL: URL {
        URL(string: "http://127.0.0.1:\(serverPort)")!
    }

    private func purgeStaging() {
        playbackChunkIndex = 0
        wavStagingByChunk.removeAll()
        synthesisCompleteForChunk.removeAll()
        taskIdToChunkIndex.removeAll()
        responseDataByTask.removeAll()
    }

    private func ensureServerRunning() throws {
        if let process = serverProcess, process.isRunning, isServerHealthy() {
            return
        }

        stopServer()

        guard let projectRoot = locateSupertonicProjectRoot() else {
            throw SupertonicError.projectNotFound
        }

        serverPort = findFreePort(startingAt: 6060) ?? 6060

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
        } else if let uvPath = locateExecutable(named: "uv") {
            process.executableURL = URL(fileURLWithPath: uvPath)
            process.arguments = ["run", "supertonic"] + serveArgs
        } else if let global = locateExecutable(named: "supertonic") {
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

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("[Supertonic Server] \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("[Supertonic Server] \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        try process.run()
        serverProcess = process

        print("[Supertonic] Starting server on port \(serverPort)...")

        let healthy = waitForServerHealthy(timeout: 600.0)
        if !healthy {
            stopServer()
            throw SupertonicError.serverStartFailed
        }

        print("[Supertonic] Server is ready!")
    }

    private func stopServer() {
        LocalPythonServerLifecycle.stop(&serverProcess, logPrefix: "[Supertonic]")
    }

    /// Returns true when the server responds HTTP 200 on `/v1/health` (503 while model loads).
    private func isServerHealthy() -> Bool {
        let url = serverURL.appendingPathComponent("v1/health")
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
        guard let url = URL(string: "/v1/tts", relativeTo: serverURL) else {
            print("[Supertonic] Invalid server URL")
            activeRequestCount -= 1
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
            print("[Supertonic] Failed to encode request: \(error)")
            activeRequestCount -= 1
            processNextChunk()
            return
        }

        let task = urlSession.dataTask(with: request)
        networkQueue.sync { [weak self] in
            guard let self else { return }
            self.taskIdToChunkIndex[task.taskIdentifier] = chunkIndex
            self.responseDataByTask[task.taskIdentifier] = Data()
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
            print("[Supertonic] Server returned status code: \(http.statusCode)")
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
            let tid = dataTask.taskIdentifier
            self.responseDataByTask[tid, default: Data()].append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let mySession = sessionId

        if let error = error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                // Expected for stop() or failed chunks.
            } else {
                print("[Supertonic] Request failed: \(error)")
            }
        }

        networkQueue.async { [weak self] in
            guard let self else { return }
            let tid = task.taskIdentifier
            self.currentTasks.removeAll { $0.taskIdentifier == tid }

            let finishedIndex = self.taskIdToChunkIndex.removeValue(forKey: tid)
            let wavData = self.responseDataByTask.removeValue(forKey: tid) ?? Data()

            if let idx = finishedIndex, error == nil, !wavData.isEmpty {
                if let decoded = SupertonicWAVDecoder.pcm16Mono(from: wavData) {
                    self.wavStagingByChunk[idx, default: Data()].append(decoded.pcm)
                    self.audioQueue.sync {
                        if abs(self.sampleRate - decoded.sampleRate) >= 0.5 {
                            self.setupAudio(sampleRate: decoded.sampleRate)
                        }
                    }
                } else {
                    print("[Supertonic] Failed to decode WAV for chunk \(idx) (\(wavData.count) bytes)")
                }
            }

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

    /// Plays decoded PCM in strict chunk order (same contract as OmniVoice).
    private func flushPlaybackHeadIfPossible() {
        while true {
            let index = playbackChunkIndex
            var buf = wavStagingByChunk[index] ?? Data()

            let fullByteLength = (buf.count / 2) * 2
            if fullByteLength > 0 {
                let aligned = Data(buf.prefix(fullByteLength))
                buf.removeFirst(fullByteLength)
                if buf.isEmpty {
                    wavStagingByChunk.removeValue(forKey: index)
                } else {
                    wavStagingByChunk[index] = buf
                }
                audioQueue.sync { [weak self] in
                    self?.playPCM(aligned)
                }
                continue
            }

            if buf.isEmpty {
                if synthesisCompleteForChunk.contains(index) {
                    wavStagingByChunk.removeValue(forKey: index)
                    playbackChunkIndex += 1
                    continue
                }
                return
            }

            if synthesisCompleteForChunk.contains(index) {
                wavStagingByChunk.removeValue(forKey: index)
                playbackChunkIndex += 1
                continue
            }

            wavStagingByChunk[index] = buf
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
            print("[Supertonic] Audio engine start failed (\(error)); rebuilding graph")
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
