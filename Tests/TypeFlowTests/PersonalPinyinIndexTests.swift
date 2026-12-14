import Foundation
import Testing
@testable import TypeFlow

struct PersonalPinyinIndexTests {
    @Test func wholeSyllablesOrInitialsOnly() {
        var index = PersonalPinyinIndex()
        index.rebuild(["Wang Chu Qi": ["王楚淇": 2], "xi'an": ["西安": 3],
                       "abcdef": ["Swift": 4], "nihao": ["你好啊": 1]])
        for code in ["wcq", "wangcq", "wangchuq", "wangcqi", "wchuq", "wchuqi", "wcqi", "wangchuqi"] {
            #expect(index.matches(for: code) == ["王楚淇": 2])
        }
        for code in ["wq", "waqc", "wachuqi", "wangchq", "wcqu", "wcqq", "nho", "abc"] {
            #expect(index.matches(for: code).isEmpty)
        }
        #expect(index.matches(for: "xa") == ["西安": 3])
        #expect(index.matches(for: "xan") == ["西安": 3])
        #expect(index.matches(for: "abcdef") == ["Swift": 4])
        #expect(PersonalPinyinIndex.initials(code: "wang xyz qi", text: "王楚淇") == nil)
        #expect(PersonalPinyinIndex.initials(code: "xian", text: "西安") == "xa")
        #expect(PersonalPinyinIndex.initials(code: "womendejiating", text: "我们的家庭") == "wmdjt")
    }

    @Test func feedbackRequiresExactlyOneCompatibleReading() {
        var index = PersonalPinyinIndex()
        index.record(code: "cy", text: "朝阳", score: 7)
        #expect(index.matches(for: "chaoyang").isEmpty)
        index.record(code: "chaoyang", text: "朝阳", score: 0)
        #expect(index.matches(for: "chaoyang") == ["朝阳": 7])
        index.record(code: "zhaoyang", text: "朝阳", score: 1)
        #expect(index.matches(for: "zhaoyang") == ["朝阳": 1])
        index.rebuild(["changle": ["长乐": 2], "changyue": ["长乐": 1], "cl": ["长乐": 6]])
        #expect(index.matches(for: "changle") == ["长乐": 6])
        index.record(code: "chengle", text: "长乐", score: 3)
        #expect(index.matches(for: "changle") == ["长乐": 2])
        #expect(index.matches(for: "chengle") == ["长乐": 3])
        #expect(index.matches(for: "cl") == ["长乐": 6])
        index.record(code: "changl", text: "长乐", score: 4)
        #expect(index.matches(for: "changle") == ["长乐": 4])
        #expect(index.matches(for: "changyue") == ["长乐": 1])
    }

    @Test func contextRecallPreservesNativeIndicesAndPrivacy() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let ranker = LocalCandidateReranker(cacheURL: url)
        ranker.applySyncedBundle(version: 1,
            unigramBoost: ["wangchuqi": [["王楚淇", 12]], "wochuqu": [["我出去", 1.5]], "w": [["王", 0.5]]],
            contextBigrams: ["今天": [["我出去", 0.999], ["天气", 0.79]]])
        #expect(ranker.topNextTerms(after: "今天") == ["我出去"])
        let page = ["王", "我出去", "无处去"].enumerated().map {
            RimeCandidateItem(id: $0.offset, text: $0.element, comment: "")
        }
        #expect(ranker.suggestedPersonalTerms(forCode: "wcq", prevText: "今天") == ["我出去", "王楚淇"])
        let contextual = ranker.rerank(candidates: page, code: "wcq", prevText: "今天", recallLimit: 2)
        #expect(contextual.indexMap == [1, -2, 2, 0])
        #expect(contextual.items.map(\.text) == ["我出去", "王楚淇", "无处去", "王"])
        let noHistory = ranker.rerank(candidates: page, code: "wcq", prevText: "今天",
                                      personalized: false, recallLimit: 2)
        #expect(noHistory.indexMap == [1, 2, 0])
        #expect(NextWordPredictor.predict(after: "今天", reranker: ranker, personalized: false).first == "天气")
        #expect(ranker.rerank(candidates: [page[1], page[0]], code: "w", prevText: "", recallLimit: 2).indexMap == [0, 1])
        ranker.configureExclusions("wangchuqi")
        #expect(ranker.suggestedPersonalTerms(forCode: "wangcq").isEmpty)
        ranker.configureExclusions("")
        #expect(ranker.suggestedPersonalTerms(forCode: "wangcq") == ["王楚淇"])
        ranker.blockLocalTerm("我出去")
        #expect(ranker.rerank(candidates: page, code: "wcq", prevText: "今天",
                              personalized: false, recallLimit: 2).indexMap == [2, 0])
    }

    @Test func scopedCacheRebuildAndCodeSpecificBlock() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ranker = LocalCandidateReranker(cacheURL: folder.appendingPathComponent("learning-one.json"))
        ranker.recordLocalCommit(code: "xi'an", text: "西安", rank: 2, prevText: "")
        ranker.selectScope("two")
        #expect(ranker.suggestedPersonalTerms(forCode: "xa").isEmpty)
        ranker.selectScope("one")
        #expect(ranker.suggestedPersonalTerms(forCode: "xa") == ["西安"])
        ranker.applySyncedBundle(version: 1, unigramBoost: [:], contextBigrams: [:],
                                 tombstones: ["xa\t西安": Int(Date().timeIntervalSince1970)])
        #expect(ranker.suggestedPersonalTerms(forCode: "xa").isEmpty)
        #expect(ranker.suggestedPersonalTerms(forCode: "xan") == ["西安"])
    }
}
