import Foundation
import FoundationModels

extension Gleaner {
    /// Pulls structured items out of a big pile of records that does not fit the window.
    ///
    /// 1. Read each identical record once (`options.dedupe`).
    /// 2. Measure the budget (window minus instructions, schema, answer room and a margin) and pack the records into
    ///    chunks that fit it, no bigger than `configuration.maxChunkTokens`.
    /// 3. Map: read each chunk with a fresh session. With `options.newOnly` every chunk is told what the earlier
    ///    chunks found and asked for new things only. On overflow or a guardrail error, halve the chunk and retry.
    /// 4. Dedupe, then tree-reduce when `options.reduceTo` is set.
    /// 5. Optionally repeat with shifted chunks (`options.passes`).
    /// 6. Look up each item's evidence in the records (`Extraction.evidence`): a keyword search, so it is always a
    ///    real record, word for word.
    public func extract<B: BatchOutput>(
        _ batch: B.Type, from records: [String], goal: String, options: ExtractOptions = ExtractOptions()
    ) async throws -> Extraction<B.Item> {
        try await requireAvailable()
        let run = RunRecorder(deadline: options.deadline, progress: options.progress)
        let newOnly = options.newOnly
        let instructions = newOnly ? Self.extractNewInstructions(goal) : Self.extractInstructions(goal)

        // Identical records teach the model nothing twice. `origin[k]` is the position in `records` of the k-th one read.
        var origin: [Int] = []
        var seenRecords = Set<String>()
        var duplicates = 0
        for (i, record) in records.enumerated() {
            let key = Self.recordKey(record)
            guard !key.isEmpty else { continue }
            if options.dedupe, !seenRecords.insert(key).inserted { duplicates += 1; continue }
            origin.append(i)
        }
        let texts = origin.map { records[$0] }
        run.update { $0.records = records.count; $0.duplicates = duplicates }

        let estimator = await estimator(sampling: texts)
        let budget = await budget(instructions: instructions, output: batch)
        // Room for the "already found" list, then the records, capped where the model still reads carefully.
        let knownTokens = newOnly || options.passes > 1 ? min(320, budget.input / 6) : 0
        var chunkTokens = budget.spending(knownTokens + 24).input
        if let cap = configuration.maxChunkTokens { chunkTokens = min(chunkTokens, max(64, cap)) }

        var pool: [B.Item] = []
        var seen = Set<String>()
        func absorb(_ items: [B.Item]) {
            for item in items {
                let key = Self.key(item.line)
                if !key.isEmpty, seen.insert(key).inserted { pool.append(item) }
            }
        }

        let passes = max(1, options.passes)
        var chunksTotal = 0
        var chunksRead = 0
        for pass in 0..<passes {
            if pass > 0, run.isExpired { break }
            // Later passes start half a chunk later, so records that sat at a chunk's edge now sit in the middle.
            var order = Array(texts.indices)
            if pass > 0, !texts.isEmpty {
                let first = Chunker.pack(texts, budget: chunkTokens, estimator: estimator, maxRecords: options.maxRecordsPerChunk).first?.texts.count ?? 1
                let shift = (first / 2) * pass % max(1, texts.count)
                order = Array(order[shift...] + order[..<shift])
            }
            var chunks = Chunker.pack(order.map { texts[$0] }, budget: chunkTokens, estimator: estimator, maxRecords: options.maxRecordsPerChunk)
            // From here on a chunk's indices are positions in the caller's `records`.
            for c in chunks.indices { chunks[c].indices = chunks[c].indices.map { origin[order[$0]] } }
            chunksTotal += chunks.count
            run.update { $0.chunksTotal = chunksTotal }

            // Keep a share of the deadline for merging.
            let reserve: TimeInterval = options.reduceTo != nil ? (run.remaining ?? 0) * 0.25 : 0
            let label = passes > 1 ? "\(options.label) (round \(pass + 1) of \(passes))" : options.label
            run.progress(.map, label, 0, chunks.count)
            var readThisPass = 0

            if newOnly {
                // One after another: each chunk sees what the ones before it found.
                for (i, chunk) in chunks.enumerated() {
                    if let left = run.remaining, left < reserve { run.update { $0.deadlineHit = true }; break }
                    let known = Self.knownLine(pool, budgetTokens: knownTokens, estimator: estimator)
                    do {
                        absorb(try await mapChunk(batch, chunk, instructions: instructions, known: known, newOnly: true, goal: goal, depth: 0, run: run))
                        readThisPass += 1
                    } catch GleanerError.deadlineReached {
                        run.update { $0.deadlineHit = true }
                        break
                    }
                    run.progress(.map, label, i + 1, chunks.count)
                }
            } else {
                let known = pass == 0 ? "" : Self.knownList(pool, budgetTokens: knownTokens, estimator: estimator)
                var done = 0
                var next = 0
                var finished: [Int: [B.Item]] = [:]
                try await withThrowingTaskGroup(of: (Int, [B.Item]?).self) { group in
                    func launch() {
                        guard next < chunks.count else { return }
                        let i = next
                        next += 1
                        let chunk = chunks[i]
                        group.addTask { [self] in
                            if let left = run.remaining, left < reserve { run.update { $0.deadlineHit = true }; return (i, nil) }
                            do {
                                return (i, try await self.mapChunk(batch, chunk, instructions: instructions, known: known, newOnly: false, goal: goal, depth: 0, run: run))
                            } catch GleanerError.deadlineReached {
                                run.update { $0.deadlineHit = true }
                                return (i, nil)
                            }
                        }
                    }
                    for _ in 0..<min(max(1, configuration.concurrency), chunks.count) { launch() }
                    for try await (i, items) in group {
                        finished[i] = items ?? []
                        done += 1
                        if items != nil { readThisPass += 1 }
                        run.progress(.map, label, done, chunks.count)
                        launch()
                    }
                }
                for i in 0..<chunks.count { absorb(finished[i] ?? []) }
            }
            chunksRead += readThisPass
        }

        // Items no record supports are dropped before merging, so they cannot crowd out real ones.
        let finder = EvidenceFinder(texts)
        var unsupported = 0
        if options.requireEvidence {
            let before = pool.count
            pool = pool.filter { finder.supports($0.line) }
            unsupported += before - pool.count
        }
        var result = pool
        if let target = options.reduceTo, pool.count > target {
            result = try await reduce(batch, pool, target: target, goal: goal, estimator: estimator, label: options.label, run: run)
        }
        if options.requireEvidence {
            // A merged item can be a new wording; it has to be supported too.
            let before = result.count
            result = result.filter { finder.supports($0.line) }
            unsupported += before - result.count
        }
        let found = result.map { finder.find($0.line, limit: 3) }
        var report = run.snapshot()
        report.chunksTotal = chunksTotal
        report.chunksRead = chunksRead
        report.unsupported = unsupported
        return Extraction(items: result, report: report, sources: found.map { $0.map { origin[$0] } },
                          evidence: found.map { $0.map { texts[$0] } })
    }

    /// Merges lists you already have (for example one list per data section) into about `target` items with the
    /// same tree reduce `extract` uses: duplicates combined, weak items dropped, order kept.
    public func merge<B: BatchOutput>(
        _ batch: B.Type, _ items: [B.Item], to target: Int, goal: String, options: ExtractOptions = ExtractOptions()
    ) async throws -> Extraction<B.Item> {
        try await requireAvailable()
        let run = RunRecorder(deadline: options.deadline, progress: options.progress)
        var seen = Set<String>()
        let unique = items.filter { seen.insert(Self.key($0.line)).inserted }
        let estimator = await estimator(sampling: unique.map(\.line))
        let merged = unique.count > target
            ? try await reduce(batch, unique, target: target, goal: goal, estimator: estimator, label: options.label, run: run)
            : unique
        return Extraction(items: merged, report: run.snapshot())
    }

    /// Merges the results of several `extract` calls (for example one per data section) and keeps evidence: every
    /// merged item is looked up again in the evidence the inputs found. `sources` stay empty, because positions from
    /// different calls point into different arrays.
    public func merge<B: BatchOutput>(
        _ batch: B.Type, _ extractions: [Extraction<B.Item>], to target: Int, goal: String, options: ExtractOptions = ExtractOptions()
    ) async throws -> Extraction<B.Item> {
        var merged = try await merge(batch, extractions.flatMap(\.items), to: target, goal: goal, options: options)
        var seen = Set<String>()
        let pool = extractions.flatMap { $0.evidence.flatMap { $0 } }.filter { seen.insert($0).inserted }
        let finder = EvidenceFinder(pool)
        if options.requireEvidence {
            // Items the inputs already kept stay; a new wording from the merge has to be supported by their evidence.
            let known = Set(extractions.flatMap { $0.items.map { Self.key($0.line) } })
            let before = merged.items.count
            merged.items = merged.items.filter { known.contains(Self.key($0.line)) || finder.supports($0.line) }
            merged.report.unsupported += before - merged.items.count
        }
        merged.evidence = merged.items.map { finder.find($0.line, limit: 3).map { pool[$0] } }
        merged.sources = merged.items.map { _ in [] }
        return merged
    }

    // MARK: Map

    func mapChunk<B: BatchOutput>(
        _ batch: B.Type, _ chunk: Chunk, instructions: String, known: String, newOnly: Bool, goal: String, depth: Int, run: RunRecorder
    ) async throws -> [B.Item] {
        let prompt: String
        if newOnly {
            prompt = "Already found: \(known.isEmpty ? "(none yet)" : known)\n\nRecords:\n\(chunk.numbered)\n\nTask: \(goal) New ones only."
        } else {
            var p = "Records:\n\(chunk.numbered)"
            if !known.isEmpty { p += "\n\nAlready found (do not repeat, look for different things):\n\(known)" }
            prompt = p + "\n\nTask: \(goal)"
        }
        var attempts = 0
        while true {
            do {
                return try await structured(batch, instructions: instructions, prompt: prompt, maxTokens: configuration.outputReserve, run: run).items
            } catch let e as ModelFailure where e == .busy && attempts < 2 {
                attempts += 1
                try await Task.sleep(for: .seconds(1))
            } catch let e as ModelFailure where e == .contextOverflow || e == .guardrail {
                return try await splitOrSkip(batch, chunk, instructions: instructions, known: known, newOnly: newOnly, goal: goal, depth: depth, run: run)
            } catch GleanerError.promptTooLarge {
                return try await splitOrSkip(batch, chunk, instructions: instructions, known: known, newOnly: newOnly, goal: goal, depth: depth, run: run)
            } catch GleanerError.deadlineReached {
                throw GleanerError.deadlineReached
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A timeout, a refusal or an unreadable answer: skip this chunk, keep the run going.
                run.update { $0.failures += 1; $0.skippedRecords += chunk.texts.count }
                return []
            }
        }
    }

    private func splitOrSkip<B: BatchOutput>(
        _ batch: B.Type, _ chunk: Chunk, instructions: String, known: String, newOnly: Bool, goal: String, depth: Int, run: RunRecorder
    ) async throws -> [B.Item] {
        guard depth < configuration.maxSplitDepth, let halves = Chunker.halves(of: chunk) else {
            run.update { $0.failures += 1; $0.skippedRecords += chunk.texts.count }
            return []
        }
        run.update { $0.splitRetries += 1 }
        var out: [B.Item] = []
        for half in halves {
            out += try await mapChunk(batch, half, instructions: instructions, known: known, newOnly: newOnly, goal: goal, depth: depth + 1, run: run)
        }
        return out
    }

    // MARK: Reduce

    /// Merges a long item list down to about `target` items: pack the lines into groups that fit, merge each group
    /// with one call, and repeat on the results until one call can take them all. Groups and results keep their order.
    func reduce<B: BatchOutput>(
        _ batch: B.Type, _ items: [B.Item], target: Int, goal: String, estimator: TokenEstimator, label: String, run: RunRecorder
    ) async throws -> [B.Item] {
        var current = items
        var level = 0
        while current.count > target, level < 5 {
            level += 1
            let lines = current.map(\.line)
            let budget = await budget(instructions: Self.reduceInstructions(goal, keep: target), output: batch)
            let groups = Chunker.pack(lines, budget: budget.input, estimator: estimator)
            let isFinal = groups.count <= 1
            var merged: [B.Item] = []
            for (g, group) in groups.enumerated() {
                run.progress(.reduce, "\(label): merging", g, groups.count)
                if run.isExpired { run.update { $0.deadlineHit = true }; merged += group.indices.map { current[$0] }; continue }
                let keep = isFinal ? target : max(3, Int((Double(group.texts.count) * 0.5).rounded(.up)))
                let prompt = "Items:\n" + group.texts.map { "- \($0)" }.joined(separator: "\n") + "\n\nMerge duplicates. Keep the best \(keep)."
                do {
                    merged += try await structured(batch, instructions: Self.reduceInstructions(goal, keep: keep), prompt: prompt,
                                                   maxTokens: configuration.outputReserve, run: run).items
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // The merge failed: keep this group's items as they were rather than losing them.
                    run.update { $0.failures += 1 }
                    merged += group.indices.map { current[$0] }
                }
            }
            var seen = Set<String>()
            let deduped = merged.filter { seen.insert(Self.key($0.line)).inserted }
            run.progress(.reduce, "\(label): merging", groups.count, groups.count)
            if isFinal { return Array(deduped.prefix(max(target, 1))) }
            // No progress (the model returned everything): stop shrinking and cut by order.
            if deduped.count >= current.count { current = Array(deduped.prefix(max(target, deduped.count * 3 / 4))); if current.count <= target { break } }
            else { current = deduped }
        }
        return Array(current.prefix(max(target, 1)))
    }

    // MARK: Prompts

    static func extractInstructions(_ goal: String) -> String {
        "You read numbered records. \(goal) Use only what the records say; copy names and details exactly. Skip anything the records do not support. If nothing fits, return an empty list."
    }

    static func extractNewInstructions(_ goal: String) -> String {
        "You read numbered records. \(goal) Name each thing once. List only things that are not in the already-found list and are not a narrower kind of one that is. Use only what the records say. If there is nothing new, return an empty list."
    }

    static func reduceInstructions(_ goal: String, keep: Int) -> String {
        "You merge lists. Goal: \(goal) Combine only items about the same thing into one item. Keep every different thing, even rare ones; drop only weak or generic items. Do not invent anything. Return at most \(keep) items."
    }

    static func knownList<I: LineRenderable>(_ items: [I], budgetTokens: Int, estimator: TokenEstimator) -> String {
        var lines: [String] = []
        var used = 0
        for item in items {
            let line = "- " + estimator.truncate(item.line, toTokens: 18)
            let cost = estimator.tokens(line) + 1
            if used + cost > budgetTokens { break }
            lines.append(line)
            used += cost
        }
        return lines.joined(separator: "\n")
    }

    /// The compact "already found" list `newOnly` puts in front of each chunk: "climbing, coffee, film photography".
    static func knownLine<I: LineRenderable>(_ items: [I], budgetTokens: Int, estimator: TokenEstimator) -> String {
        var parts: [String] = []
        var used = 0
        for item in items {
            let part = estimator.truncate(item.line, toTokens: 10)
            let cost = estimator.tokens(part) + 1
            if used + cost > budgetTokens { break }
            parts.append(part)
            used += cost
        }
        return parts.joined(separator: ", ")
    }

    /// A case, punctuation and plural insensitive key for deduping lines.
    static func key(_ line: String) -> String { Terms.of(line).joined(separator: " ") }

    /// The key two records share when they are the same record: case and spacing ignored.
    static func recordKey(_ record: String) -> String {
        record.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
