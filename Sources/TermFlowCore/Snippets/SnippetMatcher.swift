import Foundation

public struct MatchRange: Codable, Hashable, Sendable {
    public var start: Int
    public var length: Int

    public init(start: Int, length: Int) {
        self.start = start
        self.length = length
    }
}

public struct SnippetMatch: Identifiable, Hashable, Sendable {
    public var id: UUID { snippet.id }
    public var snippet: Snippet
    public var score: Double
    public var commandMatchRanges: [MatchRange]
    public var labelMatchRanges: [MatchRange]

    public init(
        snippet: Snippet,
        score: Double,
        commandMatchRanges: [MatchRange],
        labelMatchRanges: [MatchRange]
    ) {
        self.snippet = snippet
        self.score = score
        self.commandMatchRanges = commandMatchRanges
        self.labelMatchRanges = labelMatchRanges
    }
}

public struct SnippetVariable: Hashable, Sendable {
    public var name: String
    public var defaultValue: String?

    public init(name: String, defaultValue: String? = nil) {
        self.name = name
        self.defaultValue = defaultValue
    }
}

public final class SnippetMatcher: Sendable {
    public init() {}

    public func match(
        query: String,
        in snippets: [Snippet],
        limit: Int = 8,
        allowFuzzySubsequence: Bool = true
    ) -> [SnippetMatch] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !snippets.isEmpty else { return [] }

        let nowTime = Date().timeIntervalSinceReferenceDate
        if let qBytes = makeLowercasedASCIIBytes(trimmed) {
            return matchASCII(
                qBytes: qBytes,
                in: snippets,
                limit: limit,
                nowTime: nowTime,
                allowFuzzySubsequence: allowFuzzySubsequence
            )
        } else {
            let queryScalars = trimmed.unicodeScalars.map { lowercasedScalar($0) }
            return matchUnicode(
                queryScalars: queryScalars,
                in: snippets,
                limit: limit,
                nowTime: nowTime,
                allowFuzzySubsequence: allowFuzzySubsequence
            )
        }
    }

    public static func extractVariables(from command: String) -> [SnippetVariable] {
        var variables: [SnippetVariable] = []
        var seenIndex: [String: Int] = [:]

        var index = command.startIndex
        while index < command.endIndex {
            guard let openRange = command.range(of: "{{", range: index..<command.endIndex) else {
                break
            }
            guard let closeRange = command.range(of: "}}", range: openRange.upperBound..<command.endIndex) else {
                break
            }

            let inner = String(command[openRange.upperBound..<closeRange.lowerBound])
            if let parsed = parseVariableToken(inner) {
                if let existingIdx = seenIndex[parsed.name] {
                    if variables[existingIdx].defaultValue == nil, let def = parsed.defaultValue {
                        variables[existingIdx].defaultValue = def
                    }
                } else {
                    seenIndex[parsed.name] = variables.count
                    variables.append(parsed)
                }
            }

            index = closeRange.upperBound
        }

        return variables
    }

    public static func expandVariables(in command: String, values: [String: String]) -> String {
        let defaultsByName: [String: String] = Dictionary(
            extractVariables(from: command).compactMap { variable in
                variable.defaultValue.map { (variable.name, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        var output = ""
        output.reserveCapacity(command.count)

        var index = command.startIndex
        while index < command.endIndex {
            guard let openRange = command.range(of: "{{", range: index..<command.endIndex) else {
                output.append(contentsOf: command[index..<command.endIndex])
                break
            }
            guard let closeRange = command.range(of: "}}", range: openRange.upperBound..<command.endIndex) else {
                output.append(contentsOf: command[index..<command.endIndex])
                break
            }

            output.append(contentsOf: command[index..<openRange.lowerBound])
            let inner = String(command[openRange.upperBound..<closeRange.lowerBound])

            if let parsed = parseVariableToken(inner) {
                if let provided = values[parsed.name] {
                    output.append(provided)
                } else if let def = defaultsByName[parsed.name] ?? parsed.defaultValue {
                    output.append(def)
                } else {
                    output.append(contentsOf: command[openRange.lowerBound..<closeRange.upperBound])
                }
            } else {
                output.append(contentsOf: command[openRange.lowerBound..<closeRange.upperBound])
            }

            index = closeRange.upperBound
        }

        return output
    }

    // MARK: - ASCII Fast Path

    private struct ScoredCandidate {
        let index: Int
        let score: Double
        let cmdMatched: Bool
        let labelMatched: Bool
    }

    private func matchASCII(
        qBytes: [UInt8],
        in snippets: [Snippet],
        limit: Int,
        nowTime: TimeInterval,
        allowFuzzySubsequence: Bool
    ) -> [SnippetMatch] {
        let qCount = qBytes.count
        var topK = TopKHeap(limit: limit)

        qBytes.withUnsafeBufferPointer { qBuf in
            guard let qBase = qBuf.baseAddress else { return }

            for idx in 0..<snippets.count {
                let snippet = snippets[idx]
                let cmdScore = fastScoreASCII(
                    qBase: qBase,
                    qCount: qCount,
                    target: snippet.command,
                    allowFuzzySubsequence: allowFuzzySubsequence
                )
                let labelScore = fastScoreASCII(
                    qBase: qBase,
                    qCount: qCount,
                    target: snippet.label,
                    allowFuzzySubsequence: allowFuzzySubsequence
                )

                if cmdScore < 0 && labelScore < 0 { continue }

                let baseScore: Double
                if cmdScore >= 0 && labelScore >= 0 {
                    baseScore = cmdScore + labelScore * 0.22 + 10.0
                } else if cmdScore >= 0 {
                    baseScore = cmdScore
                } else {
                    baseScore = labelScore * 0.72
                }

                let totalScore = baseScore + usageAndRecencyBoost(for: snippet, nowTime: nowTime)
                let candidate = ScoredCandidate(
                    index: idx,
                    score: totalScore,
                    cmdMatched: cmdScore >= 0,
                    labelMatched: labelScore >= 0
                )
                topK.insert(candidate, snippets: snippets)
            }
        }

        let ordered = topK.sortedDescending(snippets: snippets)
        guard !ordered.isEmpty else { return [] }

        var results: [SnippetMatch] = []
        results.reserveCapacity(ordered.count)

        qBytes.withUnsafeBufferPointer { qBuf in
            guard let qBase = qBuf.baseAddress else { return }
            for c in ordered {
                let snippet = snippets[c.index]
                let cmdRanges = c.cmdMatched ? extractASCIIMatchRanges(qBase: qBase, qCount: qCount, target: snippet.command) : []
                let labelRanges = c.labelMatched ? extractASCIIMatchRanges(qBase: qBase, qCount: qCount, target: snippet.label) : []
                results.append(
                    SnippetMatch(
                        snippet: snippet,
                        score: c.score,
                        commandMatchRanges: cmdRanges,
                        labelMatchRanges: labelRanges
                    )
                )
            }
        }

        return results
    }

    private struct TopKHeap {
        let limit: Int
        private var heap: [ScoredCandidate] = []

        init(limit: Int) {
            self.limit = limit
            self.heap.reserveCapacity(min(limit, 64))
        }

        mutating func insert(_ candidate: ScoredCandidate, snippets: [Snippet]) {
            if heap.count < limit {
                heap.append(candidate)
                siftUp(from: heap.count - 1, snippets: snippets)
            } else if limit > 0 {
                // heap[0] is the worst candidate currently in the Top-K.
                if isBetter(candidate, than: heap[0], snippets: snippets) {
                    heap[0] = candidate
                    siftDown(from: 0, snippets: snippets)
                }
            }
        }

        func sortedDescending(snippets: [Snippet]) -> [ScoredCandidate] {
            heap.sorted { isBetter($0, than: $1, snippets: snippets) }
        }

        private func isBetter(_ lhs: ScoredCandidate, than rhs: ScoredCandidate, snippets: [Snippet]) -> Bool {
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            let ls = snippets[lhs.index]
            let rs = snippets[rhs.index]
            if ls.usageCount != rs.usageCount {
                return ls.usageCount > rs.usageCount
            }
            if ls.command.utf8.count != rs.command.utf8.count {
                return ls.command.utf8.count < rs.command.utf8.count
            }
            return ls.label < rs.label
        }

        private mutating func siftUp(from index: Int, snippets: [Snippet]) {
            var child = index
            while child > 0 {
                let parent = (child - 1) >> 1
                // Min-heap: parent must be WORSE than child (i.e., child isBetter than parent).
                if isBetter(heap[parent], than: heap[child], snippets: snippets) {
                    heap.swapAt(parent, child)
                    child = parent
                } else {
                    break
                }
            }
        }

        private mutating func siftDown(from index: Int, snippets: [Snippet]) {
            var parent = index
            let count = heap.count
            while true {
                let left = (parent << 1) + 1
                if left >= count { break }
                let right = left + 1
                var worst = left
                if right < count && isBetter(heap[worst], than: heap[right], snippets: snippets) {
                    worst = right
                }
                if isBetter(heap[parent], than: heap[worst], snippets: snippets) {
                    heap.swapAt(parent, worst)
                    parent = worst
                } else {
                    break
                }
            }
        }
    }

    /// Zero-allocation fast score returning `< 0` when no subsequence match exists.
    private func fastScoreASCII(
        qBase: UnsafePointer<UInt8>,
        qCount: Int,
        target: String,
        allowFuzzySubsequence: Bool
    ) -> Double {
        if target.isEmpty { return -1.0 }
        let utf8View = target.utf8
        if let score = utf8View.withContiguousStorageIfAvailable({ buf -> Double in
            guard let base = buf.baseAddress else { return -1.0 }
            return fastScoreASCIIPtr(
                qBase: qBase,
                qCount: qCount,
                base: base,
                bCount: buf.count,
                allowFuzzySubsequence: allowFuzzySubsequence
            )
        }) {
            return score
        }
        let copied = Array(utf8View)
        return copied.withUnsafeBufferPointer { buf -> Double in
            guard let base = buf.baseAddress else { return -1.0 }
            return fastScoreASCIIPtr(
                qBase: qBase,
                qCount: qCount,
                base: base,
                bCount: buf.count,
                allowFuzzySubsequence: allowFuzzySubsequence
            )
        }
    }

    private func fastScoreASCIIPtr(
        qBase: UnsafePointer<UInt8>,
        qCount: Int,
        base: UnsafePointer<UInt8>,
        bCount: Int,
        allowFuzzySubsequence: Bool
    ) -> Double {
        if bCount < qCount { return -1.0 }

        // Step 1: Tight raw-pointer subsequence pre-filter (UTF-8 multi-byte bytes are >= 0x80 so never collide with ASCII)
        let firstQ = qBase[0]
        var targetByte = firstQ
        var qi = 0
        var i = 0
        var firstHit = -1
        while i < bCount {
            let b = base[i]
            let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
            if lb == targetByte {
                if qi == 0 { firstHit = i }
                qi &+= 1
                if qi == qCount { break }
                targetByte = qBase[qi]
            }
            i &+= 1
        }
        if qi < qCount {
            return -1.0
        }

        // Step 2: Check for best contiguous match starting from firstHit
        var bestContigScore = -1.0
        var scan = firstHit
        let maxStart = bCount &- qCount
        while scan <= maxStart {
            let b = base[scan]
            let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
            if lb == firstQ {
                var k = 1
                while k < qCount {
                    let nb = base[scan &+ k]
                    let nlb = (nb >= 65 && nb <= 90) ? (nb &+ 32) : nb
                    if nlb != qBase[k] { break }
                    k &+= 1
                }
                if k == qCount {
                    let candidateScore: Double
                    if scan == 0 {
                        candidateScore = 150.0
                    } else if isASCIIBoundaryPtr(at: scan, base: base) {
                        candidateScore = 125.0 - min(Double(scan) * 0.12, 10.0)
                    } else {
                        candidateScore = 100.0 - min(Double(scan) * 0.15, 10.0)
                    }
                    if candidateScore > bestContigScore {
                        bestContigScore = candidateScore
                        if scan == 0 { break }
                    }
                }
            }
            scan &+= 1
        }

        let coverage = (Double(qCount) / Double(bCount)) * 12.0
        if bestContigScore >= 0 {
            return bestContigScore + coverage
        }
        if !allowFuzzySubsequence {
            return -1.0
        }

        // Step 3: Fuzzy / acronym score (strictly capped below contiguous substring tier)
        var score = 38.0
        var prevHit = -2
        var boundaryHits = 0
        var qIdx = 0
        var p = firstHit
        while p < bCount && qIdx < qCount {
            let b = base[p]
            let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
            if lb == qBase[qIdx] {
                let isConsec = (p == prevHit &+ 1)
                let isBound = isASCIIBoundaryPtr(at: p, base: base)
                if isConsec { score += 6.5 }
                if isBound {
                    score += 7.0
                    boundaryHits &+= 1
                }
                if prevHit >= 0 && !isConsec {
                    let gap = p &- prevHit &- 1
                    score -= min(Double(gap) * 0.5, 5.0)
                }
                prevHit = p
                qIdx &+= 1
            }
            p &+= 1
        }

        if boundaryHits == qCount && qCount >= 2 {
            score += 8.0
        }
        return min(88.0, max(1.0, score + coverage))
    }

    private func extractASCIIMatchRanges(qBase: UnsafePointer<UInt8>, qCount: Int, target: String) -> [MatchRange] {
        let utf8View = target.utf8
        if let ranges = utf8View.withContiguousStorageIfAvailable({ buf -> [MatchRange] in
            guard let base = buf.baseAddress else { return [] }
            return extractASCIIMatchRangesPtr(qBase: qBase, qCount: qCount, base: base, bCount: buf.count)
        }) {
            return ranges
        }
        let copied = Array(utf8View)
        return copied.withUnsafeBufferPointer { buf -> [MatchRange] in
            guard let base = buf.baseAddress else { return [] }
            return extractASCIIMatchRangesPtr(qBase: qBase, qCount: qCount, base: base, bCount: buf.count)
        }
    }

    private func extractASCIIMatchRangesPtr(
        qBase: UnsafePointer<UInt8>,
        qCount: Int,
        base: UnsafePointer<UInt8>,
        bCount: Int
    ) -> [MatchRange] {
        let firstQ = qBase[0]
        var bestContigScore = -1.0
        var bestContigUTF16Start = -1

        var utf16Pos = 0
        var scan = 0
        while scan < bCount {
            let b = base[scan]
            if b < 0x80 {
                let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
                if lb == firstQ && scan &+ qCount <= bCount {
                    var k = 1
                    while k < qCount {
                        let nb = base[scan &+ k]
                        if nb >= 0x80 { break }
                        let nlb = (nb >= 65 && nb <= 90) ? (nb &+ 32) : nb
                        if nlb != qBase[k] { break }
                        k &+= 1
                    }
                    if k == qCount {
                        let candidateScore: Double
                        if utf16Pos == 0 {
                            candidateScore = 150.0
                        } else if isASCIIBoundaryPtr(at: scan, base: base) {
                            candidateScore = 125.0 - min(Double(utf16Pos) * 0.12, 10.0)
                        } else {
                            candidateScore = 100.0 - min(Double(utf16Pos) * 0.15, 10.0)
                        }
                        if candidateScore > bestContigScore {
                            bestContigScore = candidateScore
                            bestContigUTF16Start = utf16Pos
                        }
                    }
                }
                utf16Pos &+= 1
                scan &+= 1
            } else if (b & 0xE0) == 0xC0 {
                utf16Pos &+= 1
                scan &+= 2
            } else if (b & 0xF0) == 0xE0 {
                utf16Pos &+= 1
                scan &+= 3
            } else {
                utf16Pos &+= 2
                scan &+= 4
            }
        }

        if bestContigUTF16Start >= 0 {
            return [MatchRange(start: bestContigUTF16Start, length: qCount)]
        }

        // Fuzzy subsequence UTF-16 positions (preferring boundary hits)
        var positions: [Int] = []
        positions.reserveCapacity(qCount)
        var qIdx = 0
        var prevMatchUTF16 = -2
        utf16Pos = 0
        var p = 0

        while p < bCount && qIdx < qCount {
            let b = base[p]
            if b < 0x80 {
                let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
                if lb == qBase[qIdx] {
                    let isConsec = (utf16Pos == prevMatchUTF16 &+ 1)
                    let isBound = isASCIIBoundaryPtr(at: p, base: base)
                    var take = true
                    if !isConsec && !isBound {
                        if hasLaterBoundaryASCII(qBase: qBase, qCount: qCount, fromQ: qIdx, base: base, bCount: bCount, startByte: p &+ 1) {
                            take = false
                        }
                    }
                    if take {
                        positions.append(utf16Pos)
                        prevMatchUTF16 = utf16Pos
                        qIdx &+= 1
                    }
                }
                utf16Pos &+= 1
                p &+= 1
            } else if (b & 0xE0) == 0xC0 {
                utf16Pos &+= 1
                p &+= 2
            } else if (b & 0xF0) == 0xE0 {
                utf16Pos &+= 1
                p &+= 3
            } else {
                utf16Pos &+= 2
                p &+= 4
            }
        }

        return mergeUTF16Positions(positions)
    }

    private func hasLaterBoundaryASCII(
        qBase: UnsafePointer<UInt8>,
        qCount: Int,
        fromQ qIdx: Int,
        base: UnsafePointer<UInt8>,
        bCount: Int,
        startByte: Int
    ) -> Bool {
        let targetByte = qBase[qIdx]
        var i = startByte
        var candidatePos = -1
        while i < bCount {
            let b = base[i]
            if b < 0x80 {
                let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
                if lb == targetByte && isASCIIBoundaryPtr(at: i, base: base) {
                    candidatePos = i
                    break
                }
                i &+= 1
            } else if (b & 0xE0) == 0xC0 {
                i &+= 2
            } else if (b & 0xF0) == 0xE0 {
                i &+= 3
            } else {
                i &+= 4
            }
        }
        guard candidatePos >= 0 else { return false }

        var checkQ = qIdx &+ 1
        var j = candidatePos &+ 1
        while j < bCount && checkQ < qCount {
            let b = base[j]
            let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
            if lb == qBase[checkQ] {
                checkQ &+= 1
            }
            j &+= 1
        }
        return checkQ == qCount
    }

    private func isASCIIBoundarySeparator(_ b: UInt8) -> Bool {
        switch b {
        case 32, 9, 47, 46, 45, 95, 58, 126, 61, 40, 91, 123, 34, 39:
            return true
        default:
            return false
        }
    }

    private func isASCIIBoundaryPtr(at byteIndex: Int, base: UnsafePointer<UInt8>) -> Bool {
        if byteIndex == 0 { return true }
        let prev = base[byteIndex &- 1]
        if isASCIIBoundarySeparator(prev) { return true }
        let curr = base[byteIndex]
        return prev >= 97 && prev <= 122 && curr >= 65 && curr <= 90
    }

    private func mergeUTF16Positions(_ positions: [Int]) -> [MatchRange] {
        guard !positions.isEmpty else { return [] }
        var ranges: [MatchRange] = []
        ranges.reserveCapacity(positions.count)
        var start = positions[0]
        var length = 1
        for idx in 1..<positions.count {
            let pos = positions[idx]
            if pos == start + length {
                length += 1
            } else {
                ranges.append(MatchRange(start: start, length: length))
                start = pos
                length = 1
            }
        }
        ranges.append(MatchRange(start: start, length: length))
        return ranges
    }

    // MARK: - Unicode Path (CJK / Emoji / Non-ASCII Queries)

    private struct UTF8QueryToken {
        let isASCII: Bool
        let b0: UInt8
        let b1: UInt8
        let b2: UInt8
        let b3: UInt8
        let length: Int
    }

    private func buildFastUTF8Tokens(from queryScalars: [Unicode.Scalar]) -> [UTF8QueryToken]? {
        var tokens: [UTF8QueryToken] = []
        tokens.reserveCapacity(queryScalars.count)
        for s in queryScalars {
            if s.value < 128 {
                let b = UInt8(s.value)
                let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
                tokens.append(UTF8QueryToken(isASCII: true, b0: lb, b1: 0, b2: 0, b3: 0, length: 1))
            } else if isCaselessNonASCIIScalar(s) {
                var bytes: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
                var len = 0
                for b in s.utf8 {
                    switch len {
                    case 0: bytes.0 = b
                    case 1: bytes.1 = b
                    case 2: bytes.2 = b
                    default: bytes.3 = b
                    }
                    len += 1
                }
                tokens.append(UTF8QueryToken(isASCII: false, b0: bytes.0, b1: bytes.1, b2: bytes.2, b3: bytes.3, length: len))
            } else {
                // Query contains cased non-ASCII scalar (e.g., Greek/Cyrillic/accented Latin); use scalar pre-filter.
                return nil
            }
        }
        return tokens
    }

    private func matchesUTF8TokensSubsequence(_ tokens: [UTF8QueryToken], in target: String) -> Bool {
        if target.isEmpty { return false }
        let tCount = tokens.count
        func check(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
            guard let base = buf.baseAddress else { return false }
            let bCount = buf.count
            var ti = 0
            var i = 0
            while ti < tCount {
                let tok = tokens[ti]
                if tok.isASCII {
                    let targetByte = tok.b0
                    var found = false
                    while i < bCount {
                        let b = base[i]
                        let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
                        i &+= 1
                        if lb == targetByte {
                            found = true
                            break
                        }
                    }
                    if !found { return false }
                } else {
                    let len = tok.length
                    let b0 = tok.b0
                    let limitIdx = bCount &- len
                    var found = false
                    while i <= limitIdx {
                        if base[i] == b0 {
                            if len == 2 {
                                if base[i &+ 1] == tok.b1 {
                                    i &+= 2
                                    found = true
                                    break
                                }
                            } else if len == 3 {
                                if base[i &+ 1] == tok.b1 && base[i &+ 2] == tok.b2 {
                                    i &+= 3
                                    found = true
                                    break
                                }
                            } else if len == 4 {
                                if base[i &+ 1] == tok.b1 && base[i &+ 2] == tok.b2 && base[i &+ 3] == tok.b3 {
                                    i &+= 4
                                    found = true
                                    break
                                }
                            }
                        }
                        i &+= 1
                    }
                    if !found { return false }
                }
                ti &+= 1
            }
            return true
        }

        if let matched = target.utf8.withContiguousStorageIfAvailable(check) {
            return matched
        }
        return Array(target.utf8).withUnsafeBufferPointer(check)
    }

    private func matchesScalarSubsequence(_ queryScalars: [Unicode.Scalar], in target: String) -> Bool {
        guard !target.isEmpty else { return false }
        let qCount = queryScalars.count
        var qi = 0
        var targetScalar = queryScalars[0]
        for scalar in target.unicodeScalars {
            if lowercasedScalar(scalar) == targetScalar {
                qi &+= 1
                if qi == qCount { return true }
                targetScalar = queryScalars[qi]
            }
        }
        return false
    }

    private func matchUnicode(
        queryScalars: [Unicode.Scalar],
        in snippets: [Snippet],
        limit: Int,
        nowTime: TimeInterval,
        allowFuzzySubsequence: Bool
    ) -> [SnippetMatch] {
        var topK = TopKHeap(limit: limit)
        let fastTokens = buildFastUTF8Tokens(from: queryScalars)

        for idx in 0..<snippets.count {
            let snippet = snippets[idx]

            let cmdPrePass: Bool
            let labelPrePass: Bool
            if let tokens = fastTokens {
                cmdPrePass = matchesUTF8TokensSubsequence(tokens, in: snippet.command)
                labelPrePass = matchesUTF8TokensSubsequence(tokens, in: snippet.label)
            } else {
                cmdPrePass = matchesScalarSubsequence(queryScalars, in: snippet.command)
                labelPrePass = matchesScalarSubsequence(queryScalars, in: snippet.label)
            }

            if !cmdPrePass && !labelPrePass { continue }

            let cmdScore = cmdPrePass
                ? fastScoreUnicode(query: queryScalars, in: snippet.command, allowFuzzySubsequence: allowFuzzySubsequence)
                : -1.0
            let labelScore = labelPrePass
                ? fastScoreUnicode(query: queryScalars, in: snippet.label, allowFuzzySubsequence: allowFuzzySubsequence)
                : -1.0

            if cmdScore < 0 && labelScore < 0 { continue }

            let baseScore: Double
            if cmdScore >= 0 && labelScore >= 0 {
                baseScore = cmdScore + labelScore * 0.22 + 10.0
            } else if cmdScore >= 0 {
                baseScore = cmdScore
            } else {
                baseScore = labelScore * 0.72
            }

            let totalScore = baseScore + usageAndRecencyBoost(for: snippet, nowTime: nowTime)
            let candidate = ScoredCandidate(
                index: idx,
                score: totalScore,
                cmdMatched: cmdScore >= 0,
                labelMatched: labelScore >= 0
            )
            topK.insert(candidate, snippets: snippets)
        }

        let ordered = topK.sortedDescending(snippets: snippets)
        guard !ordered.isEmpty else { return [] }

        var results: [SnippetMatch] = []
        results.reserveCapacity(ordered.count)

        for c in ordered {
            let snippet = snippets[c.index]
            let cmdRanges = c.cmdMatched
                ? (scoreUnicode(query: queryScalars, in: snippet.command, allowFuzzySubsequence: allowFuzzySubsequence)?.ranges ?? [])
                : []
            let labelRanges = c.labelMatched
                ? (scoreUnicode(query: queryScalars, in: snippet.label, allowFuzzySubsequence: allowFuzzySubsequence)?.ranges ?? [])
                : []
            results.append(
                SnippetMatch(
                    snippet: snippet,
                    score: c.score,
                    commandMatchRanges: cmdRanges,
                    labelMatchRanges: labelRanges
                )
            )
        }

        return results
    }

    @inline(__always)
    private func isCaselessNonASCIIScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if (v >= 0x4E00 && v <= 0x9FFF)       // CJK Unified Ideographs
            || (v >= 0x3400 && v <= 0x4DBF)   // CJK Extension A
            || (v >= 0x3000 && v <= 0x30FF)   // CJK Symbols, Hiragana, Katakana
            || (v >= 0xAC00 && v <= 0xD7AF)   // Hangul Syllables
            || (v >= 0xF900 && v <= 0xFAFF)   // CJK Compatibility Ideographs
            || (v >= 0x1F000 && v <= 0x1FAFF) // Emoji & Pictographs
            || (v >= 0x2600 && v <= 0x27BF)   // Misc Symbols & Dingbats
            || (v >= 0x20000 && v <= 0x2CEAF) // CJK Extensions B..E
        {
            return true
        }
        return !scalar.properties.isCased
    }

    @inline(__always)
    private func lowercasedScalar(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let v = scalar.value
        if v >= 65 && v <= 90 {
            return Unicode.Scalar(v + 32)!
        }
        if v < 128 {
            return scalar
        }
        // Fast skip for CJK / Emoji / any non-uppercase scalar without String allocation.
        if (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x3000 && v <= 0x30FF)
            || (v >= 0xAC00 && v <= 0xD7AF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x1F000 && v <= 0x1FAFF)
            || (v >= 0x2600 && v <= 0x27BF)
            || (v >= 0x20000 && v <= 0x2CEAF)
        {
            return scalar
        }
        if !scalar.properties.isUppercase {
            return scalar
        }
        let lowered = scalar.properties.lowercaseMapping
        return lowered.unicodeScalars.first ?? scalar
    }

    private func isUnicodeBoundarySeparator(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value < 128 {
            return isASCIIBoundarySeparator(UInt8(scalar.value))
        }
        return scalar.properties.isWhitespace
    }

    private func fastScoreUnicode(
        query: [Unicode.Scalar],
        in target: String,
        allowFuzzySubsequence: Bool
    ) -> Double {
        guard let result = scoreUnicode(
            query: query,
            in: target,
            collectRanges: false,
            allowFuzzySubsequence: allowFuzzySubsequence
        ) else {
            return -1.0
        }
        return result.score
    }

    private func scoreUnicode(
        query: [Unicode.Scalar],
        in target: String,
        collectRanges: Bool = true,
        allowFuzzySubsequence: Bool = true
    ) -> (score: Double, ranges: [MatchRange])? {
        guard !target.isEmpty, !query.isEmpty else { return nil }

        struct ScalarEntry {
            let lower: Unicode.Scalar
            let utf16Start: Int
            let utf16Length: Int
            let isBoundary: Bool
        }

        var entries: [ScalarEntry] = []
        entries.reserveCapacity(target.utf8.count)

        var utf16Offset = 0
        var prevScalar: Unicode.Scalar?
        for scalar in target.unicodeScalars {
            let isBound = prevScalar.map(isUnicodeBoundarySeparator) ?? true
            let len = scalar.utf16.count
            entries.append(
                ScalarEntry(
                    lower: lowercasedScalar(scalar),
                    utf16Start: utf16Offset,
                    utf16Length: len,
                    isBoundary: isBound
                )
            )
            utf16Offset += len
            prevScalar = scalar
        }

        let qCount = query.count
        let eCount = entries.count
        guard eCount >= qCount else { return nil }

        var bestContigScore = -1.0
        var bestRange: MatchRange?

        for startIdx in 0...(eCount - qCount) {
            if entries[startIdx].lower != query[0] { continue }
            var matched = true
            var k = 1
            while k < qCount {
                if entries[startIdx + k].lower != query[k] {
                    matched = false
                    break
                }
                k += 1
            }
            if matched {
                let first = entries[startIdx]
                let last = entries[startIdx + qCount - 1]
                let utf16Len = (last.utf16Start + last.utf16Length) - first.utf16Start
                let candidateScore: Double
                if first.utf16Start == 0 {
                    candidateScore = 150.0
                } else if first.isBoundary {
                    candidateScore = 125.0 - min(Double(first.utf16Start) * 0.12, 10.0)
                } else {
                    candidateScore = 100.0 - min(Double(first.utf16Start) * 0.15, 10.0)
                }
                if candidateScore > bestContigScore {
                    bestContigScore = candidateScore
                    bestRange = MatchRange(start: first.utf16Start, length: utf16Len)
                    if first.utf16Start == 0 { break }
                }
            }
        }

        if let bestRange {
            let coverage = (Double(bestRange.length) / Double(max(1, utf16Offset))) * 12.0
            return (bestContigScore + coverage, collectRanges ? [bestRange] : [])
        }
        if !allowFuzzySubsequence {
            return nil
        }

        var ranges: [MatchRange] = []
        if collectRanges {
            ranges.reserveCapacity(qCount)
        }
        var qIdx = 0
        var prevEntryIdx = -2
        var score = 38.0

        for idx in 0..<eCount where qIdx < qCount {
            if entries[idx].lower == query[qIdx] {
                let e = entries[idx]
                if idx == prevEntryIdx + 1 {
                    score += 6.5
                    if collectRanges, var last = ranges.popLast() {
                        last.length += e.utf16Length
                        ranges.append(last)
                    }
                } else {
                    if prevEntryIdx >= 0 {
                        score -= min(Double(idx - prevEntryIdx - 1) * 0.5, 5.0)
                    }
                    if collectRanges {
                        ranges.append(MatchRange(start: e.utf16Start, length: e.utf16Length))
                    }
                }
                if e.isBoundary {
                    score += 7.0
                }
                prevEntryIdx = idx
                qIdx += 1
            }
        }

        guard qIdx == qCount else { return nil }
        return (min(88.0, max(1.0, score)), ranges)
    }

    // MARK: - Shared Helpers

    private static func parseVariableToken(_ inner: String) -> SnippetVariable? {
        let name: String
        let defaultVal: String?
        if let colonIndex = inner.firstIndex(of: ":") {
            name = inner[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            defaultVal = String(inner[inner.index(after: colonIndex)...])
        } else {
            name = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultVal = nil
        }
        guard isValidVariableName(name) else { return nil }
        return SnippetVariable(name: name, defaultValue: defaultVal)
    }

    private static func isValidVariableName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let isValidFirst = (first.value >= 65 && first.value <= 90)
            || (first.value >= 97 && first.value <= 122)
            || first.value == 95 // '_'
        guard isValidFirst else { return false }
        for scalar in name.unicodeScalars.dropFirst() {
            let v = scalar.value
            let ok = (v >= 65 && v <= 90)
                || (v >= 97 && v <= 122)
                || (v >= 48 && v <= 57)
                || v == 95 // '_'
                || v == 45 // '-'
            if !ok { return false }
        }
        return true
    }

    private func usageAndRecencyBoost(for snippet: Snippet, nowTime: TimeInterval) -> Double {
        let usage = snippet.usageCount > 0 ? min(log2(Double(snippet.usageCount) + 1.0) * 3.5, 18.0) : 0.0
        guard let lastUsed = snippet.lastUsedAt else { return usage }
        let age = nowTime - lastUsed.timeIntervalSinceReferenceDate
        let recency: Double
        if age <= 86_400 {
            recency = 6.0
        } else if age <= 604_800 {
            recency = 3.5
        } else if age <= 2_592_000 {
            recency = 1.5
        } else {
            recency = 0.0
        }
        return usage + recency
    }

    private func makeLowercasedASCIIBytes(_ s: String) -> [UInt8]? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(s.utf8.count)
        for b in s.utf8 {
            if b >= 0x80 {
                return nil
            }
            bytes.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
        }
        return bytes
    }
}
