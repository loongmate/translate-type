import Foundation
struct PinyinSnapshot: Decodable {
    var preedit: String
    var input: String
    var preview: String
    var caret: Int
    var selectionStart: Int
    var selectionEnd: Int
    var candidates: [String]
    var highlighted: Int
    var page: Int
    var lastPage: Bool
    var commit: String
    var correctionIndex: Int? = nil
    var highlightedCandidate: String? { candidates.indices.contains(highlighted) ? candidates[highlighted] : nil }
    static let empty = PinyinSnapshot(preedit:"", input:"", preview:"", caret:0, selectionStart:0, selectionEnd:0, candidates:[], highlighted:0, page:0, lastPage:true, commit:"")
}
final class PinyinEngine {
    private var id: UInt
    private var lastInput = ""
    private var literalInput: String?
    private var literalCaret = 0
    var isLiteralInput: Bool { literalInput != nil }
    private struct DomainLookahead {
        var completed: [(label: String, preview: String, candidate: String?)] = []
        var label = ""
        var highlighted: Int?
        var suffix: String { (completed.map(\.label) + [label]).joined(separator:".") }
        var isSuffixPrefix: Bool {
            let lowercase = label.lowercased()
            return PinyinEngine.immediateDomainSuffixes.contains { $0.hasPrefix(lowercase) }
        }
    }
    private var pendingDomain: DomainLookahead?
    private var domainPreview: PinyinEngine?
    var hasPendingPeriod: Bool { pendingDomain != nil }
    var canPageCandidates: Bool { !isLiteralInput && (pendingDomain?.isSuffixPrefix != true || domainCandidate != nil) }
    private static let immediateDomainSuffixes = ["com", "cn", "net", "org"]
    private static var registeredDomainSuffixes: Set<String> = []
    private static var contextRanking: ContextRanking?
    private static var personalRanker: PersonalCandidateRanker?
    private var contextPrefix: String?
    private enum CandidateChoice: Equatable {
        case rime(Int)
        case correction(String)
    }
    private var mapping: [CandidateChoice] = []
    var typoCorrectionEnabled = false {
        didSet {
            if typoCorrectionEnabled && !oldValue { Self.contextRanking?.prepareCorrection(for:layout) }
        }
    }
    var personalRankingEnabled = false
    private struct RankingFrame {
        let query: PersonalCandidateRanker.Query
        let nativeCandidates: [String]
        let baseline: Int
        let preferred: Int
        let resetVersion: Int
    }
    private var rankingFrame: RankingFrame?
    private var selectedCorrection: String?
    private var lastState = PinyinSnapshot.empty
    private var manualHighlight = false
    private var contextSuppressed = false
    private(set) var contextActive = false
    let layout: PinyinLayout
    init(layout: PinyinLayout = .fullPinyin) throws {
        self.layout = layout
        id = TTCreateSession(layout.rawValue)
        guard id != 0 else { throw AppError.message("\(layout.name)词库尚未准备好，请重新启动方寸输入法。") }
    }
    deinit { TTDestroySession(id) }
    func prepareForCaretNavigation() {
        guard !isLiteralInput, !hasPendingPeriod else { return }
        manualHighlight = false; contextSuppressed = true
        selectedCorrection = nil
        _ = TTHighlightCandidate(id,0)
    }
    func setContext(_ prefix:String?,preserveHighlight:Bool = false) {
        guard contextPrefix != prefix else { return }
        contextPrefix = prefix
        if prefix == nil {
            contextActive = false
            if !manualHighlight && !preserveHighlight && !hasPendingPeriod { _ = TTHighlightCandidate(id,0) }
            if preserveHighlight && selectedCorrection != nil { manualHighlight = true }
            if !preserveHighlight && !manualHighlight { selectedCorrection = nil }
            mapping = []
        }
    }
    func process(_ key: Int, modifiers: Int = 0) -> (Bool, PinyinSnapshot) {
        if isLiteralInput { return processLiteral(key) }
        if let domain = pendingDomain { return processPendingPeriod(key, modifiers:modifiers, domain:domain) }
        if key == 46 && modifiers == 0 && lastState.selectionStart == 0 &&
            lastState.caret == lastState.preedit.utf16.count && !lastState.input.isEmpty &&
            lastState.input.utf8.count <= 63 && lastState.input.utf8.allSatisfy(Self.isASCIILetter) {
            let domain = lastState.input + "."
            if domain.lowercased() == "www." { return (true,beginDomain(domain)) }
            // Keep Rime's composition intact until we know whether this is a sentence boundary.
            _ = snapshot()
            pendingDomain = DomainLookahead()
            contextActive = false
            return (true,snapshot())
        }
        return processPinyin(key, modifiers:modifiers)
    }
    private func processPinyin(_ key: Int, modifiers: Int) -> (Bool, PinyinSnapshot) {
        if startsLiteralFragment(key), !lastState.input.isEmpty {
            // Symbols without a Chinese punctuation mapping start a literal
            // fragment. Chinese punctuation must reach Rime so it confirms the
            // selected candidate instead of turning the pinyin back into Latin.
            let rawLength = lastState.input.utf16.count
            let rawCaret = Int(TTMoveCaretToEnd(id))
            _ = TTProcessKey(id, 0xff0d, 0)
            let text = snapshot().commit
            clear()
            literalInput = text
            literalCaret = min(max(0,rawCaret + text.utf16.count - rawLength),text.utf16.count)
            return processLiteral(key)
        }
        if lastState.input.isEmpty { contextSuppressed = false; manualHighlight = false }
        if let correction = selectedCorrection {
            if key == 32 { return (true,commitLiteralText(correction)) }
            if Self.chinesePunctuationKeys.contains(key), !(key == 59 && layout.usesSemicolonForPinyin) {
                _ = commitLiteralText(correction)
                let (handled,next) = processPinyin(key,modifiers:modifiers)
                var state = next
                state.commit = correction + state.commit
                return (handled,state)
            }
        }
        if modifiers == 0, rankingFrame != nil {
            if (49...57).contains(key), mapping.indices.contains(key-49) { return (true,select(key-49)) }
            if key == 32, manualHighlight, lastState.highlighted > 0 { return (true,select(lastState.highlighted)) }
        }
        if mapping.enumerated().contains(where:{ $0.element != .rime($0.offset) }), modifiers == 0 {
            if (49...57).contains(key), mapping.indices.contains(key-49) { return (true,select(key-49)) }
            if [0xff51,0xff53,0xff52,0xff54].contains(key) {
                let step = (key == 0xff51 || key == 0xff52) ? -1 : 1
                let next = lastState.highlighted + step
                manualHighlight = true
                if mapping.indices.contains(next) {
                    switch mapping[next] {
                    case .rime(let index):
                        selectedCorrection = nil
                        _ = TTHighlightCandidate(id,Int32(index))
                    case .correction(let text): selectedCorrection = text
                    }
                    return (true,snapshot())
                }
                if next < 0 && key == 0xff52 { return (true,lastState) }
                if next >= mapping.count {
                    if lastState.lastPage { return (true,lastState) }
                    contextSuppressed = true
                    _ = TTProcessKey(id,0xff56,0)
                    _ = TTHighlightCandidate(id,0)
                    return (true,snapshot())
                }
                // Left from the first displayed candidate enters pinyin,
                // regardless of that word's original decoder index.
                contextSuppressed = true; _ = TTHighlightCandidate(id,0)
            }
        }
        if [0xff55,0xff56].contains(key) { contextSuppressed = true }
        if (65...90).contains(key) || (97...122).contains(key) || (key == 59 && layout.usesSemicolonForPinyin) { manualHighlight = false }
        if [0xff51,0xff53,0xff52,0xff54].contains(key) { manualHighlight = true }
        let handled = TTProcessKey(id, Int32(key), Int32(modifiers))
        return (handled, snapshot())
    }
    private static func isASCIILetter(_ value: UInt8) -> Bool {
        (65...90).contains(value) || (97...122).contains(value)
    }
    private func beginDomain(_ text: String) -> PinyinSnapshot {
        clear()
        literalInput = text
        literalCaret = text.utf16.count
        return snapshot()
    }
    private var domainCandidate: (text: String, index: Int)? {
        guard let domain = pendingDomain, Self.registeredDomainSuffixes.contains(domain.label.lowercased()) else { return nil }
        // Two-letter suffixes often overlap with pinyin or double-pinyin codes.
        let pinyinCount = domainPreview?.lastState.candidates.count ?? 0
        return (lastState.input + "." + domain.suffix, domain.label.utf8.count == 2 ? pinyinCount : 0)
    }
    private func processPendingPeriod(_ key: Int, modifiers: Int, domain: DomainLookahead) -> (Bool, PinyinSnapshot) {
        var domain = domain
        if key == 0xff08 {
            domain.highlighted = nil
            if !domain.label.isEmpty {
                domain.label.removeLast()
                _ = domainPreview?.processPinyin(key, modifiers:modifiers)
            } else if let previous = domain.completed.popLast() {
                domain.label = previous.label
                _ = domainPreview?.replayDomainLabel(previous.label)
            } else {
                pendingDomain = nil
                return (true,snapshot())
            }
            pendingDomain = domain
            return (true,snapshot())
        }
        // A DNS name may span several labels, each at most 63 ASCII bytes.
        if lastState.input.utf8.count + 1 + domain.suffix.utf8.count < 253 {
            if let byte = UInt8(exactly:key), Self.isASCIILetter(byte), domain.label.utf8.count < 63 {
                domain.label.append(Character(UnicodeScalar(byte)))
                domain.highlighted = nil
                if Self.immediateDomainSuffixes.contains(domain.label.lowercased()) {
                    return (true,beginDomain(lastState.input + "." + domain.suffix))
                }
                // Decode the next possible sentence without committing or training Rime.
                if domainPreview == nil { domainPreview = try? PinyinEngine(layout:layout) }
                _ = domainPreview?.processPinyin(key, modifiers:modifiers)
                pendingDomain = domain
                return (true,snapshot())
            }
            if key == 46 && modifiers == 0 && !domain.label.isEmpty {
                let state = domainPreview?.lastState
                let preview = state?.preview ?? ""
                domain.completed.append((domain.label,preview.isEmpty ? domain.label : preview,state?.highlightedCandidate))
                domain.label = ""
                domain.highlighted = nil
                domainPreview?.clear()
                pendingDomain = domain
                return (true,snapshot())
            }
        }
        if let candidate = domainCandidate {
            let state = snapshot()
            switch key {
            case 32: return (true,select(state.highlighted))
            case 49...57 where modifiers == 0 && state.candidates.indices.contains(key-49):
                return (true,select(key-49))
            case 0xff51...0xff54 where modifiers == 0:
                let step = key == 0xff51 || key == 0xff52 ? -1 : 1
                domain.highlighted = min(max(state.highlighted + step,0),state.candidates.count-1)
                pendingDomain = domain
                return (true,snapshot())
            case 47 where state.highlighted == candidate.index:
                _ = beginDomain(candidate.text)
                return processLiteral(key)
            default: break
            }
        }
        if modifiers == 0 && (49...57).contains(key) && !domain.isSuffixPrefix,
           domainPreview?.lastState.candidates.indices.contains(key-49) == true {
            return (true,select(key-49))
        }
        let resolved = resolvePeriod()
        if key == 32 && resolved.input.isEmpty { return (true,resolved) }
        let (handled,next) = process(key, modifiers:modifiers)
        var state = next
        state.commit = resolved.commit + state.commit
        return (handled,state)
    }
    private func resolvePeriod(preserveSuffix: Bool = false) -> PinyinSnapshot {
        guard let domain = pendingDomain else { return snapshot() }
        var highlighted = domainPreview?.lastState.highlightedCandidate
        if let candidate = domainCandidate {
            let state = snapshot()
            if state.highlighted != candidate.index { highlighted = state.highlightedCandidate }
        }
        pendingDomain = nil
        domainPreview?.clear()
        var committed = processPinyin(46, modifiers:0).1.commit
        // Replay in the new sentence, before the host can supply a fresh prefix.
        setContext(nil)
        for part in domain.completed {
            committed += replayDomainLabel(part.label)
            restoreDomainHighlight(part.candidate)
            committed += processPinyin(46, modifiers:0).1.commit
        }
        if preserveSuffix {
            committed += domain.label
        } else {
            committed += replayDomainLabel(domain.label)
            restoreDomainHighlight(highlighted)
        }
        var state = snapshot()
        state.commit = committed
        return state
    }
    private func replayDomainLabel(_ label: String) -> String {
        var committed = ""
        for byte in label.utf8 {
            let (handled,state) = processPinyin(Int(byte), modifiers:(65...90).contains(byte) ? 1 : 0)
            committed += state.commit
            if !handled {
                TTCommitComposition(id)
                committed += snapshot().commit + String(UnicodeScalar(byte))
            }
        }
        return committed
    }
    private func restoreDomainHighlight(_ candidate: String?) {
        // Earlier confirmed words can change the order returned by the user dictionary.
        guard let candidate, let index = lastState.candidates.firstIndex(of:candidate),
              index != lastState.highlighted else { return }
        _ = TTHighlightCandidate(id,Int32(index))
        _ = snapshot()
    }
    private func startsLiteralFragment(_ key:Int) -> Bool {
        let symbol = (33...47).contains(key) || (58...64).contains(key) ||
            (91...96).contains(key) || (123...126).contains(key)
        // These keys have explicit input-method roles. Once a literal fragment
        // has begun, processLiteral accepts them as ordinary text instead.
        guard symbol, ![39,43,45,61].contains(key) else { return false }
        if key == 59 && layout.usesSemicolonForPinyin { return false }
        if Self.chinesePunctuationKeys.contains(key) { return false }
        return true
    }
    // Keep in sync with punctuator.half_shape in the generated Rime schemas.
    // Apostrophe remains a syllable separator while composing pinyin.
    private static let chinesePunctuationKeys = Set("!\"(),./:;<>?[\\]".unicodeScalars.map { Int($0.value) })
    func select(_ index: Int) -> PinyinSnapshot {
        if isLiteralInput { return index == 0 ? commit() : snapshot() }
        if let domain = pendingDomain {
            let candidates = domainPreview?.lastState.candidates ?? []
            var pinyinIndex = index
            if let candidate = domainCandidate {
                guard snapshot().candidates.indices.contains(index) else { return snapshot() }
                if index == candidate.index { return commitLiteralText(candidate.text) }
                if index > candidate.index { pinyinIndex -= 1 }
            } else if domain.isSuffixPrefix || candidates.isEmpty {
                return index == 0 ? commit(preservePeriodSuffix:true) : snapshot()
            }
            guard candidates.indices.contains(pinyinIndex) else { return snapshot() }
            let committed = resolvePeriod().commit
            var state = select(lastState.candidates.firstIndex(of:candidates[pinyinIndex]) ?? pinyinIndex)
            state.commit = committed + state.commit
            return state
        }
        let choice = mapping.indices.contains(index) ? mapping[index] : .rime(index)
        switch choice {
        case .rime(let native):
            let frame = rankingFrame
            let visibleFirst = mapping.first
            let accepted = TTSelectCandidate(id,Int32(native))
            let state = snapshot()
            if accepted, state.input.isEmpty, index > 0, let frame,
               case .rime(let first) = visibleFirst, first != native,
               frame.nativeCandidates.indices.contains(native), frame.nativeCandidates.indices.contains(first),
               let ranker = Self.personalRanker, frame.resetVersion == ranker.resetVersion,
               state.commit == frame.nativeCandidates[native] {
                ranker.learn(query:frame.query,chosen:state.commit,over:frame.nativeCandidates[first])
            }
            return state
        case .correction(let text): return commitLiteralText(text)
        }
    }
    func commit(preservePeriodSuffix: Bool = false) -> PinyinSnapshot {
        if let text = literalInput { return commitLiteralText(text) }
        if let candidate = domainCandidate, snapshot().highlighted == candidate.index {
            return commitLiteralText(candidate.text)
        }
        let prefix = hasPendingPeriod ? resolvePeriod(preserveSuffix:preservePeriodSuffix).commit : ""
        if let correction = selectedCorrection { return commitLiteralText(prefix + correction) }
        TTCommitComposition(id)
        var state = snapshot()
        state.commit = prefix + state.commit
        return state
    }
    private func commitLiteralText(_ text: String) -> PinyinSnapshot {
        clear()
        var state = PinyinSnapshot.empty
        state.commit = text
        return state
    }
    func clear() {
        TTClearComposition(id)
        literalInput = nil; literalCaret = 0; pendingDomain = nil; domainPreview?.clear()
        lastInput = ""; mapping = []; lastState = .empty; contextActive = false; selectedCorrection = nil; rankingFrame = nil
    }
    private func processLiteral(_ key:Int) -> (Bool,PinyinSnapshot) {
        guard let text = literalInput else { return (false,snapshot()) }
        let value = text as NSString
        switch key {
        case 32,0xff0d,0xff09: return (true,commit())
        case 0xff08:
            if literalCaret > 0 {
                let range = value.rangeOfComposedCharacterSequence(at:literalCaret-1)
                literalInput = value.replacingCharacters(in:range,with:"")
                literalCaret = range.location
            }
        case 0xffff:
            if literalCaret < value.length {
                literalInput = value.replacingCharacters(in:value.rangeOfComposedCharacterSequence(at:literalCaret),with:"")
            }
        case 0xff51:
            if literalCaret > 0 { literalCaret = value.rangeOfComposedCharacterSequence(at:literalCaret-1).location }
        case 0xff53:
            if literalCaret < value.length { literalCaret = NSMaxRange(value.rangeOfComposedCharacterSequence(at:literalCaret)) }
        case 0xff50: literalCaret = 0
        case 0xff57: literalCaret = value.length
        case 0xff52,0xff54,0xff55,0xff56: break
        case 0xff1b: clear(); return (true,snapshot())
        case 33...126:
            literalInput = value.replacingCharacters(in:NSRange(location:literalCaret,length:0),with:String(UnicodeScalar(key)!))
            literalCaret += 1
        default: return (false,snapshot())
        }
        if literalInput?.isEmpty == true { clear() }
        return (true,snapshot())
    }
    func snapshot() -> PinyinSnapshot {
        if let domain = pendingDomain {
            let prefix = ([lastState.preview] + domain.completed.map(\.preview)).joined(separator:"。") + "。"
            let input = lastState.input + "." + domain.suffix
            let candidate = domainCandidate
            if (candidate != nil || !domain.isSuffixPrefix), var state = domainPreview?.lastState, !state.input.isEmpty {
                let offset = prefix.utf16.count
                state.input = input
                state.preedit = prefix + state.preedit
                state.preview = prefix + state.preview
                state.caret += offset
                state.selectionStart += offset
                state.selectionEnd += offset
                state.commit = ""
                if let candidate {
                    state.candidates.insert(candidate.text,at:candidate.index)
                    state.highlighted = domain.highlighted ?? 0
                    if state.highlighted == candidate.index {
                        state.preedit = input
                        state.preview = input
                        state.caret = input.utf16.count
                        state.selectionStart = 0
                        state.selectionEnd = state.caret
                    }
                }
                return state
            }
            let text = candidate?.text ?? (prefix + domain.label)
            let length = text.utf16.count
            return PinyinSnapshot(preedit:text,input:input,preview:text,caret:length,
                                  selectionStart:0,selectionEnd:length,candidates:[text],highlighted:0,page:0,lastPage:true,commit:"")
        }
        if let text = literalInput {
            contextActive = false; mapping = [.rime(0)]; rankingFrame = nil
            let state = PinyinSnapshot(preedit:text,input:text,preview:text,caret:literalCaret,selectionStart:0,selectionEnd:text.utf16.count,candidates:[text],highlighted:0,page:0,lastPage:true,commit:"")
            lastState = state
            return state
        }
        guard let pointer = TTSnapshot(id) else { return .empty }
        defer { TTFreeString(pointer) }
        guard var state = try? JSONDecoder().decode(PinyinSnapshot.self, from:Data(String(cString:pointer).utf8)) else { return .empty }
        if state.input.rangeOfCharacter(from:.uppercaseLetters) != nil {
            state.candidates = state.candidates.map { Self.preservingLatinCase($0,input:state.input) }
            state.preview = Self.preservingLatinCase(state.preview,input:state.input)
        }
        if lastInput.rangeOfCharacter(from:.uppercaseLetters) != nil {
            state.commit = Self.preservingLatinCase(state.commit,input:lastInput)
        }
        if lastInput != state.input { selectedCorrection = nil }
        lastInput = state.input
        mapping = state.candidates.indices.map(CandidateChoice.rime)
        contextActive = false
        if !contextSuppressed, state.page == 0, state.caret == state.preedit.utf16.count,
           state.selectionStart == 0, let ranking = Self.contextRanking {
            rankCandidates(&state,using:ranking)
        } else {
            selectedCorrection = nil
            rankingFrame = nil
        }
        lastState = state
        return state
    }

    private func rankCandidates(_ state:inout PinyinSnapshot,using ranking:ContextRanking) {
        let nativeCandidates = state.candidates
        let previousFrame = rankingFrame
        rankingFrame = nil
        var baseline = 0
        var preferred = 0
        if let prefix = contextPrefix, ContextRanking.isChinese(String(prefix.suffix(1))), !nativeCandidates.isEmpty {
            contextActive = true
            baseline = ranking.preferred(prefix:prefix,candidates:nativeCandidates) ?? 0
            preferred = baseline
            if personalRankingEnabled, nativeCandidates.count > 1, let ranker = Self.personalRanker,
               let query = PersonalCandidateRanker.Query(layout:layout,input:state.input,prefix:prefix) {
                // Keep the shown order stable for this input, even if a
                // different session has just updated the shared model.
                if let previousFrame, previousFrame.query == query, previousFrame.nativeCandidates == nativeCandidates,
                   previousFrame.baseline == baseline, previousFrame.resetVersion == ranker.resetVersion {
                    preferred = previousFrame.preferred
                } else {
                    preferred = ranker.preferred(query:query,candidates:nativeCandidates,baseline:baseline)
                }
                rankingFrame = RankingFrame(query:query,nativeCandidates:nativeCandidates,baseline:baseline,preferred:preferred,resetVersion:ranker.resetVersion)
            }
        }
        if preferred != 0 {
            mapping.remove(at:preferred); mapping.insert(.rime(preferred),at:0)
            state.candidates.remove(at:preferred); state.candidates.insert(nativeCandidates[preferred],at:0)
        }
        if !manualHighlight, !nativeCandidates.isEmpty,
           preferred != 0 || previousFrame?.preferred != previousFrame?.baseline {
            _ = TTHighlightCandidate(id,Int32(preferred)); state.highlighted = preferred
        }
        if typoCorrectionEnabled, nativeCandidates.count < 9 {
            var correction = ranking.correction(input:state.input,prefix:contextPrefix,candidates:nativeCandidates,layout:layout)
            if manualHighlight, let selectedCorrection, lastState.correctionIndex != nil, correction?.text != selectedCorrection {
                correction = ContextRanking.Correction(text:selectedCorrection,preferred:lastState.correctionIndex == 0)
            }
            if let correction {
                let promotes = correction.preferred && preferred == baseline
                let index = promotes ? 0 : mapping.count
                mapping.insert(.correction(correction.text),at:index)
                state.candidates.insert(correction.text,at:index)
                state.correctionIndex = index
                if !manualHighlight {
                    selectedCorrection = promotes || nativeCandidates.isEmpty ? correction.text : nil
                }
            }
        }
        if let selectedCorrection, let index = mapping.firstIndex(of:.correction(selectedCorrection)) {
            state.highlighted = index; state.preview = selectedCorrection
        } else {
            selectedCorrection = nil
            state.highlighted = mapping.firstIndex(of:.rime(state.highlighted)) ?? 0
        }
    }
    private static let latinWord = try! NSRegularExpression(pattern:"[A-Za-z]+")
    private static func preservingLatinCase(_ text:String,input:String)->String {
        let result = NSMutableString(string:text)
        var search = input.startIndex..<input.endIndex
        var replacements: [(NSRange,String)] = []
        for match in latinWord.matches(in:text,range:NSRange(text.startIndex...,in:text)) {
            guard let range = Range(match.range,in:text), let raw = input.range(of:String(text[range]),options:.caseInsensitive,range:search) else { continue }
            let word = String(input[raw])
            if word.rangeOfCharacter(from:.uppercaseLetters) != nil { replacements.append((match.range,word)) }
            search = raw.upperBound..<input.endIndex
        }
        for (range,word) in replacements.reversed() { result.replaceCharacters(in:range,with:word) }
        return result as String
    }
    static func initialize(resources: URL, user: URL) throws {
        if contextRanking == nil {
            contextRanking = ContextRanking(dictionary:resources.appendingPathComponent("pinyin_simp.dict.yaml"))
            if let list = try? String(contentsOf:resources.appendingPathComponent("domain-suffixes.txt"),encoding:.utf8) {
                registeredDomainSuffixes = Set(list.split(whereSeparator:\.isNewline).filter{ !$0.hasPrefix("#") }.map{ $0.lowercased() })
            }
        }
        try FileManager.default.createDirectory(at:user, withIntermediateDirectories:true)
        if personalRanker == nil {
            let file = user.appendingPathComponent("CandidateRanking/weights-v1.json")
            personalRanker = PersonalCandidateRanker(file:file)
        }
        guard TTInitializeRime(resources.path, user.path) else { throw AppError.message("拼音引擎初始化失败。") }
    }
    static func resetPersonalRanking() throws { try personalRanker?.reset() }
}
enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}
