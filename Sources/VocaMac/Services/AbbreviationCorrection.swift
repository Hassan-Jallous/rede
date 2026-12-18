// A user may turn a spoken initialism into a much longer technical spelling.
// This gate runs only on edits. It never guesses replacements in a transcript.
import Foundation

enum AbbreviationCorrection {
    private static let vowels = Set("aeiouäöü")
    private static let separators = CharacterSet(charactersIn: ".,!?;:… \t\n")

    private static func compact(_ text: String) -> String {
        text.trimmingCharacters(in: separators)
    }

    private static func key(_ letters: String) -> String {
        String(letters.lowercased().filter { !vowels.contains($0) }.map { char in
            char == "c" || char == "q" ? "k" : char
        })
    }

    private static func initials(_ heard: String) -> String? {
        guard heard.utf8.count <= 32 else { return nil }
        let token = compact(heard)
        let groups = token.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "-" })
        guard groups.count == 1 || groups.allSatisfy({ $0.count == 1 }) else { return nil }
        let letters = groups.joined()
        guard (2...6).contains(letters.count), letters.allSatisfy({ $0.isLetter && $0.isUppercase }),
              letters.lowercased().allSatisfy({ !vowels.contains($0) }) else { return nil }
        return key(letters)
    }

    static func matches(_ heard: String, _ corrected: String) -> Bool {
        guard let original = initials(heard), corrected.utf8.count <= 48 else { return false }
        let target = compact(corrected)
        guard (3...12).contains(target.count), target.count > original.count,
              target.allSatisfy(\.isLetter), target.lowercased().contains(where: vowels.contains) else { return false }
        return original == key(target)
    }

    // A one-word span can temporarily contain only the first key the user
    // typed. Keep the span, but require a full match before learning anything.
    static func isPartial(_ heard: String, _ edited: String) -> Bool {
        guard let original = initials(heard), edited.utf8.count <= 48 else { return false }
        let target = compact(edited)
        return target.count <= 12 && target.allSatisfy(\.isLetter) && original.hasPrefix(key(target))
    }
}
