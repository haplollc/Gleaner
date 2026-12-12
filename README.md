<h1 align="center">Gleaner</h1>

<p align="center">
  <b>Let Apple's on-device language model work through data far bigger than its context window.</b>
</p>

<p align="center">
  Gleaner is a Swift package for Apple's Foundation Models framework.
</p>

<p align="center">
  <img alt="iOS 26+ and macOS 26+" src="https://img.shields.io/badge/platforms-iOS%2026%20%7C%20macOS%2026-2F6FEB">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138">
  <img alt="No dependencies" src="https://img.shields.io/badge/dependencies-none-17A06B">
  <img alt="MIT license" src="https://img.shields.io/badge/license-MIT-lightgrey">
</p>

<img alt="Three layers: your app on top, Gleaner in the middle, Apple's on-device AI at the bottom with its context window. Small pieces of the data drop into the window, and the interests the model finds rise to the app; the rare ones are gold." src="docs/img/stack.png" width="100%">

## Add it to your app

Already calling Apple's model? Keep your `@Generable` type and change one call.

**Before.** Works until the notes outgrow the window, then throws:

```swift
import FoundationModels

@Generable struct Hobbies {
    @Guide(description: "Hobbies, one or two words each", .maximumCount(12)) var items: [String]
}

let hobbies = try await LanguageModelSession()
    .respond(to: "List this person's hobbies:\n\(notes.joined(separator: "\n"))", generating: Hobbies.self).content.items
```

**After.** Reads all of them:

```swift
import FoundationModels
import Gleaner

@Generable struct Hobbies: BatchOutput {          // add BatchOutput; the list must be called `items`
    @Guide(description: "Hobbies, one or two words each", .maximumCount(12)) var items: [String]
}

let hobbies = try await Gleaner()
    .extract(Hobbies.self, from: notes, goal: "List this person's hobbies.").items
```

`notes` is a `[String]`, one string per note. Both run on the same 2,000 invented notes (Apple M2, macOS 27.3):

```text
before   error: Content contains 23551 tokens, which exceeds the maximum allowed context size of 8192.
after    13.5 s: running, bouldering, brewing, climbing, gardening, photography, film development, coffee, birding
```

### Install

In Xcode: **File > Add Package Dependencies**, then paste `https://github.com/haplollc/Gleaner`. Or in `Package.swift`:

```swift
.package(url: "https://github.com/haplollc/Gleaner.git", from: "0.2.0")     // in dependencies
.product(name: "Gleaner", package: "Gleaner")                               // in your target's dependencies
```

It needs iOS 26 or macOS 26, Swift 6, and a device with Apple Intelligence turned on. No API key, no server and no model
to download or bundle: it uses the model Apple already ships.

### In a SwiftUI view

`Interests` is built in, so there is no type to write:

```swift
import Gleaner
import SwiftUI

struct InterestsView: View {
    let notes: [String]
    @State private var interests: [String] = []
    @State private var status = "Reading..."

    var body: some View {
        List(interests, id: \.self) { Text($0) }
            .overlay { if interests.isEmpty { Text(status) } }
            .task {
                do {
                    interests = try await Gleaner().extract(Interests.self, from: notes, goal: "List this person's interests.").items
                    if interests.isEmpty { status = "Nothing found" }
                } catch {
                    status = error.localizedDescription      // for example, Apple Intelligence is turned off
                }
            }
    }
}
```

### Ask your data a question

```swift
let index = NoteIndex()
await index.add(notes)
let answer = try await Gleaner().ask("What coffee gear does this person want?", over: index)
print(answer.text)            // The person wants a coffee scale with a timer [4, 9, 16].
```

The numbers in brackets are the notes it cites, in `answer.sources`. The model is small and its citations can be off, so
show the notes next to the answer.

### Footprint

| | |
| --- | --- |
| Added to your app | About 440 KB (one small Mac program built with and without Gleaner: release, arm64, symbols stripped) |
| Source | 16 Swift files, about 2,200 lines |
| Dependencies | None, only Apple's own frameworks |

## The problem

Apple Intelligence gives your app a free, private language model that runs on the device. Like every language model, it
can only look at a limited amount of text at once. That limit is the **context window**, and it is counted in
**tokens**, which are small pieces of text: a token is roughly 3 to 4 characters of English, so a word is usually one or
two. A **record** is one string of your data, such as a liked post, a search or a note. A **prompt** is the text you send in
one request, and a **model call** is one such request.

The window is **8,192 tokens on macOS 27.3** and **4,096 tokens on OS 26 and on earlier macOS 27 builds**. Gleaner reads
the size from the model, so you do not hard-code either number. Everything shares that window: your instructions, your
data, the description of the type you want back, and the answer. At 3 to 4 characters per token, 4,096 tokens is roughly 2,000 to 3,000 words, and 8,192 is about twice that.

Personal data does not fit. A social media export, a year of search history or a few thousand notes is tens of
thousands of tokens. If you put it all in one prompt you get an overflow error. If you cut it to fit, the model only
sees the newest slice, so anything older or rarer is invisible to it.

<img alt="One prompt: the data lies on the app layer as a row of cards; only the newest 19% (384 of 2,000 records) fits in the model's window, and the older records, including the rare ones in gold, are never read." src="docs/img/one-prompt.png" width="100%">

## What Gleaner does

Gleaner sits between your app and the model and does the bookkeeping a long run needs. In plain words:

1. **Removes repeats.** Exports are full of identical records. Each one is read once.
2. **Reads in small pieces.** It splits the data into chunks of about 2,000 tokens of records at most (an estimate; the
   whole prompt, with instructions and schema, was at most 2,000 tokens in the main run and 2,149 in the no-dedupe run),
   and reads each in a fresh session (a new conversation, so nothing from earlier reads takes space). It checks every
   prompt against the window, and if one still overflows the chunk is halved and retried. In one measurement on this
   model, smaller reads found more than one big read (see [Configuration](#gleanerconfiguration)).
3. **Checks every answer against the records.** A small model sometimes names things that are not in the data. Gleaner
   looks each answer up in your records and drops the ones no record supports. What survives carries up to three records
   that share a word with it, when there are any.
4. **Merges.** The lists from all the reads are combined into one short list.

<img alt="Gleaner's layer after its 7 reads: the 614 unique records in 7 small pieces at the back, and the names each piece produced in front. A gold check marks each name a record supports; the 4 names no record supports are struck through and dropped before the 16 names are merged into 12." src="docs/img/reads.png" width="100%">

In the demo the goal is gift ideas, so it runs in two stages. First it reads the data into a list of interests (steps 1
to 4). Then, for each interest, it searches a local index of all records (no model call) and makes one more model call
that writes up to 2 gift ideas from the few records found. So 19 calls = 7 reads + 12 gift lookups. The model reads
everything only in the first stage.

```swift
import Gleaner

let gleaner = Gleaner()                                    // Apple's on-device model
let result = try await gleaner.extract(
    Interests.self,                                        // the shape of answer you want back: a list of names
    from: records, goal: "List this person's interests.")
print(result.items, result.evidence)                       // [String], and for each one the records that show it
```

`Ideas` works the same way and returns `[Idea]` (a `title` and a `why`), also with the records that support each:

```swift
let result = try await gleaner.extract(Ideas.self, from: records, goal: "Find gift ideas this person would love.")
for (idea, quotes) in zip(result.items, result.evidence) { print(idea.title, "<-", quotes.first ?? "") }
```

## One run on invented data

<img alt="Scorecard on invented data, one run each on an Apple M2: one prompt found 4 of the 10 planted interests in 21 s; Gleaner found 8 of 10 in 38 s. Each dot is one planted interest, filled when found; the three rare ones are gold." src="docs/img/scorecard.png" width="100%">

One run of the demo on an Apple M2 Mac, macOS 27.3, 8,192-token window. The data is **invented**: a made-up person with
1,200 liked posts and 800 searches (2,000 records, 614 unique, about 32,619 tokens, about 4 windows), and ten planted
interests, three of them only in older records. The goal for both was "find gift ideas this person would love". The full
output is in [`docs/real-run.txt`](docs/real-run.txt).

Terms in the table: a **planted interest** is one of the ten interests built into the invented data. An interest is
**noticed** when an idea contains one of its keywords. An idea is **grounded** when it contains a keyword of any planted
interest.

Gleaner is slower than one prompt, about 1.8 times here (38.1 s against 21.2 s), and makes 19 model calls against 1.

| | One prompt, truncated | One prompt, repeats removed first | Gleaner |
| --- | --- | --- | --- |
| Records read | 384 of 2,000 (the newest 19%) | 351 of 614 unique | All 2,000 (614 unique read once, 7 of 7 chunks) |
| Model calls | 1 | 1 | 19 (7 reads, 12 gift lookups) |
| Ideas returned | 6 | 6 | 24 |
| Prompt tokens | 6,813 | 6,738 | 16,891 (biggest prompt 2,000) |
| Time | 21.2 s | 18.9 s | 38.1 s (model 35.0 s, index 1.7 s) |
| Planted interests noticed | 4 of 10 | 2 of 10 | 8 of 10 |
| Ideas touching a planted interest | 67% | 100% | 83% |
| Missed | birdwatching, board games, film photography, fountain pens, houseplants, sourdough baking | those six plus trail running and vinyl records | fountain pens, trail running |

On the same data, Gleaner 0.1.0 (the code on `main` before this release) took 242.5 s, 27 calls and 76,987 prompt tokens
in 12 chunks of up to 6,971 tokens, and noticed 7 of 10 (rescored with today's scorer). The current code, with its
defaults and the `Interests` output type (0.1.0 had neither), took 6.4 times less time here and noticed one more. The
0.1.0 run extracted `Topics`, so the speed-up is partly the shorter answers and not only the code.

Reproduce it (needs a Mac with Apple Intelligence; the demo exits with code 2 if the model is unavailable):

```sh
swift run -c release gleaner-demo
```

| Flag | Default | What it does |
| --- | --- | --- |
| `--posts N`, `--searches N` | 1200, 800 | Size of the invented data. |
| `--passes N` | 1 | Rounds of reading (`ExtractOptions.passes`). |
| `--deadline N` | 600 | Seconds for the whole demo. Each section gets 40% of what remains. |
| `--k N` | 14 | Notes retrieved per gift lookup. |
| `--skip-baseline` | off | Skip the one-prompt runs (A and A2). |
| `--notes` | off | Add section E, running notes over the newest 300 posts. |
| `--no-dedupe` | off | Turn repeat removal off. |
| `--new-only` | off | Tell each chunk what earlier chunks found, read one after another. |
| `--no-cap`, `--cap N` | cap 2,000 | Remove the chunk cap, or set it. |
| `--topics` | off | Use `Topics` (copied evidence) instead of `Interests` (cited records). |
| `--json PATH` | none | Write the metrics as JSON. |

The demo prints sections A (one prompt), A2 (one prompt after removing repeats), B (Gleaner), C (the same liked posts
again, from cache: 0.05 s, 0 model calls), D (three questions over a local index) and a scorecard.

**Read this fairly.**

- The data is invented and this is one run per approach. Times vary from run to run. The model always picks its most
  likely word, so the same input gave the same answers in all four saved runs (after rescoring with the current scorer;
  the scorecard lines stored in `after3` and `nodedupe` come from the older substring scorer and read 9 of 10), but the
  time did not: across four runs one prompt took 19.0 to 23.0 s and Gleaner took 35.7 to 39.5 s.
- The slowdown matters on a phone: 19 model calls are battery and heat, so run it in the background with a deadline.
- The one-prompt runs return at most 6 ideas (the limit of the `Ideas` type), because that is what one call can write.
  Gleaner returned 24 (up to 2 for each of 12 interests, from 12 separate lookups). Some of the difference in interests
  noticed comes from Gleaner getting more answers to fill, not only from reading more data.
- Repeat removal saved time here and did not change the recall count. With it off (`--no-dedupe`), Gleaner took 63.4 s,
  33 calls and 40,403 prompt tokens in 18 chunks, and also noticed 8 of 10 when rescored with today's scorer (it missed fountain pens and vinyl records; the scorecard line
  saved in that run reads 9 of 10 because it used the older scorer).
  The one-prompt run with repeats removed first (A2) read more distinct records (351 of 614) and still noticed fewer (2 of 10).
- The small model is still a weak writer. Some ideas are generic or stretch ("Finger tape for climbing" was explained as
  supporting gardening, and "Instrument case" as supporting music because lyrics were searched). Gleaner reads all of the
  records you give it unless a deadline or a failed read stops it (the report says which) and checks the names; it cannot
  make a roughly 3 billion parameter model wise. Check what
  comes back against your own data.
- The evidence check is about names. In the run, 4 names were dropped (3 from liked posts: writing, knitting, collecting;
  1 from searches: writing). Of the 12 merged interests, 9 have a quoted record; the others (gardening, music, plants) have no
  quoted record. For gardening and music no record shares a word with them. For plants there is one ("Searched: plant
  mister brass"), but merge only looks in the records the earlier reads had already quoted, and neither read quoted one
  for plants. They stayed because each read had kept them, by a close word in the records (the meaning check). A quote
  shows a record that shares a word with the interest, not that the interest is real: in this run "baking" is quoted with
  "Recipe: five ingredient pasta bake", which is one of the noise records, not the sourdough ones.
- The scorer counts an interest as noticed when one of its keywords appears in an idea as a whole word (case-insensitive,
  simple plural and -ing/-ed/-er/-y endings). An earlier version matched substrings, so "trailhead" counted as trail
  running and "records" counted as vinyl; every number here uses the corrected scorer
  ([`SampleData.swift`](Sources/GleanerDemo/SampleData.swift)). Some keywords are still loose (for example `socks`,
  `deck`, `ink`, `pen`, `lp`, `fig`, `journal`), so "noticed" and "grounded" can be generous for both approaches.
- What Gleaner still missed: fountain pens and trail running.

## API

Every call in detail. To install Gleaner, see [Add it to your app](#add-it-to-your-app). 0.2.0 is the first release with
these APIs (evidence, repeat removal, `Interests`, the chunk cap, `Gleaner.Configuration`).

### Extract

```swift
let gleaner = Gleaner()
let result = try await gleaner.extract(
    Ideas.self,                                   // a @Generable type: built in, or your own
    from: searches,                               // [String], any length, newest first
    goal: "Find gift ideas this person would love.",
    options: ExtractOptions(label: "Reading your searches", deadline: .seconds(120), reduceTo: 10,
                            progress: { print($0.label, $0.completed, "of", $0.total) })
)
result.items            // [Idea]
result.sources          // for each item, positions in `searches` of up to 3 records that show it, best first
result.evidence         // the same records, word for word
result.coverage         // 1.0 unless the deadline cut reading short
result.report           // RunReport: what the run cost
```

Samples below assume `import Gleaner` (and `import FoundationModels` where `@Generable` or `@Guide` appear).

`extract` throws `GleanerError.modelUnavailable` first if Apple Intelligence is not available.

**Built-in output types** (all `BatchOutput`):

| Type | Items | Max | Notes |
| --- | --- | --- | --- |
| `Interests` | `String` | 12 | The fastest shape: the model writes only names and Gleaner finds the evidence itself. |
| `Ideas` | `Idea` (`title`, `why`) | 6 | Things to buy or do, best first. |
| `Topics` | `Topic` (`name`, `evidence`) | 12 | One entry per interest, with one example copied from the records. |
| `Facts` | `Fact` (`statement`) | 8 | Facts the records state, most useful first. |

`reduceTo` cannot usefully exceed the `maximumCount` of the type.

### ExtractOptions

| Option | Default | Meaning |
| --- | --- | --- |
| `label` | `"Reading"` | Shown in progress updates. |
| `deadline` | `nil` | Total time allowed. Reading stops early when time runs low, the rest is merged, `report.deadlineHit` is set. |
| `passes` | `1` | Rounds of reading. Later rounds read with shifted chunk boundaries and are told what was already found. |
| `reduceTo` | `nil` | Tree-reduce the pooled items to about this many. `nil` keeps every unique item. |
| `maxRecordsPerChunk` | `nil` | Cap on records per chunk, on top of the token cap. |
| `dedupe` | `true` | Read each identical record once (case and spacing ignored). Counted in `report.duplicates`. |
| `newOnly` | `false` | Tell each chunk what earlier chunks found and ask for new things only. Chunks are read one after another. With short answers such as `Interests` it costs recall. |
| `requireEvidence` | `true` | Drop items no record supports, by keyword or by meaning. Counted in `report.unsupported`. |
| `progress` | `nil` | A `@Sendable (GleanerProgress) -> Void` with `stage`, `label`, `completed`, `total`, `elapsed`. |

### Merge sections, keeping the evidence

```swift
let likes   = try await gleaner.extract(Interests.self, from: likedPosts, goal: "List this person's interests.",
                                        options: ExtractOptions(label: "Reading your likes", reduceTo: 10))
let history = try await gleaner.extract(Interests.self, from: searches, goal: "List this person's interests.",
                                        options: ExtractOptions(label: "Reading your searches", reduceTo: 10))
let merged = try await gleaner.merge(Interests.self, [likes, history], to: 12, goal: "List this person's interests.")
merged.items; merged.evidence             // evidence comes from the records the inputs already quoted
```

Pass the `Extraction` values, not their `.items`: the `[Extraction]` overload carries evidence over by searching the
records the inputs already quoted (up to three per item). Items the inputs kept stay, even when they have no quote; a new
wording made by the merge is dropped if those quotes do not support it. The `[Item]` overload
(`merge(_, items, to:, goal:)`) returns no sources or evidence. `sources` holds an empty list for every item after a
merge, because positions from different calls do not line up.

### Gleaner.Configuration

```swift
var configuration = Gleaner.Configuration(cache: DiskCache(directory: cacheFolder))   // default: MemoryCache()
configuration.maxChunkTokens = 2_000
let gleaner = Gleaner(model: FoundationModelsAdapter(), configuration: configuration)
```

| Field | Default | Meaning |
| --- | --- | --- |
| `outputReserve` | `700` | Tokens kept free for the answer when sizing prompts. It is also the longest answer an extract read or merge call may write; a longer answer fails and that chunk is skipped. |
| `marginFraction` | `0.06` | Safety cushion as a fraction of the window (at least 48 tokens). |
| `concurrency` | `1` | Model requests in flight. The on-device model answers one at a time. |
| `callTimeout` | `.seconds(90)` | The longest one call may take. |
| `maxSplitDepth` | `6` | Times a failing chunk is halved before its records are skipped. |
| `maxChunkTokens` | `2_000` | Most record tokens one call reads, however big the window. `nil` fills whatever the window leaves. |
| `cache` | `MemoryCache()` | `nil` turns caching off. |

**Why `maxChunkTokens` is 2,000.** A bigger window is not free recall. Measured on macOS 27.3 with the 8,192-token window,
one 6,300-token chunk of records came back with 1 interest, and the same records in 2,000-token chunks came back with
24 ([RESEARCH.md](RESEARCH.md); this is one measurement from a code comment, and it is not stated whether the 24 is a
total over several chunks before merging). The chunk size is `min(what the budget allows, maxChunkTokens)`, and a
`maxChunkTokens` below 64 is treated as 64.
When `newOnly` is on or `passes` is above 1, room for the "already found" list is also kept (the smaller of 320 tokens and
one sixth of the input budget, plus 24).

### Ask questions over a pile of notes

```swift
let index = NoteIndex()                           // Apple's sentence embeddings + BM25
await index.add(notes)                            // [String]; add(_, ids:, metadata:) to tag them
let answer = try await gleaner.ask("What does she do with film cameras?", over: index)
answer.text; answer.sources                       // sources are NoteHit values in prompt order
```

`sources` is in prompt order, so `[2]` in the answer is `answer.sources[1]`. The default instructions ask for one or two
sentences, citing note numbers, and for "I do not know" when the notes do not say. `AskOptions`: `label`
(`"Looking things up"`), `deadline`, `k` (20 notes retrieved before packing), `mode` (`.hybrid()`), `answerTokens`
(300; the model gets `answerTokens + 40`), `progress`. For a `@Generable` answer there is
`ask(_:as:over:)`, which returns `(answer, sources, report)`.

### Summarize and running notes

```swift
let summary = try await gleaner.summarize(records, goal: "Summarize what this person writes about.")
summary.text; summary.levels                      // levels = rounds of summarizing it took

let notes = try await gleaner.runningNotes(records, goal: "Track how the plan changes.")
notes.text; notes.trail; notes.compactions        // final notes, the notes after every step, compactions run
```

`SummarizeOptions`: `label`, `deadline`, `targetTokens` (250, the final summary), `chunkSummaryTokens` (160, each
intermediate one), `progress`. `NotesOptions`: `label`, `deadline`, `noteTokens` (450), `progress`.

### Your own output type

```swift
import FoundationModels
import Gleaner

@Generable struct Brand: LineRenderable {
    @Guide(description: "The brand's name") var name: String
    @Guide(description: "What it sells, a few words") var sells: String
    var line: String { "\(name): \(sells)" }
}
@Generable struct Brands: BatchOutput {
    @Guide(description: "Brands the records mention", .maximumCount(8)) var items: [Brand]
}
let brands = try await gleaner.extract(Brands.self, from: records, goal: "List the brands mentioned.")
```

`line` is one line of text per item. Gleaner uses it to remove duplicates, to look up evidence and to feed items back to
the model when merging.

### Another model

Implement `SmallModel`: a `name` (used in cache keys), a `contextSize`, and the two `respond` methods (structured and
text). `availability()`, `tokenCount(of:)` and `schemaTokenCount(for:)` are optional; without token counts Gleaner
estimates. Pass it as `Gleaner(model: yourModel)`. `FoundationModelsAdapter(useCase:)` wraps Apple's model and opens a
fresh `LanguageModelSession` with greedy sampling for every call. `ScriptedModel` is a fake for tests; it records its
`calls`, reports `maxConcurrentCalls` and has `setDelay(_:)`.

### Other types

| Type | What it is |
| --- | --- |
| `Gleaner` | The engine. `extract`, `merge`, `summarize`, `runningNotes`, `ask`, `requireAvailable()`, `budget(instructions:output:)`, `textBudget(instructions:)`, `estimator(sampling:)`, `configuration`. |
| `SmallModel`, `ModelAvailability`, `ModelFailure` | The model protocol. Failures: `contextOverflow`, `guardrail`, `busy`, `refused`, `unavailable`, `other`. |
| `BatchOutput`, `LineRenderable` | What a `@Generable` list type conforms to. Built in: `Interests`, `Ideas`, `Topics`, `Facts`. |
| `NoteIndex` | The local hybrid index. `add`, `contains(id:)`, `search(_:k:mode:)`, `pack(for:tokenBudget:)`, `snapshot()` to save, `init(snapshot:)` to load. |
| `SearchMode` | `.keyword`, `.semantic`, `.hybrid(semanticWeight:)`. |
| `TextEmbedder` | `SentenceEmbedder(language:instances:)` (default, keeps 2 copies), `ContextualEmbedder` (for languages the sentence model lacks), `HashingEmbedder` (no assets; tests and the fallback when no sentence embedding exists). |
| `Chunker`, `TokenBudget`, `TokenEstimator`, `Packing` | The pure building blocks, if you want your own pipeline. |
| `RunReport` | What a run cost (below). |
| `GleanerError` | `modelUnavailable`, `promptTooLarge`, `timedOut`, `deadlineReached`. |
| `ResultCache`, `MemoryCache`, `DiskCache` | Caching. |

`RunReport` fields: `modelCalls`, `cacheHits`, `promptTokens`, `biggestPrompt`, `chunksTotal`, `chunksRead`,
`splitRetries`, `skippedRecords`, `failures`, `deadlineHit`, `seconds`, `modelSeconds` (the rest of `seconds` is
Gleaner's own work), `records`, `duplicates`, `unsupported`, and `recordsPerSecond`. `print(report)` gives a one-line
summary.

Apple's errors are mapped by name, so both the OS 26 `GenerationError` and the OS 27 `LanguageModelError` shapes work:
context overflow and guardrail errors trigger a split, rate limiting maps to `busy`, refusals to `refused`.

## How it works

<img alt="The whole pipeline in the demo: records, dedupe, chunk, read, check, merge, then look up in a local index and ask, with the safeguards around every model call." src="docs/pipeline.png" width="100%">

### 1. Every call has a token budget

The window is divided before anything is sent. Gleaner measures your instructions and the schema of the output type with
the model's own `tokenCount(for:)` (iOS and macOS 26.4 and later; an estimate before that), then:

```
input room = window - answer reserve (700) - margin max(48, 6% of window) - instructions - schema - 16
```

The 16 is a small allowance for the framing around the prompt. With an 8,192 window the margin is 491 tokens; with 4,096
it is 245. Your records are packed into what is left.

<img alt="A context window bar split into instructions, schema, your data, margin and answer room." src="docs/token-budget.png" width="100%">

Counting every record exactly costs about 45 ms each ([RESEARCH.md](RESEARCH.md)), so records are sized with an estimate
that is calibrated against the model (a sample of up to 8 records is counted exactly, and the characters-per-token ratio
is shaved by 8% so estimates lean high; the default is 3.0). Each finished prompt is then counted once. If a prompt
would not fit, or the model reports an overflow or a guardrail error, the chunk is halved and retried, up to
`maxSplitDepth` (6) levels. A record that fails alone is skipped and counted in `report.skippedRecords`, never silently
lost.

### 2. The chunk cap

The budget says how much fits. `maxChunkTokens` (2,000) says how much to read at once, because smaller reads found more
(see [Configuration](#gleanerconfiguration)). With the 8,192 window the budget is far above 2,000, so the cap is what
sets the chunk size and the rest of the window stays empty on purpose.

### 3. Map, then a tree reduce

Each chunk is read with a **fresh session**, so no history eats the window. The partial lists are pooled, with repeated
items removed as they arrive (an item's key ignores case, punctuation and plural endings). If `reduceTo` is set and the
pool is bigger, a **tree reduce** merges it: the items are grouped to fit the budget, each group is merged by one call
("merge duplicates, keep the best N"), and this repeats level by level, at most five levels, until the target is met.
Without `reduceTo`, every unique item is kept.

<img alt="Records packed into chunks, each read in a fresh session into a list of items, then merged in a tree down to one result." src="docs/map-reduce-tree.png" width="100%">

With `passes` above 1, later rounds read the data again with shifted chunk boundaries and a short "already found" list, so
they hunt for what the first round missed. With `newOnly`, every chunk gets the list of what earlier chunks found, and
the chunks run one after another.

### 4. Repeats are removed first

Two kinds of dedupe. Records: identical records (case and spacing ignored) are read once, which is why 1,200 liked posts
became 4 chunks (880 repeats) and 800 searches became 3 (506 repeats). Items: while the lists are pooled, items that
differ only in case, punctuation or plural form are one item.

### 5. The evidence check

A small model sometimes invents. After the reads, Gleaner looks up every item in your records. An item is supported when
a record shares a word with it (the same word or lemma, or one word starts with the other when both have at least four letters, so "bird" finds "birdwatching"; rarer words count for more), or,
failing that, when one of its words is close in meaning to a word in the records (Apple's English word embedding,
cosine distance at most 0.96). Unsupported items are dropped and counted in `report.unsupported`. The check runs before
the merge, and again after it, because a merged item can be a new wording.

The records that show each item (`sources` and `evidence`, up to three) always come from the keyword lookup, with no model
call, so they are real records, word for word. Meaning only decides whether an item stays; it is never used as evidence,
which is why some kept items have an empty evidence list.

### 6. Running notes, when order matters

Some questions build on what came before. `runningNotes` keeps a short block of notes with a target size. Each step sees
the notes plus one new chunk and writes the updated notes. Room for `noteTokens` is reserved in every prompt. If the notes
grow past 1.15 times `noteTokens`, one call compacts them, and if they are still over `noteTokens` they are cut hard.

<img alt="Four steps, each reading a chunk together with the notes so far and passing updated notes forward." src="docs/running-notes.png" width="100%">

### 7. Retrieval: look things up instead of reading again

For questions over a big pile, put the notes in a local index and do not re-read them. A query is ranked two ways: by
keywords (BM25, `k1` 1.2, `b` 0.75) and by meaning (cosine similarity of Apple's sentence embeddings). The two rank lists
are fused with reciprocal rank fusion (each document scores `weight / (60 + rank)`), notes that repeat an already chosen
one (Jaccard similarity of their words at least 0.85) are dropped, and notes are packed into the budget (a note that
does not fit is cut if at least 40 tokens remain). The best note goes first and the second best last, because models
read the ends of a prompt better than the middle ([Lost in the Middle](RESEARCH.md)).

<img alt="A query ranked by BM25 and by embeddings, fused with reciprocal rank fusion, near duplicates dropped, then packed into the prompt with the best notes at the edges." src="docs/retrieval-packing.png" width="100%">

`add` embeds each distinct note once: a note whose id, text and metadata are unchanged is skipped, and notes embed in
parallel up to the embedder's `parallelism`. `snapshot()` saves the index, vectors included, so a relaunch does not embed
again. Everything runs on device; nothing is sent anywhere.

### 8. Caching

Every answer is cached under the SHA-256 of the model name, the kind of call (structured or text), the output type,
`maxTokens`, the instructions and the prompt. Greedy sampling makes the same input give the same answer, so a rerun costs
almost nothing (section C of the demo: 0.05 s, 0 model calls). Options that change the instructions, such as `newOnly`,
change the key. Answers that fail to decode count as a miss, and errors are not cached. The key does not include the OS or
model version, so after a system update a `DiskCache` can return answers from the old model; clear the folder.

## What keeps a long run safe

| | |
| --- | --- |
| **Deadlines** | `deadline:` on any recipe. `extract` stops reading when time runs low, merges what it has and sets `report.deadlineHit`. `summarize` passes the remaining text through unsummarized. `runningNotes` stops and returns the notes so far. A call that would start after the deadline throws `GleanerError.deadlineReached` (for example `ask`). When `reduceTo` is set, `extract` keeps 25% of the remaining time for the reduce. Each call's timeout is capped to the time left. |
| **Cancellation** | Cancel the `Task`; in-flight work stops and the call throws `CancellationError`. Waiting callers are removed from the queue. |
| **Back-pressure** | A first-in-first-out gate with `concurrency` permits (default 1). Extra callers wait their turn instead of failing with a busy error. |
| **Busy retry** | In `extract`'s read step, a busy answer is retried up to 2 times with a 1 second pause. |
| **`callTimeout`** | One call may take at most 90 s (default), then it throws `GleanerError.timedOut`; in `extract` the whole chunk is skipped (not split) and counted in `report.failures` and `report.skippedRecords`. |
| **Split and retry** | In `extract` and `summarize`: overflow, a guardrail error, or a prompt that would not fit halves the chunk, up to `maxSplitDepth` (6). A record that still fails alone is skipped and counted. In `runningNotes` a failing chunk is skipped and the notes carry on unchanged. |
| **Caching** | Keyed as above. `MemoryCache` by default, `DiskCache(directory:)` to survive relaunches, `nil` to turn it off. `DiskCache` ignores write errors and has no expiry or size limit. |
| **Progress** | `GleanerProgress` with your label, stage (`map`, `reduce`, `notes`, `compact`, `summarize`, `retrieve`, `answer`) and counts: "Reading your searches, 3 of 9". |
| **Availability** | `requireAvailable()` throws `modelUnavailable` with a readable reason (not eligible, Apple Intelligence off, still downloading). Every recipe calls it first. |

**Tracing.** Run with the environment variable `GLEANER_TRACE=1` (exactly `1`) and every call that reaches the model
prints its prompt token count, instructions, prompt and answer to standard error. Cache hits and failed calls print
nothing.

```sh
GLEANER_TRACE=1 swift run -c release gleaner-demo 2> trace.txt
```

(The demo also writes its progress lines to standard error, so `trace.txt` mixes them with the trace.)

**Signposts.** Each call that reaches the model is an `OSSignposter` interval named `model call` (subsystem `Gleaner`,
category `Model`) with the message "N prompt tokens", so you can see every call on the timeline in Instruments. Cache hits
and refusals before the call produce none.

## Performance notes

All from the run above (M2, macOS 27.3) unless noted.

- **Speed appears to be dominated by answer length** (an inference from these timings, not measured separately). Gleaner's reads, which return short
  lists of names, took 8.3 s for 4 chunks and 5.8 s for 3. The 12 gift lookups, which write a sentence of explanation each,
  took 22.2 s, more than half of the 38.1 s. Short answers are much cheaper than prose.
- **One request at a time.** More concurrency does not speed up the on-device model. Leave `concurrency` at 1 for Apple's
  model; raise it only for a model that can use it. `newOnly` always reads sequentially.
- **Indexing 614 unique records took 1.7 s** with two embedder copies (the doc comment in
  `Embedder.swift` records 2.7 s with one copy and 1.5 s with four on an M2). Each distinct note is embedded once, and
  `snapshot()` avoids repeating it across launches.
- **Newest first, and coverage.** Records are read in the order you give them and a deadline cuts from the end, so pass
  newest first (exports usually are). Ties in the evidence lookup go to the earlier record. `result.coverage` says how much
  was read.
- **Cache hits are nearly free.** The same liked posts a second time took 0.05 s and 0 model calls. Changing the goal or the data
  changes the key.
- **Instructions and schemas cost tokens.** They are paid on every call, so keep both short. The budget measures them,
  but they still come out of the room for data.

## Limits

- The model's window, speed and knowledge are the limits. Do not ask it to know things (it is wrong about brands and
  facts); give it text and ask it to read, extract or rank.
- Items are still what the model wrote, not guaranteed quotes. By default unsupported items are dropped and each item
  carries the records that show it, but "supported" means a shared word or a close meaning, not that the model read the
  record correctly.
- `reduceTo` cannot usefully exceed the `maximumCount` of your batch type.
- A single record longer than one chunk is cut to fit, with an ellipsis, and the report does not say so.
- The merge compares items by their text with case, punctuation and plurals ignored. Two items about the same thing worded
  differently can both survive, although the reduce step asks the model to combine them.
- Token counts need iOS or macOS 26.4. Before that Gleaner estimates (3.0 characters per token by default, calibrated when
  it can) with a safety margin, and relies on split-and-retry. The per-call guard refuses a prompt that would leave fewer
  than 120 tokens of the window for the answer.
- Tested on macOS only (no simulator or iPhone was used). The code is the same on iOS, but timings will differ.
- English is the best-tested language. `SentenceEmbedder(language:)` and `ContextualEmbedder(language:)` take others. The meaning step uses Apple's English word embedding, and plural folding is English-only. For other languages the check falls back to shared words and prefixes, and the default `requireEvidence` may drop good items (from code reading; not run on other languages).
- The numbers above are from one machine and invented data.

## Research

Why it is built this way, with links: [RESEARCH.md](RESEARCH.md). The short version: Apple's own technote recommends
splitting tasks and retrieval; Chain of Agents, LLM×MapReduce, RAPTOR, ReadAgent and MemGPT show the patterns;
Lost in the Middle explains where to put things; BM25 plus embeddings fused with reciprocal rank fusion is the
dependable retrieval recipe.

## Develop

```sh
swift test                                  # 54 tests in 7 suites; the 2 live tests skip unless GLEANER_LIVE=1
GLEANER_LIVE=1 swift test --filter Live     # opt in: runs against the real on-device model
swift run -c release gleaner-demo           # the comparison above
```

The tests use a scripted model, so they do not need Apple Intelligence, except two that use Apple's sentence embedder.
They cover budgets, chunk sizes, the chunk cap, repeat removal, the evidence check and its sources, reduce order, new-only
reading, split and retry, deadlines, cancellation, back-pressure, progress, caching, summarize and running notes,
retrieval ranking and packing, snapshots, Apple error mapping, and that the index embeds each note once. The live tests and
the demo use the real model.

## License

MIT. See [LICENSE](LICENSE).
