//
//  OrderedInt16PCMPlayback.swift
//  vocalis
//

import Foundation

/// Stages int16 PCM by synthesis chunk index and emits aligned frames in strict order.
final class OrderedInt16PCMPlayback {
    private var playbackChunkIndex = 0
    private var stagingByChunk: [Int: Data] = [:]
    private var synthesisCompleteForChunk: Set<Int> = []

    func purge() {
        playbackChunkIndex = 0
        stagingByChunk.removeAll()
        synthesisCompleteForChunk.removeAll()
    }

    func ingestPCM(chunkIndex: Int, data: Data) {
        stagingByChunk[chunkIndex, default: Data()].append(data)
    }

    func markSynthesisComplete(chunkIndex: Int) {
        synthesisCompleteForChunk.insert(chunkIndex)
    }

    /// Drains playable PCM; `emitPCM` is invoked synchronously for each aligned slice.
    func flushPlaybackHead(emitPCM: (Data) -> Void) {
        flushPlaybackHeadIfPossible(emitPCM: emitPCM)
    }

    private func flushPlaybackHeadIfPossible(emitPCM: (Data) -> Void) {
        while true {
            let index = playbackChunkIndex
            var buf = stagingByChunk[index] ?? Data()

            let fullByteLength = (buf.count / 2) * 2
            if fullByteLength > 0 {
                let aligned = Data(buf.prefix(fullByteLength))
                buf.removeFirst(fullByteLength)
                if buf.isEmpty {
                    stagingByChunk.removeValue(forKey: index)
                } else {
                    stagingByChunk[index] = buf
                }
                emitPCM(aligned)
                continue
            }

            if buf.isEmpty {
                if synthesisCompleteForChunk.contains(index) {
                    stagingByChunk.removeValue(forKey: index)
                    playbackChunkIndex += 1
                    continue
                }
                return
            }

            if synthesisCompleteForChunk.contains(index) {
                stagingByChunk.removeValue(forKey: index)
                playbackChunkIndex += 1
                continue
            }

            stagingByChunk[index] = buf
            return
        }
    }

    /// Appends fully decoded PCM for a chunk (e.g. after WAV decode) then marks synthesis complete.
    func appendDecodedPCM(chunkIndex: Int, pcm: Data) {
        stagingByChunk[chunkIndex, default: Data()].append(pcm)
    }
}
