#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc -module-cache-path "$work/cache" \
    ios/Shared/{BinaryDictStore,LocalLearningStore,TypeFlowConfig,LocalPinyinEngine,AdaptiveLearningTracker,TypingMetricsStore}.swift \
    Sources/TypeFlow/{LocalPrivacyRedactor,PersonalPinyinIndex}.swift \
    Tests/iOS/LearningRegression.swift -o "$work/learning"
cp ios/Shared/Resources/typeflow_{dict,bigram}.bin "$work"
"$work/learning" "$work"
