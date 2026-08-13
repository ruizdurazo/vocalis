//
//  ChunkedSynthesisCoordinator.swift
//  vocalis
//

import Foundation

/// Chunk queue, concurrent synthesis limits, and URLSession task tracking for streaming TTS.
final class ChunkedSynthesisCoordinator {
    let maxConcurrentRequests: Int
    let logPrefix: String

    private(set) var chunkQueue: [String] = []
    private(set) var activeRequestCount = 0
    private(set) var nextChunkIndex = 0
    private(set) var currentTasks: [URLSessionDataTask] = []
    private(set) var taskIdToChunkIndex: [Int: Int] = [:]
    /// Utterance `sessionId` captured when each task was started (for stale-completion guards).
    private(set) var taskIdToUtteranceSession: [Int: UUID] = [:]
    /// Accumulated response bodies keyed by task identifier (e.g. Supertonic WAV).
    private(set) var responseDataByTask: [Int: Data] = [:]

    init(maxConcurrentRequests: Int, logPrefix: String) {
        self.maxConcurrentRequests = maxConcurrentRequests
        self.logPrefix = logPrefix
    }

    func prepareForUtterance(chunks: [String]) {
        chunkQueue = chunks
        activeRequestCount = 0
        nextChunkIndex = 0
    }

    func clearSchedulingState() {
        chunkQueue.removeAll()
        activeRequestCount = 0
        nextChunkIndex = 0
    }

    func purgeNetworkState() {
        taskIdToChunkIndex.removeAll()
        taskIdToUtteranceSession.removeAll()
        responseDataByTask.removeAll()
    }

    func cancelAllTasks() {
        for task in currentTasks {
            task.cancel()
        }
        currentTasks.removeAll()
        purgeNetworkState()
    }

    func registerTask(
        _ task: URLSessionDataTask,
        chunkIndex: Int,
        utteranceSession: UUID,
        accumulateResponseBody: Bool
    ) {
        taskIdToChunkIndex[task.taskIdentifier] = chunkIndex
        taskIdToUtteranceSession[task.taskIdentifier] = utteranceSession
        if accumulateResponseBody {
            responseDataByTask[task.taskIdentifier] = Data()
        }
        currentTasks.append(task)
        task.resume()
    }

    func appendResponseData(taskIdentifier: Int, data: Data) {
        responseDataByTask[taskIdentifier, default: Data()].append(data)
    }

    func removeTask(taskIdentifier: Int) -> (chunkIndex: Int?, responseData: Data, utteranceSession: UUID?) {
        currentTasks.removeAll { $0.taskIdentifier == taskIdentifier }
        let chunkIndex = taskIdToChunkIndex.removeValue(forKey: taskIdentifier)
        let utteranceSession = taskIdToUtteranceSession.removeValue(forKey: taskIdentifier)
        let responseData = responseDataByTask.removeValue(forKey: taskIdentifier) ?? Data()
        return (chunkIndex, responseData, utteranceSession)
    }

    /// Starts synthesis for queued chunks up to concurrency limit.
    func processNextChunk(
        startSynthesis: (_ text: String, _ chunkIndex: Int) -> Void,
        onAllWorkComplete: () -> Void
    ) {
        while activeRequestCount < maxConcurrentRequests, !chunkQueue.isEmpty {
            let text = chunkQueue.removeFirst()
            let chunkIndex = nextChunkIndex
            nextChunkIndex += 1
            activeRequestCount += 1
            startSynthesis(text, chunkIndex)
        }

        if chunkQueue.isEmpty, activeRequestCount == 0 {
            onAllWorkComplete()
        }
    }

    func synthesisTaskFinished(sessionMatches: Bool, processNext: () -> Void) {
        guard sessionMatches else { return }
        activeRequestCount = max(0, activeRequestCount - 1)
        processNext()
    }

    func recordSynthesisStartFailure() {
        activeRequestCount = max(0, activeRequestCount - 1)
    }

    func logRequestFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        print("\(logPrefix) Request failed: \(error)")
    }
}
