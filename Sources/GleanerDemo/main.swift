import FoundationModels
import Foundation
import Gleaner

setvbuf(stdout, nil, _IONBF, 0)

// gleaner-demo [--posts 1200] [--searches 800] [--passes 1] [--deadline 600] [--k 14] [--skip-baseline] [--notes]
//              [--no-dedupe] [--new-only] [--no-cap] [--cap N] [--topics] [--json metrics.json]
// The --no-* flags and --topics switch single speed-ups off, to measure what each one is worth.
func argument(_ name: String, default value: Int) -> Int {
    if let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count, let v = Int(CommandLine.arguments[i + 1]) { return v }
    return value
}
func stringArgument(_ name: String) -> String? {
    if let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count { return CommandLine.arguments[i + 1] }
    return nil
}
func flag(_ name: String) -> Bool { CommandLine.arguments.contains(name) }
func rule(_ title: String) { print("\n=== \(title) " + String(repeating: "=", count: max(3, 64 - title.count))) }
func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
func round1(_ x: Double) -> Double { (x * 10).rounded() / 10 }

let model = FoundationModelsAdapter()
let availability = await model.availability()
rule("The model")
print("availability:", availability)
print("context window:", model.contextSize, "tokens")
guard availability.isAvailable else {
    print("Apple Intelligence is not available on this machine, so there is nothing real to run. Stopping.")
    exit(2)
}

let dedupe = !flag("--no-dedupe")
let newOnly = flag("--new-only")
let useTopics = flag("--topics")
var configuration = Gleaner.Configuration()
if flag("--no-cap") { configuration.maxChunkTokens = nil }
if CommandLine.arguments.contains("--cap") { configuration.maxChunkTokens = argument("--cap", default: 2_000) }
let gleaner = Gleaner(model: model, configuration: configuration)
let settings = "dedupe \(dedupe ? "on" : "off"), new-only \(newOnly ? "on" : "off"), chunk cap \(configuration.maxChunkTokens.map(String.init) ?? "off"), output \(useTopics ? "Topics (copied evidence)" : "Interests (cited records)")"
print("settings:", settings)

let data = SampleData.make(posts: argument("--posts", default: 1200), searches: argument("--searches", default: 800))
let everything = data.all
let goal = "Find gift ideas this person would love: specific things to buy that match what they like and search for."
let instructionsForBaseline = "You read numbered records. \(goal) Use only what the records say; copy names and details exactly. Skip anything the records do not support. If nothing fits, return an empty list."

func sameRecord(_ s: String) -> String { s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
var seenRecord = Set<String>()
let uniqueRecords = everything.filter { seenRecord.insert(sameRecord($0)).inserted }

rule("The data (invented)")
let estimator = await gleaner.estimator(sampling: everything)
let totalTokens = everything.reduce(0) { $0 + estimator.tokens($1) + 4 }
print("\(data.posts.count) liked posts + \(data.searches.count) searches = \(everything.count) records (\(uniqueRecords.count) unique), about \(totalTokens) tokens")
print("that is about \(String(format: "%.1f", Double(totalTokens) / Double(model.contextSize)))x the whole context window, before any instructions or answer")
print("sample:", data.posts[0], "|", data.searches[0])
print("planted interests:", SampleData.interests.map(\.name).joined(separator: ", "))

var metrics: [String: Any] = [
    "date": ISO8601DateFormatter().string(from: Date()),
    "os": ProcessInfo.processInfo.operatingSystemVersionString,
    "contextSize": model.contextSize,
    "settings": settings,
    "data": ["records": everything.count, "unique": uniqueRecords.count, "tokens": totalTokens, "interests": SampleData.interests.count],
]

// MARK: Baselines: one prompt, truncated to fit

struct OnePrompt { var ideas: [String] = []; var seconds = 0.0; var tokens = 0; var seen = 0 }
@MainActor func onePrompt(_ records: [String], label: String) async -> OnePrompt {
    var out = OnePrompt()
    let budget = await gleaner.budget(instructions: instructionsForBaseline, output: Ideas.self)
    let first = Chunker.pack(records, budget: budget.input, estimator: estimator).first!
    let prompt = "Records:\n\(first.numbered)\n\nTask: \(goal)"
    out.seen = first.texts.count
    out.tokens = (await model.tokenCount(of: instructionsForBaseline) ?? 0) + (await model.tokenCount(of: prompt) ?? 0)
    print("fits \(out.seen) of \(records.count) \(label) (the newest \(String(format: "%.0f", 100 * Double(out.seen) / Double(records.count)))%), \(out.tokens) prompt tokens")
    let clock = ContinuousClock()
    let start = clock.now
    do {
        let ideas = try await model.respond(Ideas.self, instructions: instructionsForBaseline, prompt: prompt, maxResponseTokens: nil)
        out.ideas = ideas.items.map(\.line)
    } catch {
        print("baseline call failed: \(error)")
    }
    out.seconds = seconds(clock.now - start)
    print(String(format: "took %.1f s, 1 model call", out.seconds))
    for line in out.ideas { print("  -", line) }
    return out
}

var baseline = OnePrompt()
var baselineDeduped = OnePrompt()
if !flag("--skip-baseline") {
    rule("A. One prompt, truncated to fit")
    baseline = await onePrompt(everything, label: "records")
    rule("A2. One prompt, duplicates removed first, truncated to fit")
    baselineDeduped = await onePrompt(uniqueRecords, label: "unique records")
}

// MARK: Gleaner: sections -> interests -> merge -> retrieval -> ideas

rule("B. Gleaner: read each section, merge, then look up evidence per interest")
let deadline = Duration.seconds(argument("--deadline", default: 600))
let passes = argument("--passes", default: 1)
let k = argument("--k", default: 14)
let clock = ContinuousClock()
let started = clock.now
@Sendable func show(_ p: GleanerProgress) {
    FileHandle.standardError.write(Data("  \(p.label): \(p.completed) of \(p.total)\n".utf8))
}
var calls = 0, cached = 0, promptTokens = 0, chunksRead = 0, chunksTotal = 0, splits = 0, skipped = 0, giftFailures = 0
var modelSeconds = 0.0
@MainActor func tally(_ r: RunReport) {
    calls += r.modelCalls; cached += r.cacheHits; promptTokens += r.promptTokens
    chunksRead += r.chunksRead; chunksTotal += r.chunksTotal; splits += r.splitRetries; skipped += r.skippedRecords
    modelSeconds += r.modelSeconds
}
var phases: [(String, Double)] = []

// Round 1: one extraction per data section, each merged down to 10. Round 2: merge the sections to about 12.
let topicGoal = "List this person's interests and hobbies, one entry per different interest, rare ones too. Ignore memes, news, weather and one-off errands."
let sections: [(String, [String])] = [("Reading your liked posts", data.posts), ("Reading your searches", data.searches)]

@MainActor func gleanInterests<B: BatchOutput>(_ type: B.Type, name: (B.Item) -> String) async throws -> [(name: String, evidence: [String])] {
    var parts: [Extraction<B.Item>] = []
    for (label, records) in sections {
        let t = clock.now
        let remaining = deadline - (clock.now - started)
        let result = try await gleaner.extract(
            type, from: records, goal: topicGoal,
            options: ExtractOptions(label: label, deadline: remaining * 0.4, passes: passes, reduceTo: 10, dedupe: dedupe, newOnly: newOnly, progress: show)
        )
        phases.append((label, seconds(clock.now - t)))
        print("\(label): \(result.items.count) interests. \(result.report)")
        print("   ", result.items.map(name).joined(separator: "; "))
        for (i, item) in result.items.enumerated() { print("      \(name(item))  <- \(i < result.evidence.count ? result.evidence[i].first ?? "(no record mentions it)" : "")") }
        parts.append(result)
        tally(result.report)
    }
    let t = clock.now
    let merged = try await gleaner.merge(type, parts, to: 12, goal: topicGoal,
                                        options: ExtractOptions(label: "Merging interests", deadline: deadline - (clock.now - started), progress: show))
    phases.append(("Merging interests", seconds(clock.now - t)))
    tally(merged.report)
    return merged.items.enumerated().map { i, item in (name(item), i < merged.evidence.count ? merged.evidence[i] : []) }
}

if flag("--posts-only") {
    // Debugging aid: one section, then the items with the records they cite.
    let r = try await gleaner.extract(Interests.self, from: data.posts, goal: topicGoal,
                                      options: ExtractOptions(label: "Reading your liked posts", passes: passes, reduceTo: 10, dedupe: dedupe, newOnly: newOnly))
    print(r.report)
    for (i, item) in r.items.enumerated() { print("  - \(item)  <- \(r.evidence[i].first ?? "(no record mentions it)")") }
    print("noticed:", SampleData.covered(by: r.items).count, "of", SampleData.interests.count, SampleData.covered(by: r.items))
    exit(0)
}

let interests = useTopics
    ? try await gleanInterests(Topics.self, name: \.name)
    : try await gleanInterests(Interests.self, name: { $0 })
print("merged interests (\(interests.count)):")
for item in interests { print("  - \(item.name)" + (item.evidence.first.map { "   <- \"\($0)\"" } ?? "")) }

// Round 3: a local index of every record, then one small lookup + one small call per interest.
let t0 = clock.now
let index = NoteIndex()
await index.add(everything)
let indexSeconds = seconds(clock.now - t0)
phases.append(("Indexing records", indexSeconds))
print(String(format: "indexed %d unique records with %@ in %.1f s", await index.count, index.embedder.name, indexSeconds))
let giftInstructions = "You suggest gifts. Using only the numbered notes, suggest up to 2 specific things to buy for this interest. Each must be a product or experience, never a post title or a search."
var gleanerIdeas: [String] = []
let tGifts = clock.now
for (i, interest) in interests.enumerated() {
    guard !(deadline - (clock.now - started) < .seconds(5)) else { break }
    show(GleanerProgress(stage: .answer, label: "Finding gifts for \(interest.name)", completed: i, total: interests.count, elapsed: 0))
    do {
        let found = try await gleaner.ask("Gift ideas for someone into \(interest.name)", as: Ideas.self, over: index, instructions: giftInstructions,
                                          options: AskOptions(deadline: .seconds(60), k: k))
        tally(found.report)
        gleanerIdeas += found.answer.items.prefix(2).map(\.line)
    } catch {
        giftFailures += 1
        print("  gift lookup for \(interest.name) failed: \(error)")
    }
}
phases.append(("Finding gifts", seconds(clock.now - tGifts)))
let gleanerSeconds = seconds(clock.now - started)
print(String(format: "\ntotal %.1f s (model %.1f s, index %.1f s), %d model calls, %d prompt tokens, %d/%d chunks read, %d split retries, %d skipped records, %d failed gift lookups",
             gleanerSeconds, modelSeconds, indexSeconds, calls, promptTokens, chunksRead, chunksTotal, splits, skipped, giftFailures))
for (name, secs) in phases { print(String(format: "  %-28@ %6.1f s", name as NSString, secs)) }
for line in gleanerIdeas { print("  -", line) }

// MARK: Second run: cache

rule("C. The same liked posts again (cache)")
let again = clock.now
let cachedRun = useTopics
    ? try await gleaner.extract(Topics.self, from: data.posts, goal: topicGoal,
                                options: ExtractOptions(label: "Reading your liked posts", deadline: .seconds(60), passes: passes, reduceTo: 10, dedupe: dedupe, newOnly: newOnly)).report
    : try await gleaner.extract(Interests.self, from: data.posts, goal: topicGoal,
                                options: ExtractOptions(label: "Reading your liked posts", deadline: .seconds(60), passes: passes, reduceTo: 10, dedupe: dedupe, newOnly: newOnly)).report
let cacheSeconds = seconds(clock.now - again)
print(String(format: "liked posts again: %.2f s, %d model calls, %d answers from cache", cacheSeconds, cachedRun.modelCalls, cachedRun.cacheHits))

// MARK: Retrieval: ask over the raw records

rule("D. Ask questions over all \(everything.count) records (retrieval, no map step)")
var askSeconds: [Double] = []
for question in ["What does she do with film or cameras?", "Which birds or bird gear has she looked at?", "What should I get her for her birthday under $60?"] {
    let t = clock.now
    let answer = try await gleaner.ask(question, over: index)
    askSeconds.append(seconds(clock.now - t))
    print("\nQ: \(question)")
    print("A: \(answer.text)")
    print(String(format: "   %.1f s, prompt tokens %d, %d notes packed", askSeconds.last!, answer.report.promptTokens, answer.sources.count))
}

// MARK: Optional running notes

if flag("--notes") {
    rule("E. Running notes over the newest 300 records")
    let notes = try await gleaner.runningNotes(Array(data.posts.prefix(300)), goal: "Note this person's interests, with the specifics.",
                                               options: NotesOptions(label: "Reading", deadline: .seconds(120), progress: show))
    print(notes.text)
    print(notes.report, "compactions:", notes.compactions)
}

// MARK: Score

rule("Scorecard (what each approach noticed, out of \(SampleData.interests.count) planted interests)")
func row(_ name: String, _ ideas: [String], _ secs: Double, _ calls: Int, _ tokens: Int, _ seen: String) -> [String: Any] {
    let covered = SampleData.covered(by: ideas)
    print("\(name)")
    print(String(format: "  interests noticed: %d/%d   grounded ideas: %.0f%%   ideas: %d   %.1f s   %d calls   %d prompt tokens   records read: %@",
                 covered.count, SampleData.interests.count, 100 * SampleData.grounded(ideas), ideas.count, secs, calls, tokens, seen))
    let missed = Set(SampleData.interests.map(\.name)).subtracting(covered).sorted()
    print("  missed: \(missed.isEmpty ? "none" : missed.joined(separator: ", "))")
    return ["noticed": covered.count, "missed": missed, "grounded": round1(100 * SampleData.grounded(ideas)), "ideas": ideas,
            "seconds": round1(secs), "calls": calls, "promptTokens": tokens, "read": seen]
}
if !baseline.ideas.isEmpty {
    var a = row("A. One prompt, truncated", baseline.ideas, baseline.seconds, 1, baseline.tokens, "\(baseline.seen)/\(everything.count)")
    a["recordsRead"] = baseline.seen
    metrics["onePrompt"] = a
}
if !baselineDeduped.ideas.isEmpty {
    var a2 = row("A2. One prompt, duplicates removed", baselineDeduped.ideas, baselineDeduped.seconds, 1, baselineDeduped.tokens,
                 "\(baselineDeduped.seen) of \(uniqueRecords.count) unique")
    a2["recordsRead"] = baselineDeduped.seen
    metrics["onePromptDeduped"] = a2
}
var b = row("B. Gleaner", gleanerIdeas, gleanerSeconds, calls, promptTokens, "\(everything.count)/\(everything.count) (\(chunksRead)/\(chunksTotal) chunks)")
b["modelSeconds"] = round1(modelSeconds)
b["phases"] = phases.map { ["name": $0.0, "seconds": round1($0.1)] }
b["chunks"] = chunksTotal
b["chunksRead"] = chunksRead
b["giftFailures"] = giftFailures
b["interests"] = interests.map { ["name": $0.name, "evidence": $0.evidence.first ?? ""] }
metrics["gleaner"] = b
metrics["cacheSeconds"] = (cacheSeconds * 100).rounded() / 100
metrics["askSeconds"] = askSeconds.map(round1)

if let path = stringArgument("--json") {
    let json = try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
    try json.write(to: URL(fileURLWithPath: path))
    print("\nmetrics written to \(path)")
}
