import Foundation
import CryptoKit

/// Local phrase weights and complete spellings from the decoder's lexicon.
final class ContextRanking {
    struct Correction {
        var text: String
        var preferred: Bool
    }
    private var words: [String:Int] = [:]
    private struct SpellingNode {
        var next: [UInt8:Int] = [:]
        var words: [String] = []
    }
    private var spellings: [PinyinLayout:[SpellingNode]] = [:]
    private var entries: [(word:String,syllables:[String])] = []
    private let doublePinyinCodes: [String:[String:[String]]]
    private static let fullPinyinLengths = 5...12
    private static let doublePinyinLengths = 4...16
    private static let typoPenalty = 4.0

    init(dictionary: URL) {
        let codeFile = dictionary.deletingLastPathComponent().appendingPathComponent("double-pinyin-codes.json")
        doublePinyinCodes = (try? Data(contentsOf:codeFile)).flatMap {
            try? JSONDecoder().decode([String:[String:[String]]].self,from:$0)
        } ?? [:]
        guard let text = try? String(contentsOf:dictionary,encoding:.utf8) else { return }
        for line in text.split(separator:"\n") {
            let fields = line.split(separator:"\t")
            guard fields.count >= 3, (2...8).contains(fields[0].count),
                  let weight = Int(fields[2]), weight >= 100,
                  Self.isChinese(String(fields[0])) else { continue }
            let word = String(fields[0]); words[word] = max(words[word] ?? 0,weight)
            if weight >= 1000 {
                let syllables = fields[1].split(separator:" ").map(String.init)
                if syllables.count == word.count { entries.append((word,syllables)) }
            }
        }
    }

    func prepareCorrection(for layout:PinyinLayout) {
        guard spellings[layout] == nil else { return }
        var nodes = [SpellingNode()]
        func insert(_ spelling:String,word:String) {
            var node = 0
            for key in spelling.utf8 {
                if let next = nodes[node].next[key] {
                    node = next
                } else {
                    let next = nodes.count
                    nodes[node].next[key] = next
                    nodes.append(SpellingNode())
                    node = next
                }
            }
            nodes[node].words.append(word)
        }
        if layout == .fullPinyin {
            for (word,syllables) in entries {
                let code = syllables.joined()
                if Self.fullPinyinLengths.contains(code.utf8.count) { insert(code,word:word) }
            }
        } else if let codes = doublePinyinCodes[layout.rawValue] {
            for (word,syllables) in entries {
                var spellings = [""]
                for syllable in syllables {
                    guard let suffixes = codes[syllable] else { spellings.removeAll(); break }
                    spellings = spellings.flatMap { prefix in suffixes.map { prefix+$0 } }
                }
                for spelling in spellings { insert(spelling,word:word) }
            }
        }
        spellings[layout] = nodes
    }
    static func isChinese(_ text:String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x3400...0x9fff).contains($0.value) || (0x20000...0x323af).contains($0.value) }
    }
    func preferred(prefix:String,candidates:[String]) -> Int? {
        let scores = phraseWeights(prefix:prefix,candidates:candidates)
        guard let best = scores.indices.max(by:{ scores[$0] < scores[$1] }), best != 0,
              scores[best] >= 1000 else { return nil }
        let runnerUp = scores.enumerated().filter { $0.offset != best }.map(\.element).max() ?? 0
        guard scores[best] >= max(1,runnerUp)*4 else { return nil }
        return best
    }

    func correction(input:String,prefix:String?,candidates:[String],layout:PinyinLayout) -> Correction? {
        let bytes = Array(input.utf8)
        let isFullPinyin = layout == .fullPinyin
        let lengths = isFullPinyin ? Self.fullPinyinLengths : Self.doublePinyinLengths
        guard lengths.contains(bytes.count), isFullPinyin || bytes.count.isMultiple(of:2),
              bytes.allSatisfy({ (97...122).contains($0) || ($0 == 59 && layout.usesSemicolonForPinyin) }),
              let nodes = spellings[layout] else { return nil }
        var alternatives: [String:Int] = [:]
        // Long spellings can tolerate a second substitution. Follow only
        // prefixes present in the lexicon, and keep the cheapest path per word.
        let budget = bytes.count >= 8 ? 2 : 1
        func search(node:Int,offset:Int,edits:Int) {
            guard offset < bytes.count else {
                if edits > 0 {
                    for word in nodes[node].words { alternatives[word] = min(alternatives[word] ?? edits,edits) }
                }
                return
            }
            let next = nodes[node].next
            let key = bytes[offset]
            if let child = next[key] { search(node:child,offset:offset+1,edits:edits) }
            if edits < budget {
                for neighbor in Self.neighborKeys[key] ?? [] {
                    if let child = next[neighbor] { search(node:child,offset:offset+1,edits:edits+1) }
                }
            }
        }
        search(node:0,offset:0,edits:0)
        for word in candidates { alternatives.removeValue(forKey:word) }
        guard !alternatives.isEmpty else { return nil }

        let all = candidates + alternatives.keys.sorted()
        let context = phraseWeights(prefix:prefix ?? "",candidates:all)
        // Both paths use the same lexical/context evidence. A second slip is
        // less likely, so each substitution contributes a separate penalty.
        let scores = all.indices.map { index in
            let word = all[index]
            let evidence = Double(max(1000,words[word] ?? 0)) * (1 + Double(context[index])/1000)
            switch alternatives[word] {
            case 1: return evidence/Self.typoPenalty
            case 2: return evidence/(Self.typoPenalty*Self.typoPenalty)
            default: return evidence
            }
        }
        let exactBest = scores.prefix(candidates.count).max() ?? 0
        let alternateIndices = candidates.count..<all.count
        guard let best = alternateIndices.max(by:{ scores[$0] < scores[$1] }) else { return nil }
        let adjusted = scores[best]
        guard adjusted >= max(1000,exactBest) else { return nil }
        let runnerUp = alternateIndices.filter { $0 != best }.map { scores[$0] }.max() ?? 0
        let preferred = context[best] >= 1000 && adjusted >= 2*max(exactBest,runnerUp)
        return Correction(text:all[best],preferred:preferred)
    }

    private static let neighborKeys: [UInt8:[UInt8]] = {
        var result: [UInt8:[UInt8]] = [:]
        for row in ["qwertyuiop","asdfghjkl;","zxcvbnm"] {
            let keys = Array(row.utf8)
            for index in keys.indices {
                result[keys[index]] = [index-1,index+1].filter { keys.indices.contains($0) }.map { keys[$0] }
            }
        }
        return result
    }()

    private func phraseWeights(prefix:String,candidates:[String]) -> [Int] {
        let tail = String(prefix.reversed().prefix(while:{ Self.isChinese(String($0)) }).reversed().suffix(7))
        var scores = Array(repeating:0,count:candidates.count)
        guard !tail.isEmpty else { return scores }
        // A known word boundary is stronger evidence than its last character:
        // 墙上 / 皇上 must not borrow the 上海 association from a trailing 上.
        var boundary = 1
        if tail.count >= 2 {
            for size in 2...tail.count where words[String(tail.suffix(size))] != nil { boundary = size }
        }
        for (index,candidate) in candidates.enumerated() where Self.isChinese(candidate) {
            for size in boundary...tail.count {
                scores[index] = max(scores[index],words[String(tail.suffix(size))+candidate] ?? 0)
            }
        }
        return scores
    }
}

/// Regularized online logistic ranking. Each deliberate choice supplies one
/// comparison, with a stronger feature for the longer context suffix.
final class PersonalCandidateRanker {
    struct Query: Equatable {
        let layout: String
        let input: String
        let context: String

        init?(layout:PinyinLayout,input:String,prefix:String) {
            guard (2...24).contains(input.utf8.count), input.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 || $0 == 59 }) else { return nil }
            let tail = prefix.suffix(4).reversed().prefix(while:{ ContextRanking.isChinese(String($0)) })
            guard !tail.isEmpty else { return nil }
            self.layout = layout.rawValue
            self.input = input
            context = String(tail.reversed())
        }
    }

    private static let capacity = 8192
    private static let promotionMargin = 1.1
    private var weights: [UInt64:Double] = [:]
    private let file: URL
    private let writer = DispatchQueue(label:"FangCun.personal-ranking",qos:.utility)
    private var pendingSave: DispatchWorkItem?
    private(set) var resetVersion = 0

    init(file:URL) {
        self.file = file
        if let data = try? Data(contentsOf:file),
           let saved = try? JSONDecoder().decode([UInt64:Double].self,from:data), saved.count <= Self.capacity {
            weights = saved.filter { $0.value.isFinite && abs($0.value) <= 3 }
        }
    }

    func preferred(query:Query,candidates:[String],baseline:Int) -> Int {
        guard !weights.isEmpty, ContextRanking.isChinese(candidates[baseline]) else { return baseline }
        var best = baseline
        var bestScore = score(query:query,candidate:candidates[baseline]) + Self.promotionMargin
        for (index,word) in candidates.enumerated() where index != baseline && ContextRanking.isChinese(word) {
            let value = score(query:query,candidate:word)
            if value > bestScore { best = index; bestScore = value }
        }
        return best
    }

    func learn(query:Query,chosen:String,over:String) {
        guard chosen != over, ContextRanking.isChinese(chosen), ContextRanking.isChinese(over) else { return }
        let positive = features(query:query,candidate:chosen)
        let negative = features(query:query,candidate:over)
        let margin = score(positive) - score(negative)
        let step = 0.55/(1 + exp(margin))
        for (direction,values) in [(1.0,positive),(-1.0,negative)] {
            for (key,value) in values {
                let next = (weights[key] ?? 0)*0.995 + direction*step*value
                weights[key] = max(-3,min(3,next))
            }
        }
        if weights.count > Self.capacity {
            for (key,_) in weights.sorted(by:{ abs($0.value) < abs($1.value) }).prefix(Self.capacity/4) {
                weights.removeValue(forKey:key)
            }
        }
        save()
    }

    func reset() throws {
        pendingSave?.cancel(); pendingSave = nil
        try writer.sync {
            do { try FileManager.default.removeItem(at:file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { return }
        }
        weights.removeAll()
        resetVersion += 1
    }

    private func score(query:Query,candidate:String) -> Double { score(features(query:query,candidate:candidate)) }

    private func score(_ features:[(UInt64,Double)]) -> Double {
        features.reduce(0) { $0 + (weights[$1.0] ?? 0)*$1.1 }
    }

    private func features(query:Query,candidate:String) -> [(UInt64,Double)] {
        func key(_ suffix:String) -> UInt64 {
            let value = "\(query.layout)|\(query.input)|\(suffix)|\(candidate)"
            return SHA256.hash(data:Data(value.utf8)).prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
        }
        var features = [(key(query.context),1.0)]
        if query.context.count > 1 { features.append((key(String(query.context.suffix(1))),0.35)) }
        return features
    }

    private func save() {
        pendingSave?.cancel()
        let task = DispatchWorkItem { [file,weights] in
            let directory = file.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                try JSONEncoder().encode(weights).write(to:file,options:.atomic)
            } catch { NSLog("方寸输入法：选词学习保存失败（%ld）",(error as NSError).code) }
        }
        pendingSave = task
        writer.asyncAfter(deadline:.now()+0.4,execute:task)
    }
}
