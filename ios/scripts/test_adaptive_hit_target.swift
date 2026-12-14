import CoreGraphics
import Darwin
import Foundation

// MARK: - Minimal Test Harness

private var passedTests = 0
private var failedTests = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    if condition() {
        passedTests += 1
    } else {
        failedTests += 1
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
    }
}

func makeQWERTYGeometries(canvasWidth: CGFloat = 390) -> [AdaptiveLetterKeyGeometry] {
    let sidePad: CGFloat = 7.0
    let hGap: CGFloat = 6.7
    let keyH: CGFloat = 43.0
    let rowSpacing: CGFloat = 11.0
    let unitW = (canvasWidth - sidePad * 2 - hGap * 9) / 10.0

    let row1: [Character] = Array("qwertyuiop")
    let row2: [Character] = Array("asdfghjkl")
    let row3: [Character] = Array("zxcvbnm")

    var list: [AdaptiveLetterKeyGeometry] = []
    var idx = 0

    for (i, ch) in row1.enumerated() {
        let frame = CGRect(x: sidePad + CGFloat(i) * (unitW + hGap), y: 10, width: unitW, height: keyH)
        list.append(AdaptiveLetterKeyGeometry(index: idx, char: ch, frame: frame))
        idx += 1
    }
    let r1Inset = sidePad + (unitW + hGap) * 0.5
    for (i, ch) in row2.enumerated() {
        let frame = CGRect(x: r1Inset + CGFloat(i) * (unitW + hGap), y: 10 + keyH + rowSpacing, width: unitW, height: keyH)
        list.append(AdaptiveLetterKeyGeometry(index: idx, char: ch, frame: frame))
        idx += 1
    }
    let sevenSpan = unitW * 7 + hGap * 6
    let modGap: CGFloat = 14.7
    let modW = max(40, (canvasWidth - sidePad * 2 - sevenSpan - modGap * 2) * 0.5)
    let r2StartX = sidePad + modW + modGap
    for (i, ch) in row3.enumerated() {
        let frame = CGRect(x: r2StartX + CGFloat(i) * (unitW + hGap), y: 10 + (keyH + rowSpacing) * 2, width: unitW, height: keyH)
        list.append(AdaptiveLetterKeyGeometry(index: idx, char: ch, frame: frame))
        idx += 1
    }
    return list
}

func makeProbs(boosted: [Character: Float]) -> [Float] {
    var vec = Array(repeating: Float(0.008), count: 26)
    for (ch, val) in boosted {
        if let s = ch.unicodeScalars.first, s.value >= 97 && s.value <= 122 {
            vec[Int(s.value - 97)] = val
        }
    }
    let sum = vec.reduce(0, +)
    return vec.map { $0 / sum }
}

func tempStorageURL(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("typeflow_adaptive_tests_\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("\(name).json")
}

@main
struct AdaptiveHitTargetTests {
    static func main() {
        runAllTests()
    }
}

private func runAllTests() {
// MARK: - 1. Anchor Safe Core Lock

do {
    let url = tempStorageURL("test_anchor")
    try? FileManager.default.removeItem(at: url)
    let engine = AdaptiveHitTargetEngine(storageURL: url)
    let keys = makeQWERTYGeometries()
    let keyG = keys.first { $0.char == "g" }!
    let probs = makeProbs(boosted: ["h": 0.90])

    // Tap dead-center inside G's Anchor even though neighbor H has 90% probability
    let centerPt = CGPoint(x: keyG.frame.midX, y: keyG.frame.midY)
    let res = engine.resolveLetterHit(
        point: centerPt,
        keys: keys,
        canvasWidth: 390,
        nextLetterProbs: probs,
        confidence: 0.95,
        timestamp: 10.0,
        contextSignature: "zh:z"
    )
    expect(res != nil, "Anchor hit should return a resolution")
    expect(res?.char == "g", "Anchor safe core must lock 'g', got '\(res?.char ?? "?")'")
    expect(res?.wasDynamicOverride == false, "Anchor hit must never be marked as dynamic override")
    expect(res?.wasInsideAnchor == true, "Anchor hit must set wasInsideAnchor = true")
}

// MARK: - 2. Edge Expansion Rescue & Max Shift Guard

do {
    let url = tempStorageURL("test_edge")
    try? FileManager.default.removeItem(at: url)
    let engine = AdaptiveHitTargetEngine(storageURL: url)
    let keys = makeQWERTYGeometries()
    let keyG = keys.first { $0.char == "g" }!
    let keyH = keys.first { $0.char == "h" }!
    let probs = makeProbs(boosted: ["h": 0.88])

    // Tap right outer edge of G (outside G's anchor, near gap to H)
    let edgePt = CGPoint(x: keyG.frame.maxX - 1.0, y: keyG.frame.midY)
    let res = engine.resolveLetterHit(
        point: edgePt,
        keys: keys,
        canvasWidth: 390,
        nextLetterProbs: probs,
        confidence: 0.95,
        timestamp: 10.0,
        contextSignature: "zh:z"
    )
    expect(res?.char == "h", "Edge tap near H with high P(h) should rescue to 'h', got '\(res?.char ?? "?")'")
    expect(res?.geometricChar == "g", "Geometric baseline should still be 'g'")
    expect(res?.wasDynamicOverride == true, "Rescue should set wasDynamicOverride = true")

    // Tap far left edge of G (far beyond H's maxShiftRatio): must NOT jump to H
    let farLeftPt = CGPoint(x: keyG.frame.minX + 1.0, y: keyG.frame.midY)
    let farRes = engine.resolveLetterHit(
        point: farLeftPt,
        keys: keys,
        canvasWidth: 390,
        nextLetterProbs: probs,
        confidence: 0.95,
        timestamp: 10.1,
        contextSignature: "zh:z"
    )
    expect(farRes?.char != "h", "Far edge beyond maxShiftRatio must NOT jump to H (dist to H: \(keyH.frame.minX - farLeftPt.x))")
}

// MARK: - 3. Modifier / Function Key Isolation (Distance & Neighborhood Guard)

do {
    let url = tempStorageURL("test_isolation")
    try? FileManager.default.removeItem(at: url)
    let engine = AdaptiveHitTargetEngine(storageURL: url)
    let keys = makeQWERTYGeometries()
    let keyZ = keys.first { $0.char == "z" }!
    let probs = makeProbs(boosted: ["p": 0.95])

    // Tap on Z's outer edge with P(p)=0.95 (far away across keyboard) — P must never steal from Z
    let zEdge = CGPoint(x: keyZ.frame.minX + 1.0, y: keyZ.frame.midY)
    let res = engine.resolveLetterHit(
        point: zEdge,
        keys: keys,
        canvasWidth: 390,
        nextLetterProbs: probs,
        confidence: 1.0,
        timestamp: 20.0,
        contextSignature: "zh:a"
    )
    expect(res?.char == "z", "Distant key 'p' must never hijack 'z', got '\(res?.char ?? "?")'")
    expect(res?.wasDynamicOverride == false, "Non-neighbor must not cause dynamic override")
}

// MARK: - 4. Override Undo Temporary Suppression & Fast Backoff (undoRate > 5%)

do {
    let url = tempStorageURL("test_backoff")
    try? FileManager.default.removeItem(at: url)
    let engine = AdaptiveHitTargetEngine(storageURL: url)
    let keys = makeQWERTYGeometries()
    let keyG = keys.first { $0.char == "g" }!
    let probs = makeProbs(boosted: ["h": 0.88])
    let edgePt = CGPoint(x: keyG.frame.maxX - 1.0, y: keyG.frame.midY)

    let initialParams = engine.currentParameters(canvasWidth: 390)

    // Trigger 14 cycles of: dynamic override (g -> h) -> backspace -> immediate retype of g
    var ts: TimeInterval = 100.0
    for cycle in 0..<14 {
        let ctx = "zh:z\(cycle)"
        let r1 = engine.resolveLetterHit(
            point: edgePt,
            keys: keys,
            canvasWidth: 390,
            nextLetterProbs: probs,
            confidence: 0.95,
            timestamp: ts,
            contextSignature: ctx
        )!
        if cycle == 0 {
            expect(r1.wasDynamicOverride && r1.char == "h", "Initial edge tap should override to 'h'")
        }
        engine.recordPendingKeystroke(r1, nextLetterProbs: probs, contextSignature: ctx, canvasWidth: 390)
        ts += 0.12

        // User hits backspace and retypes at the exact same spot
        engine.recordBackspace(contextSignatureAfterDelete: ctx, timestamp: ts, canvasWidth: 390)
        ts += 0.12

        let r2 = engine.resolveLetterHit(
            point: edgePt,
            keys: keys,
            canvasWidth: 390,
            nextLetterProbs: probs,
            confidence: 0.95,
            timestamp: ts,
            contextSignature: ctx
        )!
        if cycle == 0 {
            expect(r2.char == "g" && !r2.wasDynamicOverride, "Temporary suppression must force geometric 'g' after undo, got '\(r2.char)'")
        }
        engine.recordPendingKeystroke(r2, nextLetterProbs: probs, contextSignature: ctx, canvasWidth: 390)
        engine.discardPendingBuffer()
        ts += 0.15
    }

    let afterParams = engine.currentParameters(canvasWidth: 390)
    expect(afterParams.lambdaBase < initialParams.lambdaBase, "Fast backoff must reduce lambdaBase (\(initialParams.lambdaBase) -> \(afterParams.lambdaBase))")
    expect(afterParams.maxShiftRatio <= initialParams.maxShiftRatio, "Fast backoff must tighten maxShiftRatio")
    expect(afterParams.anchorRatio >= initialParams.anchorRatio, "Fast backoff must enlarge anchorRatio")
}

// MARK: - 5. Missed Rescue Slow Ramp (undoRate < 2% && missRate > 6%)

do {
    let url = tempStorageURL("test_ramp")
    try? FileManager.default.removeItem(at: url)
    let engine = AdaptiveHitTargetEngine(storageURL: url)
    let keys = makeQWERTYGeometries()
    let keyG = keys.first { $0.char == "g" }!
    let keyH = keys.first { $0.char == "h" }!
    let probs = makeProbs(boosted: ["h": 0.80])

    let initialParams = engine.currentParameters(canvasWidth: 390)
    var ts: TimeInterval = 200.0

    // Seed 14 missed-rescue events: user hits G edge (not overridden), deletes it, immediately presses neighbor H
    for cycle in 0..<14 {
        let ctx = "zh:m\(cycle)"
        let missedG = AdaptiveHitResolution(
            keyIndex: keyG.index,
            char: "g",
            geometricChar: "g",
            wasDynamicOverride: false,
            touchPoint: CGPoint(x: keyG.frame.maxX - 1.0, y: keyG.frame.midY),
            keyFrame: keyG.frame,
            geometricProb: probs[6],
            chosenProb: probs[6],
            timestamp: ts,
            wasInsideAnchor: false
        )
        engine.recordPendingKeystroke(missedG, nextLetterProbs: probs, contextSignature: ctx, canvasWidth: 390)
        ts += 0.10
        engine.recordBackspace(contextSignatureAfterDelete: ctx, timestamp: ts, canvasWidth: 390)
        ts += 0.15
        let retypeH = AdaptiveHitResolution(
            keyIndex: keyH.index,
            char: "h",
            geometricChar: "h",
            wasDynamicOverride: false,
            touchPoint: CGPoint(x: keyH.frame.midX, y: keyH.frame.midY),
            keyFrame: keyH.frame,
            geometricProb: probs[7],
            chosenProb: probs[7],
            timestamp: ts,
            wasInsideAnchor: true
        )
        engine.recordPendingKeystroke(retypeH, nextLetterProbs: probs, contextSignature: ctx, canvasWidth: 390)
        engine.discardPendingBuffer()
        if cycle == 10 {
            expect(engine.currentParameters(canvasWidth: 390).lambdaBase == initialParams.lambdaBase,
                   "11 boundary events must not trigger tuning")
        } else if cycle == 11 {
            expect(engine.currentParameters(canvasWidth: 390).lambdaBase > initialParams.lambdaBase,
                   "12 missed rescues should trigger tuning")
        }
        ts += 0.15
    }

    engine.endSession()
    let afterParams = engine.currentParameters(canvasWidth: 390)
    expect(afterParams.lambdaBase > initialParams.lambdaBase, "Slow ramp must increase lambdaBase (\(initialParams.lambdaBase) -> \(afterParams.lambdaBase))")
    expect(afterParams.maxShiftRatio >= initialParams.maxShiftRatio, "Slow ramp must gently relax maxShiftRatio")
    expect(afterParams.anchorRatio <= initialParams.anchorRatio, "Slow ramp must gently shrink anchorRatio")
}

// MARK: - 6. Two-Level Hierarchical MAP Convergence, Clamping, Persistence & Reset

do {
    let url = tempStorageURL("test_map")
    try? FileManager.default.removeItem(at: url)
    let engine = AdaptiveHitTargetEngine(storageURL: url)
    let keys = makeQWERTYGeometries()
    let keyS = keys.first { $0.char == "s" }! // cluster: leftLower
    let keyV = keys.first { $0.char == "v" }! // same cluster: leftLower (zero direct samples)
    let uniform = makeProbs(boosted: [:])

    // Feed 120 clean commits on 's' biased +3.0pt to the right
    for i in 0..<120 {
        let pt = CGPoint(x: keyS.frame.midX + 3.0, y: keyS.frame.midY - 1.2)
        let res = AdaptiveHitResolution(
            keyIndex: keyS.index,
            char: "s",
            geometricChar: "s",
            wasDynamicOverride: false,
            touchPoint: pt,
            keyFrame: keyS.frame,
            geometricProb: uniform[18],
            chosenProb: uniform[18],
            timestamp: 300.0 + Double(i) * 0.1,
            wasInsideAnchor: true
        )
        engine.recordPendingKeystroke(res, nextLetterProbs: uniform, contextSignature: "zh:", canvasWidth: 390)
        engine.recordConfirmedCommit(consumedLetterCount: 1, canvasWidth: 390)
    }

    // Feed extreme outlier (> 0.65 * keyW) that must be rejected
    let outlierRes = AdaptiveHitResolution(
        keyIndex: keyS.index,
        char: "s",
        geometricChar: "s",
        wasDynamicOverride: false,
        touchPoint: CGPoint(x: keyS.frame.midX + keyS.frame.width * 0.9, y: keyS.frame.midY),
        keyFrame: keyS.frame,
        geometricProb: uniform[18],
        chosenProb: uniform[18],
        timestamp: 400.0,
        wasInsideAnchor: false
    )
    engine.recordPendingKeystroke(outlierRes, nextLetterProbs: uniform, contextSignature: "zh:", canvasWidth: 390)
    engine.recordConfirmedCommit(consumedLetterCount: 1, canvasWidth: 390)

    let snap = engine.snapshot(canvasWidth: 390)
    expect(snap.cleanSampleCount == 120, "Outlier should be rejected; expected 120 clean samples, got \(snap.cleanSampleCount)")

    let sOffset = engine.effectiveCenterOffset(for: "s", keySize: keyS.frame.size, canvasWidth: 390)
    let vOffset = engine.effectiveCenterOffset(for: "v", keySize: keyV.frame.size, canvasWidth: 390)
    let maxMeanX = min(4.5, 0.14 * Double(keyS.frame.width))
    expect(sOffset.x > 1.5 && Double(sOffset.x) <= maxMeanX + 1e-6, "Key 's' MAP meanX should converge right & stay clamped: \(sOffset.x)")
    expect(vOffset.x > 1.0, "Sibling key 'v' in leftLower cluster must inherit positive backoff offset: \(vOffset.x)")

    // Persist and reload into a fresh engine instance
    engine.endSession()
    let reloaded = AdaptiveHitTargetEngine(storageURL: url)
    let reloadedSnap = reloaded.snapshot(canvasWidth: 390)
    expect(reloadedSnap.cleanSampleCount == 120, "Reloaded engine should preserve cleanSampleCount = 120")

    // Reset calibration
    reloaded.resetCalibration()
    let resetSnap = reloaded.snapshot(canvasWidth: 390)
    expect(resetSnap.cleanSampleCount == 0, "Reset must clear cleanSampleCount")
    expect(abs(resetSnap.lambdaBase - AdaptiveHitTargetEngine.defaultLambdaBase) < 1e-6, "Reset must restore default lambdaBase")
}

// MARK: - Automatic checkpoints and shared-container reset

do {
    let url = tempStorageURL("test_checkpoint")
    try? FileManager.default.removeItem(at: url)
    let keyboard = AdaptiveHitTargetEngine(storageURL: url)
    let app = AdaptiveHitTargetEngine(storageURL: url)
    let keys = makeQWERTYGeometries()
    let key = keys[0]
    let probs = makeProbs(boosted: [:])
    func commit(_ engine: AdaptiveHitTargetEngine) {
        let resolution = engine.resolveLetterHit(
            point: CGPoint(x: key.frame.midX, y: key.frame.midY), keys: keys,
            canvasWidth: 390, nextLetterProbs: probs, confidence: 0.9,
            timestamp: 1, contextSignature: "zh:"
        )!
        engine.recordPendingKeystroke(resolution, nextLetterProbs: probs, contextSignature: "zh:", canvasWidth: 390)
        engine.recordConfirmedCommit(canvasWidth: 390)
    }

    for _ in 0..<16 { commit(keyboard) }
    let deadline = Date().addingTimeInterval(3)
    while app.snapshot().cleanSampleCount != 16 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    let saved = app.snapshot()
    expect(saved.cleanSampleCount == 16, "Active keyboard must checkpoint without ending the session")
    expect(saved.windowEventCount == 0 && saved.lambdaBase == AdaptiveHitTargetEngine.defaultLambdaBase,
           "Clean taps alone must not count as boundary events or change parameters")

    commit(keyboard)
    app.resetCalibration()
    keyboard.flushPersistence()
    expect(keyboard.snapshot().cleanSampleCount == 0, "Keyboard must adopt an external reset")
    expect(AdaptiveHitTargetEngine(storageURL: url).snapshot().cleanSampleCount == 0,
           "A pending keyboard save must not resurrect reset samples")
    commit(keyboard)
    keyboard.flushPersistence()
    expect(app.snapshot().cleanSampleCount == 1, "New samples must persist after reset")
    app.resetCalibration()
    keyboard.flushPersistence()
    commit(keyboard)
    keyboard.endSession()
    expect(app.snapshot().cleanSampleCount == 1, "A clean keyboard must notice reset before first new input")

    let fd = open(url.appendingPathExtension("lock").path, O_RDWR)
    expect(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "Simulated writer must own the lock")
    commit(keyboard)
    keyboard.flushPersistence()
    expect(!app.resetCalibration(), "A competing reset must report a busy file")
    expect(app.snapshot().cleanSampleCount == 1, "Busy file must remain unchanged")
    close(fd)
    let retryDeadline = Date().addingTimeInterval(3)
    while app.snapshot().cleanSampleCount != 2 && Date() < retryDeadline { Thread.sleep(forTimeInterval: 0.02) }
    expect(app.snapshot().cleanSampleCount == 2, "Keyboard must retry after the lock is released")

    let ramp = AdaptiveHitTargetEngine(storageURL: tempStorageURL("test_ramp"))
    let before = ramp.snapshot()
    commit(ramp)
    expect(ramp.snapshot().lambdaBase == before.lambdaBase, "Ordinary commits must not replay prior tuning")
}

// MARK: - 7. LocalPinyinEngine Next-Letter Prediction (Quanpin / Flypy Shuangpin / English)

do {
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let resDir = cwd.appendingPathComponent("ios/Shared/Resources")
    LocalPinyinEngine.shared.loadFromResourceDirectory(resDir)

    func idx(_ ch: Character) -> Int { Int(ch.unicodeScalars.first!.value - 97) }

    // 7a. Quanpin after "zh": vowels (a/e/i/o/u) must strongly dominate impossible consonants (p/q/x)
    let zhPred = LocalPinyinEngine.shared.predictNextLetterWeights(
        composing: "zh",
        isChineseMode: true,
        scheme: .quanpin,
        fuzzyOptions: .default
    )
    expect(zhPred.probs.count == 26, "Quanpin prediction must return 26 probabilities")
    expect(zhPred.confidence > 0.7, "Quanpin 'zh' confidence should be high, got \(zhPred.confidence)")
    let zhSum = zhPred.probs.reduce(0, +)
    expect(abs(zhSum - 1.0) < 0.01, "Probabilities must sum to 1.0, got \(zhSum)")
    expect(zhPred.probs.allSatisfy { $0 >= 0.0079 }, "All 26 probabilities must respect 0.008 floor")
    let zhVowels = zhPred.probs[idx("a")] + zhPred.probs[idx("e")] + zhPred.probs[idx("i")] + zhPred.probs[idx("o")] + zhPred.probs[idx("u")]
    let zhInvalid = zhPred.probs[idx("p")] + zhPred.probs[idx("q")] + zhPred.probs[idx("x")]
    expect(zhVowels > zhInvalid * 5.0, "After 'zh', vowels (\(zhVowels)) must strongly outweigh p/q/x (\(zhInvalid))")

    // 7b. Flypy Shuangpin: after odd-position initial 'j', valid finals ('i', 'u', 'm'=ian, 'n'=iao) beat invalid 'f' (en)
    let spFinalPred = LocalPinyinEngine.shared.predictNextLetterWeights(
        composing: "j",
        isChineseMode: true,
        scheme: .flypy,
        fuzzyOptions: .default
    )
    expect(spFinalPred.confidence > 0.85, "Flypy final-slot confidence should be high, got \(spFinalPred.confidence)")
    expect(spFinalPred.probs[idx("i")] > spFinalPred.probs[idx("f")] * 3.0, "Flypy 'j' + 'i' (ji) must beat invalid 'j' + 'f' (jen)")

    // 7c. Pure English mode: after "th", 'e' must strongly beat 'q'/'z'
    let enPred = LocalPinyinEngine.shared.predictNextLetterWeights(
        composing: "th",
        isChineseMode: false,
        scheme: .quanpin,
        fuzzyOptions: .default
    )
    expect(enPred.confidence > 0.7, "English 'th' confidence should be high, got \(enPred.confidence)")
    expect(enPred.probs[idx("e")] > enPred.probs[idx("q")] * 4.0, "English 'th' -> 'e' must strongly beat 'q'")
}

print("AdaptiveHitTargetEngine tests finished: \(passedTests) passed, \(failedTests) failed")
if failedTests > 0 {
    exit(1)
}
}
