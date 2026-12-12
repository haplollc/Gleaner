import Foundation
import NaturalLanguage

/// Finds the records that mention an item, and decides whether anything in the records supports it at all.
///
/// - `find`: records that mention the item, by keyword. A record matches a word of the item when it has the same word
///   or lemma ("running" finds "run"), or when one word starts the other and both have at least four letters ("bird"
///   finds "birdwatching", "plant" finds "planter"). Rarer words count for more; among equal matches the earlier
///   record wins, so pass records newest first. What it returns is always a real record that says the word.
/// - `supports`: true when some record mentions the item, or has a word close to it in meaning by Apple's word
///   embedding (cosine distance at most 0.96: "coffee" and "latte" are 0.85, "gardening" and "repotting" 0.93,
///   "knitting" and the nearest demo word 1.01). Meaning only decides whether an item stays; it is never shown as
///   evidence, because a word embedding cannot tell a flower's bloom from a coffee bloom.
///
/// Why not let the model cite record numbers? It was tried: on Apple's model about half of the cited numbers pointed
/// at the wrong record, often the line next to the right one. A search cannot invent evidence.
struct EvidenceFinder {
    static let maxDistance = 0.96

    private let terms: [[String]]
    private let byStem: [String: [Int]]
    private let meaning: WordMeaning?
    private let vocabulary: [String]

    init(_ texts: [String], meaning: WordMeaning? = .english) {
        let raw = texts.map { Set(Terms.of($0)) }
        let lemma = Self.lemmas(of: raw.reduce(into: Set<String>()) { $0.formUnion($1) })
        let terms = raw.map { words in Array(words.union(words.compactMap { lemma[$0] })) }
        var stems: [String: [Int]] = [:]
        for (i, words) in terms.enumerated() {
            for stem in Set(words.map(Self.stem)) { stems[stem, default: []].append(i) }
        }
        self.terms = terms
        self.byStem = stems
        self.meaning = meaning
        self.vocabulary = meaning.map { m in Set(terms.flatMap { $0 }).filter(m.knows).sorted() } ?? []
    }

    static func stem(_ word: String) -> String { String(word.prefix(4)) }

    /// Lemmas for words that have a different one ("running": "run", "journaling": "journal"), from Apple's tagger.
    /// Tagged as one string, because the tagger reads a lone word worse than a run of them.
    static func lemmas(of words: Set<String>) -> [String: String] {
        guard !words.isEmpty else { return [:] }
        let text = words.sorted().joined(separator: " ")
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = text
        var out: [String: String] = [:]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lemma, options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            let word = String(text[range])
            if let l = tag?.rawValue.lowercased(), !l.isEmpty, l != word { out[word] = l }
            return true
        }
        return out
    }

    /// The words of an item, with their lemmas.
    static func words(of line: String) -> Set<String> {
        let words = Set(Terms.of(line))
        return words.union(lemmas(of: words).values)
    }

    static func matches(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard a.count >= 4, b.count >= 4 else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    /// Indices of the texts that mention `line`, best first. Empty when none does.
    func find(_ line: String, limit: Int = 3) -> [Int] {
        guard limit > 0, !terms.isEmpty else { return [] }
        var score: [Int: Double] = [:]
        let n = Double(terms.count)
        for word in Self.words(of: line) {
            guard let candidates = byStem[Self.stem(word)] else { continue }
            let hits = candidates.filter { i in terms[i].contains { Self.matches($0, word) } }
            guard !hits.isEmpty else { continue }
            let idf = log(1 + n / Double(hits.count))
            for i in hits { score[i, default: 0] += idf }
        }
        return score.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit).map(\.key)
    }

    /// True when a text mentions `line`, or has a word close to one of its words in meaning.
    func supports(_ line: String) -> Bool {
        if !find(line, limit: 1).isEmpty { return true }
        guard let meaning else { return false }
        let raw = Set(line.lowercased().split { !$0.isLetter }.map(String.init))
        for word in Self.words(of: line).union(raw) where meaning.knows(word) {
            if vocabulary.contains(where: { meaning.distance(word, $0) <= Self.maxDistance }) { return true }
        }
        return false
    }
}

/// Apple's word embedding behind a lock (`NLEmbedding` is not documented as thread safe), loaded once.
final class WordMeaning: @unchecked Sendable {
    private let embedding: NLEmbedding
    private let lock = NSLock()

    init?(language: NLLanguage) {
        guard let e = NLEmbedding.wordEmbedding(for: language) else { return nil }
        embedding = e
    }

    static let english: WordMeaning? = WordMeaning(language: .english)

    func knows(_ word: String) -> Bool { lock.withLock { embedding.contains(word) } }
    func distance(_ a: String, _ b: String) -> Double { lock.withLock { embedding.distance(between: a, and: b) } }
}
