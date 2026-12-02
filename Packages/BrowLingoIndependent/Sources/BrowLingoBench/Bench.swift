import BrowLingoCore
import Dispatch
import Foundation

private enum BenchError: Error {
    case unexpectedResult(String)
    case invalidSampleCount
}

private struct Samples: Codable {
    var values: [UInt64] = []

    struct Summary: Codable {
        let samples: Int
        let p50Microseconds: Double
        let p95Microseconds: Double
        let rawNanoseconds: [UInt64]
    }

    func summary() -> Summary {
        let sorted = values.sorted()
        func nearestRank(_ percentile: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let rank = max(1, Int(ceil(percentile * Double(sorted.count))))
            return Double(sorted[rank - 1]) / 1_000
        }
        return Summary(samples: values.count, p50Microseconds: nearestRank(0.50),
                       p95Microseconds: nearestRank(0.95), rawNanoseconds: values)
    }
}

private struct Observation {
    let result: LookupResult
    let candidateNanoseconds: UInt64
    let highlightNanoseconds: UInt64
}

private struct Fixture: Sendable {
    let language: String
    let source: SourceText
    let offset: Int
    let headword: String
    let highlight: String

    init(_ language: String, _ original: String, _ offset: Int, _ headword: String, _ highlight: String) {
        self.language = language
        self.source = SourceText(documentID: "bench", revision: 1, unitID: language,
                                 kind: .web, original: original)
        self.offset = offset
        self.headword = headword
        self.highlight = highlight
    }

    func request(_ generations: Generations) -> LookupRequest {
        LookupRequest(languages: [language], source: source, entryPoint: .tap(originalUTF16: offset),
                      generations: generations)
    }

    func verify(_ result: LookupResult) throws {
        guard let top = result.candidates.first, top.headword == headword,
              top.range.visible == highlight, !top.sense.gloss.isEmpty else {
            throw BenchError.unexpectedResult(language + " candidate")
        }
    }
}

private struct Report: Codable {
    let scope: String
    let operatingSystem: String
    let architecture: String
    let activeProcessorCount: Int
    let dictionaryCount: Int
    let dictionaryEntries: Int
    let concurrentTasks: Int
    let concurrentLookupsPerTask: Int
    let correctConcurrentLookups: Int
    let staleResultsRejected: Int
    let rapidLatestAccepted: Int
    let rapidEarlierRejected: Int
    let expectedFixtures: Int
    let dictionariesPerLocale: [String: Int]
    let timing: [String: Samples.Summary]
}

@main
struct BrowLingoBench {
    private static let fixtures = [
        Fixture("en", "She became curious.", 6, "become", "became"),
        Fixture("ja", "海を眺めていた。", 2, "眺める", "眺めていた"),
        Fixture("ko", "어제 걸었어요.", 4, "걷다", "걸었어요"),
        Fixture("zh", "玻璃杯摔碎了", 0, "玻璃杯", "玻璃杯")
    ]

    @MainActor
    static func main() async throws {
        let count: Int
        if let argument = CommandLine.arguments.dropFirst().first {
            guard let parsed = Int(argument), (3...200).contains(parsed) else {
                throw BenchError.invalidSampleCount
            }
            count = parsed
        } else {
            count = 24
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("BrowLingoCore/Rules/language-rules-v1.json")
        let rules = try LanguageRules(data: Data(contentsOf: fixture))
        let data = dictionaries()
        let base = Generations(dictionaries: 1, settings: 1)
        let changed = Generations(dictionaries: 2, settings: 1)
        let gate = LookupPresentationGate()
        var timing: [String: Samples] = [:]

        func add(_ label: String, _ value: UInt64) {
            timing[label, default: Samples()].values.append(value)
        }
        func add(_ label: String, _ observation: Observation) {
            add(label + ".candidate", observation.candidateNanoseconds)
            add(label + ".highlightVerified", observation.highlightNanoseconds)
        }

        for number in 0..<count {
            let fixture = fixtures[number % fixtures.count]
            let start = DispatchTime.now().uptimeNanoseconds
            let engine = try LookupEngine(generations: base, rules: rules, dictionaries: data)
            add("cold.indexBuild", DispatchTime.now().uptimeNanoseconds - start)
            let observation = try observe(engine, request: fixture.request(base), gate: gate)
            try fixture.verify(observation.result)
            add("cold.firstLookup", observation)
            add("cold.firstLookup." + fixture.language, observation)

            let nextStart = DispatchTime.now().uptimeNanoseconds
            let second = try LookupEngine(generations: changed, rules: rules,
                                          dictionaries: data.filter { $0.id != "fanout" })
            add("switch.indexBuild", DispatchTime.now().uptimeNanoseconds - nextStart)
            let postSwitch = try observe(second, request: fixture.request(changed), gate: gate)
            try fixture.verify(postSwitch.result)
            add("switch.firstLookup", postSwitch)
        }

        let warm = try LookupEngine(generations: base, rules: rules, dictionaries: data)
        for _ in 0..<count {
            for fixture in fixtures {
                let observation = try observe(warm, request: fixture.request(base), gate: gate)
                try fixture.verify(observation.result)
                add("warm.repeat", observation)
                add("warm.repeat." + fixture.language, observation)
            }
            let crowded = Fixture("en", "A buzz sounds.", 3, "buzz", "buzz")
            let fanout = try observe(warm, request: crowded.request(base), gate: gate)
            try crowded.verify(fanout.result)
            guard fanout.result.candidates.count == 24, fanout.result.isTruncated else {
                throw BenchError.unexpectedResult("bounded fanout")
            }
            add("warm.fanout", fanout)

            let initial = String(repeating: "海", count: 970)
            let long = Fixture("ja", initial + "眺めていた。", initial.utf16.count, "眺める", "眺めていた")
            let stress = try observe(warm, request: long.request(base), gate: gate)
            try long.verify(stress.result)
            add("stress.unspacedContext", stress)

            let overLimit = Fixture("en", String(repeating: "a", count: 40_000), 3, "", "")
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                _ = try warm.lookup(overLimit.request(base))
                throw BenchError.unexpectedResult("oversize input accepted")
            } catch LookupError.sourceTooLarge {
                add("stress.oversizeRejected", DispatchTime.now().uptimeNanoseconds - start)
            }
        }

        let parallel = try await parallelLookup(warm, generations: base)
        for time in parallel { add("parallel.lookup", time) }
        let switched = try LookupEngine(generations: changed, rules: rules,
                                        dictionaries: data.filter { $0.id != "fanout" })
        let rapid = try checkOrdering(old: warm, new: switched, gate: gate, repetitions: count)
        let crowded = Fixture("en", "A buzz sounds.", 3, "buzz", "buzz")
        guard try switched.lookup(crowded.request(changed)).candidates.count == 1 else {
            throw BenchError.unexpectedResult("disabled meaning persisted")
        }
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "other"
        #endif
        let report = Report(scope: "Desktop Swift core and UTF-16 range verification. No reader UI.",
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: architecture, activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
            dictionaryCount: data.count, dictionaryEntries: data.reduce(0) { $0 + $1.entries.count },
            concurrentTasks: 16, concurrentLookupsPerTask: 20, correctConcurrentLookups: parallel.count,
            staleResultsRejected: rapid.stale, rapidLatestAccepted: rapid.latest,
            rapidEarlierRejected: rapid.earlier, expectedFixtures: fixtures.count,
            dictionariesPerLocale: Dictionary(grouping: data, by: \.language).mapValues(\.count),
            timing: timing.mapValues { $0.summary() })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(report)
        print(String(decoding: json, as: UTF8.self))
    }

    @MainActor
    private static func observe(_ engine: LookupEngine, request: LookupRequest,
                                gate: LookupPresentationGate) throws -> Observation {
        let start = DispatchTime.now().uptimeNanoseconds
        let ticket = gate.begin(request)
        let result = try engine.lookup(request)
        let candidateTime = DispatchTime.now().uptimeNanoseconds - start
        var highlightIsCorrect = false
        let presented = gate.present(result, for: ticket) { result in
            guard let first = result.candidates.first else { return }
            let sourceUnits = Array(request.source.original.utf16)
            var restored: [UInt16] = []
            for segment in first.range.segments {
                guard segment.start >= 0, segment.end <= sourceUnits.count,
                      segment.start < segment.end else { return }
                restored.append(contentsOf: sourceUnits[segment.start..<segment.end])
            }
            highlightIsCorrect = Array(first.range.visible.utf16) == restored
        }
        let highlightTime = DispatchTime.now().uptimeNanoseconds - start
        guard presented, highlightIsCorrect else { throw BenchError.unexpectedResult("highlight") }
        return Observation(result: result, candidateNanoseconds: candidateTime,
                           highlightNanoseconds: highlightTime)
    }

    private static func parallelLookup(_ engine: LookupEngine, generations: Generations) async throws -> [UInt64] {
        try await withThrowingTaskGroup(of: [UInt64].self) { tasks in
            for task in 0..<16 {
                tasks.addTask {
                    let fixture = fixtures[task % fixtures.count]
                    let request = fixture.request(generations)
                    var times: [UInt64] = []
                    for _ in 0..<20 {
                        let start = DispatchTime.now().uptimeNanoseconds
                        let result = try engine.lookup(request)
                        times.append(DispatchTime.now().uptimeNanoseconds - start)
                        try fixture.verify(result)
                    }
                    return times
                }
            }
            var times: [UInt64] = []
            for try await batch in tasks { times.append(contentsOf: batch) }
            return times
        }
    }

    @MainActor
    private static func checkOrdering(old: LookupEngine, new: LookupEngine,
                                      gate: LookupPresentationGate, repetitions: Int)
        throws -> (stale: Int, latest: Int, earlier: Int) {
        var stale = 0
        var latest = 0
        var earlier = 0
        for index in 0..<repetitions {
            let start = fixtures[index % fixtures.count]
            let end = fixtures[(index + 1) % fixtures.count]
            let oldRequest = start.request(old.generations)
            let newRequest = end.request(new.generations)
            let oldTicket = gate.begin(oldRequest)
            let newTicket = gate.begin(newRequest)
            let current = try new.lookup(newRequest)
            let late = try old.lookup(oldRequest)
            if !gate.present(late, for: oldTicket, apply: { _ in }) { earlier += 1 }
            if gate.present(current, for: newTicket, apply: { _ in }) { latest += 1 }
            do {
                _ = try new.lookup(oldRequest)
            } catch LookupError.staleGeneration {
                stale += 1
            }
        }
        guard stale == repetitions, latest == repetitions, earlier == repetitions else {
            throw BenchError.unexpectedResult("request ordering")
        }
        return (stale, latest, earlier)
    }

    private static func dictionaries() -> [LocalDictionary] {
        let lists: [(String, String, [DictionaryEntry])] = [
            ("en", "artifact", [entry("become", .verb), entry("buzz")]),
            ("ja", "標本", [entry("眺める", .verb)]),
            ("ko", "표본", [entry("걷다", .verb)]),
            ("zh", "样本", [entry("玻璃杯"), entry("玻璃")])
        ]
        let base = lists.map { list in
            let (language, prefix, special) = list
            let entries = (0..<2_500).map { index in entry(prefix + String(index)) }
            return LocalDictionary(id: "main-" + language, title: "Synthetic " + language,
                                   language: language, entries: entries + special)
        }
        let fanout = (0..<175).map { number in
            DictionaryEntry(id: "buzz-" + String(number), headword: "buzz", partOfSpeech: .noun,
                            senses: [Sense("synthetic meaning " + String(number))])
        }
        let other = LocalDictionary(id: "fanout", title: "Synthetic fanout", language: "en",
                                     priority: 10, entries: fanout)
        return base + [other]
    }

    private static func entry(_ term: String, _ part: PartOfSpeech = .noun) -> DictionaryEntry {
        DictionaryEntry(id: term, headword: term, partOfSpeech: part,
                        senses: [Sense("synthetic entry for " + term)])
    }
}
