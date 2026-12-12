import Foundation

// Same vocabulary and confidence thresholds as windows/Core/PinyinDetector.cs.
enum AutomaticConversion {
    private static let syllables: Set<String> = Set("""
        a o e ai ei ao ou an en ang eng er yi ya yo ye
        yao you yan yin yang ying yong wu wa wo wai wei wan wen wang weng
        yu yue yuan yun ba bo bai bei bao ban ben bang beng bi bie biao
        bian bin bing bu pa po pai pei pao pou pan pen pang peng pi pie
        piao pian pin ping pu ma mo me mai mei mao mou man men mang meng
        mi mie miao miu mian min ming mu fa fo fei fou fan fen fang feng
        fu da de dai dei dao dou dan den dang deng di dia die diao diu
        dian ding dong du duo dui duan dun ta te tai tei tao tou tan tang
        teng ti tie tiao tian ting tong tu tuo tui tuan tun na ne nai nei
        nao nou nan nen nang neng ni nie niao niu nian nin niang ning nong nu
        nuo nuan nv nve la lo le lai lei lao lou lan lang leng li lia
        lie liao liu lian lin liang ling long lu luo luan lun lv lve ga ge
        gai gei gao gou gan gen gang geng gong gu gua guo guai gui guan gun
        guang ka ke kai kei kao kou kan ken kang keng kong ku kua kuo kuai
        kui kuan kun kuang ha he hai hei hao hou han hen hang heng hong hu
        hua huo huai hui huan hun huang ji jia jie jiao jiu jian jin jiang jing
        jiong ju jue juan jun qi qia qie qiao qiu qian qin qiang qing qiong qu
        que quan qun xi xia xie xiao xiu xian xin xiang xing xiong xu xue xuan
        xun zha zhe zhi zhai zhei zhao zhou zhan zhen zhang zheng zhong zhu zhua zhuo
        zhuai zhui zhuan zhun zhuang cha che chi chai chao chou chan chen chang cheng chong
        chu chua chuo chuai chui chuan chun chuang sha she shi shai shei shao shou shan
        shen shang sheng shu shua shuo shuai shui shuan shun shuang re ri rao rou ran
        ren rang reng rong ru rua ruo rui ruan run za ze zi zai zei zao
        zou zan zen zang zeng zong zu zuo zui zuan zun ca ce ci cai cao
        cou can cen cang ceng cong cu cuo cui cuan cun sa se si sai sao
        sou san sen sang seng song su suo sui suan sun
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    private static let ambiguous: Set<String> = Set("""
        a o e ai an en er yo ya ha he me she you man men
        can fan pan ban ran tan van dan pen ten hen den ben bin pin sin
        tin win fun run sun gun bun nun pun die lie pie tie lou fou sou
        pou gou long hang bang gang fang pang rang sang tang ding ping ring sing song
        gong dong kong tong hong min lin jin xin qin ren wen gen ken zen han
        lan nan san wan yan zan chan shan data demo menu meta beta mama papa banana
        canada china panda santa manga mocha media julia made main women nano sudo api cli cpu
        gpu ram rom dom npm ssh sql url uri xml css html json yaml toml http
        https git bash code node java ruby rust perl test spec mock lint docs todo note
        memo info warn true false null void none auto mini midi maxi semi anti mono poly
        tele kilo mega giga tera pico cola sofa taco echo grep find diff curl wget make
        ping pong pass fail skip open save
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    static func recognizes(_ text: String, protectedTerms: [String]) -> Bool {
        guard (4...240).contains(text.utf8.count), text.utf8.allSatisfy({
            (97...122).contains($0) || (65...90).contains($0) || $0 == 32 || $0 == 39
        }) else { return false }
        let excluded = Set(protectedTerms.map { $0.lowercased() })
        var letters = 0, covered = 0, count = 0
        var unambiguous = false
        for token in text.split(separator: " ") {
            let length = token.filter(\.isLetter).count
            letters += length
            if excluded.contains(token.lowercased()) { continue }
            for part in token.split(separator: "'", omittingEmptySubsequences: false) {
                guard !part.isEmpty, let n = syllableCount(part) else { return false }
                count += n
            }
            covered += length
            if !ambiguous.contains(String(token)) { unambiguous = true }
        }
        return count >= 2 && covered >= 4 && covered * 5 >= letters * 3 && unambiguous
    }

    // IMK reports the selection before the client inserts the pass-through key.
    static func replacementRange(selection: NSRange, prior: String, original: String) -> NSRange? {
        guard selection.location != NSNotFound, selection.length == 0, selection.location >= prior.utf16.count,
              original.hasPrefix(prior), !original.isEmpty else { return nil }
        let start = selection.location - prior.utf16.count
        guard start <= Int.max - original.utf16.count else { return nil }
        return NSRange(location: start, length: original.utf16.count)
    }

    private static func syllableCount(_ part: Substring) -> Int? {
        let bytes = Array(part.utf8)
        var best = [Int](repeating: .max, count: bytes.count + 1)
        best[0] = 0
        for i in bytes.indices where best[i] != .max {
            for j in (i + 1)...min(bytes.count, i + 6) {
                if syllables.contains(String(decoding: bytes[i..<j], as: UTF8.self)) {
                    best[j] = min(best[j], best[i] + 1)
                }
            }
        }
        return best[bytes.count] == .max ? nil : best[bytes.count]
    }
}

extension TypeFlowConfig {
    func allowsAutomaticInput(in bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty, bundleID != Bundle.main.bundleIdentifier else { return false }
        return !disableAutoForDevApps || !isDeveloperApp(bundleID: bundleID)
    }
}
