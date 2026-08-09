import Foundation
import AVFoundation
import Darwin

enum TTSEngineType: String, CaseIterable, Identifiable {
    case native = "Native (macOS)"
    case omnivoice = "OmniVoice (Local)"
    case supertonic = "Supertonic 3 (Local)"
    case qwen3 = "Qwen3-TTS (Local)"

    static var enabledCases: [TTSEngineType] {
        #if arch(arm64)
        return [.native, .omnivoice, .supertonic, .qwen3]
        #else
        return [.native, .omnivoice, .supertonic, .qwen3]
        #endif
    }

    var id: String { self.rawValue }
}

protocol SpeechEngine: AnyObject {
    var isSpeaking: Bool { get }
    func speak(text: String, language: String?)
    func stop()
    /// Tear down playback and any child processes. Called only on app quit.
    func shutdown()
}

extension SpeechEngine {
    func shutdown() {}
}

/// Gracefully stops a Python TTS server and any child processes (`uv` → `python`, etc.).
enum LocalPythonServerLifecycle {
    nonisolated static func locateProjectPython(in projectRoot: String) -> String? {
        let candidates = [
            (projectRoot as NSString).appendingPathComponent(".venv/bin/python3"),
            (projectRoot as NSString).appendingPathComponent(".venv/bin/python"),
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    nonisolated static func stop(_ process: inout Process?, logPrefix: String) {
        guard let running = process else { return }
        let rootPID = running.processIdentifier
        defer { process = nil }

        let tree = collectProcessTree(rootPID: rootPID)
        guard !tree.isEmpty else { return }

        for pid in tree.reversed() where pid > 0 {
            kill(pid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline, tree.contains(where: isProcessRunning) {
            Thread.sleep(forTimeInterval: 0.05)
        }

        for pid in tree.reversed() where pid > 0 && isProcessRunning(pid) {
            print("\(logPrefix) Force-killing pid \(pid) (SIGKILL)")
            kill(pid, SIGKILL)
        }

        let killDeadline = Date().addingTimeInterval(0.5)
        while Date() < killDeadline, tree.contains(where: isProcessRunning) {
            Thread.sleep(forTimeInterval: 0.05)
        }

        print("\(logPrefix) Server stopped")
    }

    nonisolated private static func collectProcessTree(rootPID: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var queue = [rootPID]
        var index = 0
        while index < queue.count {
            let pid = queue[index]
            index += 1
            result.append(pid)
            queue.append(contentsOf: childPIDs(of: pid))
        }
        return result
    }

    nonisolated private static func childPIDs(of parentPID: pid_t) -> [pid_t] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var bufferSize = 0
        guard sysctl(&mib, u_int(mib.count), nil, &bufferSize, nil, 0) == 0, bufferSize > 0 else {
            return []
        }

        let procCount = bufferSize / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: procCount)
        guard sysctl(&mib, u_int(mib.count), &procs, &bufferSize, nil, 0) == 0 else {
            return []
        }

        return procs.compactMap { info -> pid_t? in
            info.kp_eproc.e_ppid == parentPID ? info.kp_proc.p_pid : nil
        }
    }

    nonisolated private static func isProcessRunning(_ pid: pid_t) -> Bool {
        pid > 0 && kill(pid, 0) == 0
    }
}
