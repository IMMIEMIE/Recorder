import Foundation

enum DuoSentences {
    /// The fallback recognizer supplies cumulative text with automatic
    /// punctuation. Trust its latest sentence marks, including revisions.
    /// A comma, word count, line length or pause never ends a sentence.
    static func segment(_ text: String, finished: Bool, provisionalEnding: Bool = false)
        -> (lines: [String], readyCount: Int) {
        let words = units(in: text)
        guard !words.isEmpty else { return ([], 0) }
        var lines: [String] = []
        var offset = text.startIndex
        for i in words.indices {
            let next = i + 1
            let until = next < words.count ? words[next].range.lowerBound : text.endIndex
            let gap = text[words[i].range.upperBound..<until]
            if provisionalEnding && next == words.count && !finished { break }
            let numberTail = next == words.count && words[i].key.last?.isNumber == true
            if gap.contains(where: { $0.isNewline || "。！？!?".contains($0) })
                || (gap.contains(".") && !numberTail && !isAbbreviation(words[i].key)) {
                lines.append(text[offset..<until].trimmingCharacters(in: .whitespacesAndNewlines))
                offset = until
            }
        }
        let complete = lines.count
        if offset < text.endIndex {
            lines.append(text[offset...].trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (lines, finished ? lines.count : complete)
    }

    /// Keep an unfinished phrase together when recognition changes windows.
    static func join(_ left: String, _ right: String) -> String {
        guard let a = left.last, let b = right.first else { return left + right }
        let needsSpace = (a.isLetter || a.isNumber || ",;:".contains(a)) && (b.isLetter || b.isNumber)
        func compact(_ c: Character) -> Bool {
            guard let scalar = c.unicodeScalars.first else { return false }
            return scalar.properties.isIdeographic || (0x3040...0x30ff).contains(scalar.value)
        }
        return left + (needsSpace && !compact(a) && !compact(b) ? " " : "") + right
    }

    static func sameContent(_ lhs: String, _ rhs: String) -> Bool {
        units(in: lhs).elementsEqual(units(in: rhs), by: { $0.key == $1.key })
    }

    private struct Unit {
        let range: Range<String.Index>
        let key: String
    }

    /// Keep word and number boundaries, apostrophes, signs, percentages and
    /// decimal separators. Ignore only spacing and ordinary dictation punctuation.
    private static func units(in text: String) -> [Unit] {
        var result: [Unit] = []
        var start: String.Index?
        func flush(_ end: String.Index) {
            guard let lower = start else { return }
            result.append(Unit(range: lower..<end, key: text[lower..<end].lowercased()))
            start = nil
        }
        for index in text.indices {
            let char = text[index]
            if char.isWhitespace || "。！？!?;；，、：”」』）)]\"".contains(char) {
                flush(index)
            } else if ".,:".contains(char) {
                let next = text.index(after: index)
                if char == ".", next < text.endIndex, text[next].isNumber,
                   start == nil || "+-".contains(text[text.index(before: index)]) {
                    if start == nil { start = index }
                    continue
                }
                if index > text.startIndex, next < text.endIndex {
                    let previous = text[text.index(before: index)]
                    let following = text[next]
                    if previous.isNumber && following.isNumber { continue }
                    // Initialisms and domains have internal dots, not stops.
                    if char == ".", previous.isASCII, following.isASCII,
                       previous.isLetter, following.isLetter { continue }
                }
                flush(index)
            } else if let scalar = char.unicodeScalars.first,
                      scalar.properties.isIdeographic || (0x3040...0x30FF).contains(scalar.value) {
                flush(index)
                start = index
                flush(text.index(after: index))
            } else if start == nil {
                start = index
            }
        }
        flush(text.endIndex)
        return result
    }

    private static func isAbbreviation(_ word: String) -> Bool {
        if ["mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st"].contains(word) { return true }
        return word.contains(".") && word.split(separator: ".").allSatisfy {
            $0.count == 1 && $0.first?.isLetter == true
        }
    }
}
