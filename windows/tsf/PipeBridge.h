#pragma once

#include <windows.h>

#include <string>

namespace typeflow::tsf {

class PipeBridge final {
public:
    static constexpr wchar_t kPipeName[] = L"\\\\.\\pipe\\TypeFlow_TSF_IPC";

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
        DWORD pid
    ) noexcept;

    // Connects to the Named Pipe on a background worker thread, sends a transform
    // request JSON line, and reads a single-line JSON response {"ok":true,"text":"..."}.
    // Returns empty string on timeout (default 8s), error, or daemon offline.
    static std::wstring RequestTransform(
        const std::wstring& text,
        const std::string& action,
        HWND focusHwnd,
        DWORD timeoutMs = 8000
    ) noexcept;
};

} // namespace typeflow::tsf
