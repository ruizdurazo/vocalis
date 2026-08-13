//
//  LocalDevEnvironment.swift
//  vocalis
//

import Foundation
import Darwin

/// Shared helpers for locating dev tools, binding local ports, and polling TTS server health.
enum LocalDevEnvironment {
    static func locateExecutable(named name: String) -> String? {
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

    static func findFreePort(startingAt start: Int) -> Int? {
        for port in start..<(start + 100) where isPortFree(port) {
            return port
        }
        return nil
    }

    static func isPortFree(_ port: Int) -> Bool {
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

    static func isServerHealthy(healthURL: URL, requestTimeout: TimeInterval = 5.0) -> Bool {
        var request = URLRequest(url: healthURL)
        request.timeoutInterval = requestTimeout

        let semaphore = DispatchSemaphore(value: 0)
        var isHealthy = false

        let task = URLSession.shared.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                isHealthy = true
            }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + requestTimeout)
        return isHealthy
    }

    static func waitForServerHealthy(
        healthURL: URL,
        timeout: TimeInterval,
        isChildProcessRunning: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if !isChildProcessRunning() {
                return false
            }
            if isServerHealthy(healthURL: healthURL) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    static func attachServerLogHandlers(stdout: Pipe, stderr: Pipe, logPrefix: String) {
        stdout.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("\(logPrefix) \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                print("\(logPrefix) \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
    }
}
