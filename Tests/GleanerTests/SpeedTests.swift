import Foundation
import FoundationModels
import Testing
@testable import Gleaner

/// A model that "finds" one name per record: the record's text. Merge calls keep the first `keep` items.
func namingModel(contextSize: Int = 4096, charsPerToken: Double = 4, onCall: (@Sendable (ScriptedCall) throws -> Void)? = nil) -> ScriptedModel {
    ScriptedModel(contextSize: contextSize, charsPerToken: charsPerToken, structured: { call in
        try onCall?(call)
        if call.instructions.hasPrefix("You merge lists") {
            let lines = call.prompt.split(separator: "\n").filter { $0.hasPrefix("- ") }.map { String($0.dropFirst(2)) }
            let keep = Int(call.instructions.components(separatedBy: "at most ").last?.components(separatedBy: " ").first ?? "") ?? 3
            return Interests(items: Array(lines.prefix(keep)))
        }
        return Interests(items: recordTexts(in: call.prompt))
    })
}

@Suite("Speed: dedupe, new-only, chunk cap, evidence")
struct SpeedTests {
    @Test func identicalRecordsAreReadOnceAndCounted() async throws {
        let model = namingModel()
        let records = ["Liked: Climbing gym", "liked:  climbing gym", "Searched: coffee scale", "Liked: Climbing gym", "Liked: Film camera"]
        let result = try await Gleaner(model: model).extract(Interests.self, from: records, goal: "x")
        let read = model.calls.flatMap { recordTexts(in: $0.prompt) }
        #expect(read == ["Liked: Climbing gym", "Searched: coffee scale", "Liked: Film camera"])
        #expect(result.report.records == 5)
        #expect(result.report.duplicates == 2)
    }

    @Test func dedupeCanBeTurnedOff() async throws {
        let model = namingModel()
        let result = try await Gleaner(model: model).extract(Interests.self, from: ["same", "same", "same"], goal: "x", options: ExtractOptions(dedupe: false))
        #expect(model.calls.flatMap { recordTexts(in: $0.prompt) }.count == 3)
        #expect(result.report.duplicates == 0)
    }

    @Test func evidenceIsARealRecordFoundByKeyword() async throws {
        // The model answers with names only; Gleaner finds the records that mention each name.
        let model = ScriptedModel(structured: { _ in Interests(items: ["birdwatching", "film photography", "sailing"]) })
        let records = [
            "Liked: Pour-over ratio cheat sheet",
            "Searched: birding binoculars 8x32",          // "birding" and "birdwatching" share only "bird": no match
            "Liked: Pocket film camera, a love letter",
            "Searched: field guide to birds of the region",
            "Searched: 35mm film bulk loader",
        ]
        let result = try await Gleaner(model: model).extract(Interests.self, from: records, goal: "x", options: ExtractOptions(requireEvidence: false))
        #expect(result.items == ["birdwatching", "film photography", "sailing"])
        #expect(result.evidence[0] == ["Searched: field guide to birds of the region"])     // "birds" folds to "bird", a prefix of "birdwatching"
        #expect(result.sources[0] == [3])
        #expect(Set(result.evidence[1]) == ["Liked: Pocket film camera, a love letter", "Searched: 35mm film bulk loader"])
        #expect(result.evidence[2].isEmpty)                                              // no record mentions it: nothing is invented
    }

    @Test func itemsNoRecordSupportsAreDroppedAndCounted() async throws {
        let model = ScriptedModel(structured: { _ in Interests(items: ["coffee", "knitting", "birdwatching"]) })
        let records = ["Liked: Latte art practice, day 40", "Searched: bird call app", "Liked: Gym day on the cave wall"]
        let result = try await Gleaner(model: model).extract(Interests.self, from: records, goal: "x")
        #expect(result.items == ["coffee", "birdwatching"])
        #expect(result.evidence[0].isEmpty)                                    // kept by meaning (coffee ~ latte), never shown as evidence
        #expect(result.evidence[1] == ["Searched: bird call app"])               // by keyword: bird ~ birdwatching
        #expect(result.report.unsupported == 1)                                  // knitting
    }

    @Test func evidenceSourcesPointIntoTheCallersRecordsAfterDedupe() async throws {
        let model = ScriptedModel(structured: { _ in Interests(items: ["coffee"]) })
        let records = ["noise one", "noise one", "noise two", "Searched: coffee scale with timer", "Searched: coffee scale with timer"]
        let result = try await Gleaner(model: model).extract(Interests.self, from: records, goal: "x")
        #expect(result.sources == [[3]])                  // the first copy, at its position in the original array
    }

    @Test func newOnlyTellsEachChunkWhatEarlierChunksFound() async throws {
        let model = namingModel()
        _ = try await Gleaner(model: model).extract(Interests.self, from: sampleRecords(600, width: 6), goal: "x", options: ExtractOptions(newOnly: true))
        let prompts = model.calls.map(\.prompt)
        #expect(prompts.count > 2)
        #expect(prompts[0].hasPrefix("Already found: (none yet)"))
        let firstFound = recordTexts(in: prompts[0])[0]
        #expect(prompts[1].hasPrefix("Already found: ") && prompts[1].contains(firstFound.prefix(9)))
        #expect(model.maxConcurrentCalls == 1)
    }

    @Test func chunksStayUnderTheCapInABigWindow() async throws {
        let model = namingModel(contextSize: 8192)
        let result = try await Gleaner(model: model).extract(Interests.self, from: sampleRecords(400, width: 10), goal: "x")
        let recordTokens = model.calls.map { recordTexts(in: $0.prompt).reduce(0) { $0 + ($1.count + 3) / 4 + Chunker.lineOverhead } }
        #expect(recordTokens.max()! <= 2_000)
        #expect(result.items.count == 400)

        var open = Gleaner.Configuration(); open.maxChunkTokens = nil
        let wide = namingModel(contextSize: 8192)
        _ = try await Gleaner(model: wide, configuration: open).extract(Interests.self, from: sampleRecords(400, width: 10), goal: "x")
        #expect(wide.calls.count < model.calls.count)     // nil fills the window: fewer, bigger calls
    }

    @Test func mergingExtractionsLooksEvidenceUpAgain() async throws {
        let g = Gleaner(model: namingModel())
        let a = try await g.extract(Interests.self, from: ["alpha one", "beta two"], goal: "x")
        let b = try await g.extract(Interests.self, from: ["gamma three", "alpha one"], goal: "x")
        let merged = try await g.merge(Interests.self, [a, b], to: 3, goal: "x")
        #expect(merged.items == ["alpha one", "beta two", "gamma three"])
        #expect(merged.evidence == [["alpha one"], ["beta two"], ["gamma three"]])
    }

    @Test func answersAreCappedSoARunawayCannotHang() async throws {
        let log = CapLog()
        let model = ScriptedModel(structured: { _ in Interests(items: ["x"]) })
        let g = Gleaner(model: CapSpy(base: model, log: log))
        _ = try await g.extract(Interests.self, from: sampleRecords(5), goal: "x")
        let caps = log.caps.withLock { $0 }
        #expect(!caps.isEmpty && caps.allSatisfy { $0 == Gleaner.Configuration().outputReserve })
    }

    @Test func modelTimeIsReported() async throws {
        let model = namingModel()
        model.setDelay(.milliseconds(30))
        let result = try await Gleaner(model: model).extract(Interests.self, from: sampleRecords(10), goal: "x")
        #expect(result.report.modelSeconds >= 0.03)
        #expect(result.report.modelSeconds <= result.report.seconds)
    }
}

@Suite("Index speed")
struct IndexSpeedTests {
    @Test func eachDistinctNoteIsEmbeddedOnceAndAgainNeverWhenUnchanged() async {
        let embedder = CountingEmbedder(parallelism: 1)
        let index = NoteIndex(embedder: embedder)
        let texts = (0..<30).map { "Liked: post number \($0 % 10)" }       // 10 distinct, each three times
        let ids = await index.add(texts)
        #expect(ids.count == 30)
        #expect(await index.count == 10)
        #expect(embedder.calls == 10)
        await index.add(texts)                                             // unchanged: nothing to embed
        #expect(embedder.calls == 10)
        await index.add(["Liked: post number 3", "Liked: something new"])
        #expect(embedder.calls == 11)
    }

    @Test func notesAreEmbeddedInParallelAndKeepTheirOrder() async {
        let embedder = CountingEmbedder(parallelism: 4, delay: .milliseconds(5))
        let index = NoteIndex(embedder: embedder)
        let texts = (0..<40).map { "note \($0) about topic \($0)" }
        await index.add(texts)
        #expect(embedder.calls == 40)
        #expect(embedder.peak > 1)
        #expect(embedder.peak <= 4)
        // Same vectors in the same places as one at a time: every note finds itself first.
        for k in [0, 17, 39] {
            let hits = await index.search("note \(k) about topic \(k)", k: 1, mode: .semantic)
            #expect(hits.first?.text == texts[k])
        }
    }

    @Test func theSentenceEmbedderKeepsSeveralCopiesThatAgree() async throws {
        let one = try #require(SentenceEmbedder(instances: 1))
        let two = try #require(SentenceEmbedder(instances: 2))
        #expect(one.parallelism == 1 && two.parallelism == 2)
        let texts = ["Searched: bird call app", "Liked: Latte art practice, day 40", "Liked: Sunrise run above the treeline"]
        let a = await texts.asyncMap { await one.embed($0) }
        let b = await withTaskGroup(of: (Int, [Float]?).self) { g in
            for (i, t) in texts.enumerated() { g.addTask { (i, await two.embed(t)) } }
            var out = [[Float]?](repeating: nil, count: texts.count)
            for await (i, v) in g { out[i] = v }
            return out
        }
        #expect(a == b)
    }
}

extension Array {
    func asyncMap<T>(_ f: (Element) async -> T) async -> [T] {
        var out: [T] = []
        for e in self { out.append(await f(e)) }
        return out
    }
}

import Synchronization

/// Counts embeds and the most that ran at once. Vectors come from `HashingEmbedder`.
final class CountingEmbedder: TextEmbedder {
    let parallelism: Int
    let delay: Duration
    private let state = Mutex<(calls: Int, running: Int, peak: Int)>((0, 0, 0))
    private let base = HashingEmbedder()
    init(parallelism: Int, delay: Duration = .zero) { self.parallelism = parallelism; self.delay = delay }
    var name: String { base.name }
    var calls: Int { state.withLock { $0.calls } }
    var peak: Int { state.withLock { $0.peak } }
    func embed(_ text: String) async -> [Float]? {
        state.withLock { $0.calls += 1; $0.running += 1; $0.peak = max($0.peak, $0.running) }
        if delay > .zero { try? await Task.sleep(for: delay) }
        defer { state.withLock { $0.running -= 1 } }
        return await base.embed(text)
    }
}

final class CapLog: Sendable { let caps = Mutex<[Int?]>([]) }

/// Records the answer cap of every structured call, then forwards it.
struct CapSpy: SmallModel {
    let base: ScriptedModel
    let log: CapLog
    var name: String { base.name }
    var contextSize: Int { base.contextSize }
    func tokenCount(of text: String) async -> Int? { await base.tokenCount(of: text) }
    func respond<T: Generable & Sendable>(_ type: T.Type, instructions: String, prompt: String, maxResponseTokens: Int?) async throws -> T {
        log.caps.withLock { $0.append(maxResponseTokens) }
        return try await base.respond(type, instructions: instructions, prompt: prompt, maxResponseTokens: maxResponseTokens)
    }
    func respond(instructions: String, prompt: String, maxResponseTokens: Int?) async throws -> String {
        try await base.respond(instructions: instructions, prompt: prompt, maxResponseTokens: maxResponseTokens)
    }
}
