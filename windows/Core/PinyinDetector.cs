namespace TypeFlow.Core;

public sealed class PinyinDetectionResult
{
    public bool IsHighConfidencePinyin { get; init; }
    public int SyllableCount { get; init; }
    public double PinyinCoverage { get; init; }
    public IReadOnlyList<string> Syllables { get; init; } = [];
    public string Reason { get; init; } = "";
}

public static class PinyinDetector
{
    private const int MinSyllableCount = 2;
    private const int MinPinyinLetterCount = 4;
    private const double MinOverallPinyinCoverage = 0.60;

    // Complete standard Mandarin Hanyu Pinyin syllable inventory (including QWERTY v for ü).
    private static readonly HashSet<string> ValidSyllables = new(StringComparer.Ordinal)
    {
        // Zero-initial
        "a", "o", "e", "ai", "ei", "ao", "ou", "an", "en", "ang", "eng", "er",
        "yi", "ya", "yo", "ye", "yao", "you", "yan", "yin", "yang", "ying", "yong",
        "wu", "wa", "wo", "wai", "wei", "wan", "wen", "wang", "weng",
        "yu", "yue", "yuan", "yun",

        // b
        "ba", "bo", "bai", "bei", "bao", "ban", "ben", "bang", "beng",
        "bi", "bie", "biao", "bian", "bin", "bing", "bu",

        // p
        "pa", "po", "pai", "pei", "pao", "pou", "pan", "pen", "pang", "peng",
        "pi", "pie", "piao", "pian", "pin", "ping", "pu",

        // m
        "ma", "mo", "me", "mai", "mei", "mao", "mou", "man", "men", "mang", "meng",
        "mi", "mie", "miao", "miu", "mian", "min", "ming", "mu",

        // f
        "fa", "fo", "fei", "fou", "fan", "fen", "fang", "feng", "fu",

        // d
        "da", "de", "dai", "dei", "dao", "dou", "dan", "den", "dang", "deng",
        "di", "dia", "die", "diao", "diu", "dian", "ding", "dong",
        "du", "duo", "dui", "duan", "dun",

        // t
        "ta", "te", "tai", "tei", "tao", "tou", "tan", "tang", "teng",
        "ti", "tie", "tiao", "tian", "ting", "tong",
        "tu", "tuo", "tui", "tuan", "tun",

        // n
        "na", "ne", "nai", "nei", "nao", "nou", "nan", "nen", "nang", "neng",
        "ni", "nie", "niao", "niu", "nian", "nin", "niang", "ning", "nong",
        "nu", "nuo", "nuan", "nv", "nve",

        // l
        "la", "lo", "le", "lai", "lei", "lao", "lou", "lan", "lang", "leng",
        "li", "lia", "lie", "liao", "liu", "lian", "lin", "liang", "ling", "long",
        "lu", "luo", "luan", "lun", "lv", "lve",

        // g
        "ga", "ge", "gai", "gei", "gao", "gou", "gan", "gen", "gang", "geng", "gong",
        "gu", "gua", "guo", "guai", "gui", "guan", "gun", "guang",

        // k
        "ka", "ke", "kai", "kei", "kao", "kou", "kan", "ken", "kang", "keng", "kong",
        "ku", "kua", "kuo", "kuai", "kui", "kuan", "kun", "kuang",

        // h
        "ha", "he", "hai", "hei", "hao", "hou", "han", "hen", "hang", "heng", "hong",
        "hu", "hua", "huo", "huai", "hui", "huan", "hun", "huang",

        // j
        "ji", "jia", "jie", "jiao", "jiu", "jian", "jin", "jiang", "jing", "jiong",
        "ju", "jue", "juan", "jun",

        // q
        "qi", "qia", "qie", "qiao", "qiu", "qian", "qin", "qiang", "qing", "qiong",
        "qu", "que", "quan", "qun",

        // x
        "xi", "xia", "xie", "xiao", "xiu", "xian", "xin", "xiang", "xing", "xiong",
        "xu", "xue", "xuan", "xun",

        // zh
        "zha", "zhe", "zhi", "zhai", "zhei", "zhao", "zhou", "zhan", "zhen", "zhang", "zheng", "zhong",
        "zhu", "zhua", "zhuo", "zhuai", "zhui", "zhuan", "zhun", "zhuang",

        // ch
        "cha", "che", "chi", "chai", "chao", "chou", "chan", "chen", "chang", "cheng", "chong",
        "chu", "chua", "chuo", "chuai", "chui", "chuan", "chun", "chuang",

        // sh
        "sha", "she", "shi", "shai", "shei", "shao", "shou", "shan", "shen", "shang", "sheng",
        "shu", "shua", "shuo", "shuai", "shui", "shuan", "shun", "shuang",

        // r
        "re", "ri", "rao", "rou", "ran", "ren", "rang", "reng", "rong",
        "ru", "rua", "ruo", "rui", "ruan", "run",

        // z
        "za", "ze", "zi", "zai", "zei", "zao", "zou", "zan", "zen", "zang", "zeng", "zong",
        "zu", "zuo", "zui", "zuan", "zun",

        // c
        "ca", "ce", "ci", "cai", "cao", "cou", "can", "cen", "cang", "ceng", "cong",
        "cu", "cuo", "cui", "cuan", "cun",

        // s
        "sa", "se", "si", "sai", "sao", "sou", "san", "sen", "sang", "seng", "song",
        "su", "suo", "sui", "suan", "sun"
    };

    // High-frequency English words & tech terms that can coincidentally segment into valid Pinyin syllables.
    // These are allowed inside a sentence that also contains unambiguous Pinyin tokens (e.g. "women qu chifan"),
    // but cannot by themselves trigger Pinyin detection (e.g. "data", "demo", "menu", "banana", "women", "man can run").
    private static readonly HashSet<string> AmbiguousEnglishWords = new(StringComparer.OrdinalIgnoreCase)
    {
        "a", "o", "e", "ai", "an", "en", "er", "yo", "ya", "ha", "he", "me", "she", "you",
        "man", "men", "can", "fan", "pan", "ban", "ran", "tan", "van", "dan", "pen", "ten", "hen", "den", "ben",
        "bin", "pin", "sin", "tin", "win", "fun", "run", "sun", "gun", "bun", "nun", "pun",
        "die", "lie", "pie", "tie", "lou", "fou", "sou", "pou", "gou",
        "long", "hang", "bang", "gang", "fang", "pang", "rang", "sang", "tang", "ding", "ping", "ring", "sing",
        "song", "gong", "dong", "kong", "tong", "hong", "min", "lin", "jin", "xin", "qin", "ren", "wen", "gen",
        "ken", "zen", "han", "lan", "nan", "san", "wan", "yan", "zan", "chan", "shan",
        "data", "demo", "menu", "meta", "beta", "mama", "papa", "banana", "canada", "china",
        "panda", "santa", "manga", "mocha", "media", "julia", "made", "main", "women", "nano", "sudo",
        "api", "cli", "cpu", "gpu", "ram", "rom", "dom", "npm", "ssh", "sql", "url", "uri", "xml", "css",
        "html", "json", "yaml", "toml", "http", "https", "git", "bash", "code", "node", "java", "ruby",
        "rust", "perl", "test", "spec", "mock", "lint", "docs", "todo", "note", "memo", "info", "warn",
        "true", "false", "null", "void", "none", "auto", "mini", "midi", "maxi", "semi", "anti", "mono",
        "poly", "tele", "kilo", "mega", "giga", "tera", "pico", "cola", "sofa", "taco", "echo", "grep",
        "find", "diff", "curl", "wget", "make", "ping", "pong", "pass", "fail", "skip", "open", "save"
    };

    private static readonly char[] HardRejectChars =
    [
        '/', '\\', '_', '$', '#', '%', '^', '&', '*', '=', '+',
        '<', '>', '{', '}', '[', ']', '|', '~', '`', ';', ':', '@'
    ];

    public static PinyinDetectionResult Analyze(string? rawText, IEnumerable<string>? protectedTerms = null)
    {
        if (string.IsNullOrWhiteSpace(rawText))
        {
            return Reject("Empty input");
        }

        var trimmed = rawText.Trim();
        if (trimmed.Length < MinPinyinLetterCount)
        {
            return Reject("Input too short");
        }

        // Reject URLs, emails, paths, code operators, and CLI syntax.
        if (trimmed.Contains("://", StringComparison.Ordinal) ||
            trimmed.StartsWith("www.", StringComparison.OrdinalIgnoreCase) ||
            trimmed.IndexOfAny(HardRejectChars) >= 0)
        {
            return Reject("Contains URL, path, or code symbols");
        }

        // Reject non-ASCII (e.g., already Chinese) or embedded digits.
        foreach (char c in trimmed)
        {
            if (c > 0x7F)
            {
                return Reject("Contains non-ASCII characters");
            }
            if (char.IsDigit(c))
            {
                return Reject("Contains digits");
            }
        }

        // Reject dot-connected tokens such as README.md, console.log, example.com.
        if (trimmed.Contains('.'))
        {
            return Reject("Contains dot notation or file extension");
        }

        // Reject ALL-CAPS input (e.g. README, SELECT FROM).
        bool hasAnyLetter = false;
        bool hasLowerLetter = false;
        foreach (char c in trimmed)
        {
            if (char.IsLetter(c))
            {
                hasAnyLetter = true;
                if (char.IsLower(c))
                {
                    hasLowerLetter = true;
                    break;
                }
            }
        }

        if (!hasAnyLetter || !hasLowerLetter)
        {
            return Reject("No lowercase letters");
        }

        HashSet<string>? protectedSet = null;
        if (protectedTerms != null)
        {
            protectedSet = new HashSet<string>(
                protectedTerms.Where(t => !string.IsNullOrWhiteSpace(t)).Select(t => t.Trim()),
                StringComparer.OrdinalIgnoreCase);
        }

        var tokens = trimmed.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (tokens.Length == 0)
        {
            return Reject("No tokens");
        }

        var allSyllables = new List<string>();
        int totalLetterCount = 0;
        int pinyinLetterCount = 0;
        int unambiguousPinyinTokenCount = 0;

        for (int tIdx = 0; tIdx < tokens.Length; tIdx++)
        {
            var token = tokens[tIdx];

            // Reject CLI flags or hyphenated identifiers.
            if (token.StartsWith('-') || token.Contains('-'))
            {
                return Reject($"Contains hyphenated/CLI token: {token}");
            }

            int tokenLetters = CountLetters(token);
            totalLetterCount += tokenLetters;

            // Protected terms are allowed in mixed sentences, but do not contribute Pinyin syllables.
            if (protectedSet != null && protectedSet.Contains(token))
            {
                continue;
            }

            // Reject camelCase or PascalCase code identifiers (e.g. useState, MyClass).
            // Only allow sentence-initial capitalization (first token, first char uppercase, rest lowercase).
            if (IsCamelOrCodeCasing(token, allowInitialCapital: tIdx == 0))
            {
                return Reject($"Code-style casing detected: {token}");
            }

            // Handle apostrophe-separated pinyin (e.g. xi'an), rejecting English contractions or invalid placements.
            var parts = token.Split('\'');
            if (parts.Length > 1)
            {
                if (parts.Any(p => p.Length == 0))
                {
                    return Reject($"Invalid apostrophe placement: {token}");
                }
            }

            var tokenSyllables = new List<string>();
            foreach (var part in parts)
            {
                if (!IsAllAsciiLetters(part))
                {
                    return Reject($"Non-letter token: {token}");
                }

                var lowerPart = part.ToLowerInvariant();
                if (!TrySegmentSyllables(lowerPart, out var partSyllables))
                {
                    return Reject($"Not valid Pinyin: {token}");
                }

                tokenSyllables.AddRange(partSyllables);
            }

            allSyllables.AddRange(tokenSyllables);
            pinyinLetterCount += tokenLetters;

            if (!AmbiguousEnglishWords.Contains(token))
            {
                unambiguousPinyinTokenCount++;
            }
        }

        if (totalLetterCount == 0 || allSyllables.Count < MinSyllableCount)
        {
            return new PinyinDetectionResult
            {
                IsHighConfidencePinyin = false,
                SyllableCount = allSyllables.Count,
                PinyinCoverage = totalLetterCount > 0 ? (double)pinyinLetterCount / totalLetterCount : 0,
                Syllables = allSyllables,
                Reason = "Insufficient Pinyin syllables"
            };
        }

        if (pinyinLetterCount < MinPinyinLetterCount)
        {
            return new PinyinDetectionResult
            {
                IsHighConfidencePinyin = false,
                SyllableCount = allSyllables.Count,
                PinyinCoverage = (double)pinyinLetterCount / totalLetterCount,
                Syllables = allSyllables,
                Reason = "Insufficient Pinyin character length"
            };
        }

        if (unambiguousPinyinTokenCount == 0)
        {
            return new PinyinDetectionResult
            {
                IsHighConfidencePinyin = false,
                SyllableCount = allSyllables.Count,
                PinyinCoverage = (double)pinyinLetterCount / totalLetterCount,
                Syllables = allSyllables,
                Reason = "All tokens are common English or protected words"
            };
        }

        double coverage = (double)pinyinLetterCount / totalLetterCount;
        bool highConfidence = coverage >= MinOverallPinyinCoverage;

        return new PinyinDetectionResult
        {
            IsHighConfidencePinyin = highConfidence,
            SyllableCount = allSyllables.Count,
            PinyinCoverage = coverage,
            Syllables = allSyllables,
            Reason = highConfidence ? "High-confidence Pinyin" : "Pinyin coverage below threshold"
        };
    }

    private static bool TrySegmentSyllables(string lowerWord, out List<string> syllables)
    {
        int n = lowerWord.Length;
        // DP minimizing (syllableCount, singleLetterPenalty)
        var bestCount = new int[n + 1];
        var bestPenalty = new int[n + 1];
        var prevIndex = new int[n + 1];
        Array.Fill(bestCount, int.MaxValue);
        Array.Fill(bestPenalty, int.MaxValue);
        Array.Fill(prevIndex, -1);

        bestCount[0] = 0;
        bestPenalty[0] = 0;

        for (int i = 0; i < n; i++)
        {
            if (bestCount[i] == int.MaxValue) continue;

            // Longest valid Mandarin Pinyin syllable is 6 letters (e.g. "zhuang", "chuang", "shuang").
            int maxLen = Math.Min(6, n - i);
            for (int len = 1; len <= maxLen; len++)
            {
                var candidate = lowerWord.Substring(i, len);
                if (!ValidSyllables.Contains(candidate)) continue;

                int newCount = bestCount[i] + 1;
                int newPenalty = bestPenalty[i] + (len == 1 ? 1 : 0);
                int next = i + len;

                if (newCount < bestCount[next] ||
                    (newCount == bestCount[next] && newPenalty < bestPenalty[next]))
                {
                    bestCount[next] = newCount;
                    bestPenalty[next] = newPenalty;
                    prevIndex[next] = i;
                }
            }
        }

        if (bestCount[n] == int.MaxValue)
        {
            syllables = [];
            return false;
        }

        syllables = new List<string>(bestCount[n]);
        int cursor = n;
        while (cursor > 0)
        {
            int start = prevIndex[cursor];
            syllables.Add(lowerWord.Substring(start, cursor - start));
            cursor = start;
        }
        syllables.Reverse();
        return true;
    }

    private static bool IsCamelOrCodeCasing(string token, bool allowInitialCapital)
    {
        for (int i = 0; i < token.Length; i++)
        {
            char c = token[i];
            if (char.IsUpper(c))
            {
                if (i > 0)
                {
                    return true;
                }
                if (!allowInitialCapital)
                {
                    return true;
                }
            }
        }
        return false;
    }

    private static bool IsAllAsciiLetters(string s)
    {
        if (s.Length == 0) return false;
        foreach (char c in s)
        {
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')))
            {
                return false;
            }
        }
        return true;
    }

    private static int CountLetters(string s)
    {
        int count = 0;
        foreach (char c in s)
        {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))
            {
                count++;
            }
        }
        return count;
    }

    private static PinyinDetectionResult Reject(string reason) => new()
    {
        IsHighConfidencePinyin = false,
        SyllableCount = 0,
        PinyinCoverage = 0,
        Syllables = [],
        Reason = reason
    };
}
