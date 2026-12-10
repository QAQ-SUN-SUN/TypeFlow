#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

clang -std=c11 -Wall -Wextra -c "$ROOT_DIR/Sources/CRimeShim/rime_shim.c" \
  -I "$ROOT_DIR/Sources/CRimeShim/include" -o "$TEST_DIR/rime_shim.o"

swiftc -swift-version 5 -module-cache-path "$TEST_DIR/modules" \
  -I "$ROOT_DIR/Sources/CRimeShim/include" "$TEST_DIR/rime_shim.o" \
  "$ROOT_DIR/Sources/TypeFlow/"{ConfigStore,LocalCandidateReranker,LocalPrivacyRedactor,RimeEngine,TypingKeyPolicy,TypingLearningState}.swift \
  "$ROOT_DIR/Tests/TypingLearningStateTests.swift" -o "$TEST_DIR/typing-tests"

"$TEST_DIR/typing-tests"
