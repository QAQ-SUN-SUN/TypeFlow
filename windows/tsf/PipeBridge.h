#pragma once

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

namespace typeflow::tsf {

struct TransformResponse {
    bool ok = false;
    std::wstring text;
    std::vector<std::wstring> candidates;
    std::string requestId;
    int latencyMs = 0;
    bool timingTracked = false;
};

struct LocalReply {
    bool handled = false;
    std::wstring preedit, commit;
    bool watchTail = false;
    bool candidateUI = false;
    std::vector<std::wstring> candidates;
    int selection = 0;
    std::string signal;
    int predictionCount = 0;
    int caretBack = 0;
    bool autoSpace = false;
};

class PipeBridge final {
public:
    static bool QueryLocalMode(HWND focus, HWND service) noexcept;
    static int TakeCommand(HWND focus, HWND service, int64_t epoch, int64_t seq) noexcept;
    static LocalReply LocalKey(HWND focus, HWND service, int64_t epoch, int64_t seq, int key, bool afterDigit, RECT caret, int prevChar = 0, bool sentenceStart = false) noexcept;
#ifdef TYPEFLOW_TEST_PIPE
    static inline const wchar_t* kPipeName = nullptr; // isolated native test executable only
#else
    static constexpr wchar_t kPipeName[] = L"\\\\.\\pipe\\TypeFlow_TSF_IPC";
#endif

    // Non-blocking fuse check: returns true if TypeFlow.exe daemon pipe exists.
    // If WaitNamedPipeW(..., 0) fails with ERROR_FILE_NOT_FOUND (or access denied),
    // returns false so TSF degrades immediately to 100% pass-through.
    static bool IsDaemonAlive() noexcept;

    // Sends a one-way focus notification JSON line to TypeFlow.exe with short timeout.
    // Intended to be called from a background thread; failures are silently ignored.
    static void NotifyFocus(
        bool active,
        HWND focusHwnd,
        HWND msgHwnd,
        DWORD pid, int64_t sequence
    ) noexcept;

    // Connects to the Named Pipe on a background worker thread, sends a transform
    // request JSON line, and reads a single-line JSON response:
    // {"ok":true,"text":"...","candidates":[...],"requestId":"...","latencyMs":123}.
    // Returns TransformResponse with ok=false on timeout (default 8s), error, or daemon offline.
    static TransformResponse RequestTransform(
        const std::wstring& text,
        const std::string& action,
        HWND focusHwnd,
        int64_t triggerTimestamp,
        bool hasCaretRect = false,
        RECT caretRect = {},
        DWORD timeoutMs = 8000
    ) noexcept;

    static void SendTransformCommitAsync(const std::string& requestId, int64_t committedTimestamp) noexcept;

    // Sends a one-way candidate feedback JSON line to TypeFlow.exe with short timeout.
    // Intended to be called from a background thread; failures are silently ignored.
    static void SendFeedback(
        const std::string& requestId,
        const std::string& outcome,
        int selectedIndex,
        const std::wstring& original,
        const std::wstring& rejected,
        const std::wstring& accepted
    ) noexcept;

    // Sends a one-way HUD state synchronization JSON line ("select" or "hide").
    // Intended to be called from a background thread; failures are silently ignored.
    static void NotifyHudState(
        const std::string& action,
        int selectedIndex = -1
    ) noexcept;
};

} // namespace typeflow::tsf
