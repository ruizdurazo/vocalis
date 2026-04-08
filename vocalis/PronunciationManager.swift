import Foundation
import Combine
import SwiftUI

struct PronunciationReplacement: Codable, Identifiable {
    let id: UUID
    var original: String
    var replacement: String
    var ignoreCase: Bool
    
    init(id: UUID = UUID(), original: String, replacement: String, ignoreCase: Bool = true) {
        self.id = id
        self.original = original
        self.replacement = replacement
        self.ignoreCase = ignoreCase
    }
}

class PronunciationManager: ObservableObject {
    private static let replacementsDefaultsKey = "pronunciationReplacements"
    
    @Published var replacements: [PronunciationReplacement] = [] {
        didSet {
            persistReplacements()
        }
    }
    
    init() {
        loadReplacements()
    }
    
    /// Process text by applying all pronunciation replacements
    func process(text: String) -> String {
        var processedText = text
        
        // Sort replacements by length (longest first) to handle overlapping cases correctly
        let sortedReplacements = replacements.sorted { $0.original.count > $1.original.count }
        
        for replacement in sortedReplacements {
            if replacement.original.isEmpty {
                continue
            }
            
            if replacement.ignoreCase {
                // Case-insensitive replacement
                let options: String.CompareOptions = [.caseInsensitive, .literal]
                var searchRange = processedText.startIndex..<processedText.endIndex
                
                while let range = processedText.range(of: replacement.original, options: options, range: searchRange) {
                    processedText.replaceSubrange(range, with: replacement.replacement)
                    // Update search range to continue after the replacement
                    let startIndex = processedText.index(range.lowerBound, offsetBy: replacement.replacement.count)
                    searchRange = startIndex..<processedText.endIndex
                }
            } else {
                // Case-sensitive replacement
                processedText = processedText.replacingOccurrences(of: replacement.original, with: replacement.replacement)
            }
        }
        
        return processedText
    }
    
    func addReplacement(_ replacement: PronunciationReplacement) {
        replacements.append(replacement)
    }
    
    func removeReplacement(at indexSet: IndexSet) {
        replacements.remove(atOffsets: indexSet)
    }
    
    func updateReplacement(_ replacement: PronunciationReplacement) {
        if let index = replacements.firstIndex(where: { $0.id == replacement.id }) {
            replacements[index] = replacement
        }
    }
    
    private func persistReplacements() {
        do {
            let data = try JSONEncoder().encode(replacements)
            UserDefaults.standard.set(data, forKey: Self.replacementsDefaultsKey)
        } catch {
            print("Failed to persist pronunciation replacements: \(error)")
        }
    }
    
    private func loadReplacements() {
        guard let data = UserDefaults.standard.data(forKey: Self.replacementsDefaultsKey) else {
            // First time: add default example rule
            replacements = [
                PronunciationReplacement(
                    original: "EBITDA",
                    replacement: "E-bit-da",
                    ignoreCase: true
                )
            ]
            return
        }
        
        do {
            replacements = try JSONDecoder().decode([PronunciationReplacement].self, from: data)
        } catch {
            print("Failed to load pronunciation replacements: \(error)")
            // If loading fails, add default example rule
            replacements = [
                PronunciationReplacement(
                    original: "EBITDA",
                    replacement: "E-bit-da",
                    ignoreCase: true
                )
            ]
        }
    }
}

