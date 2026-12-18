#include "PipeBridge.h"
#include "ClassFactory.h"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <optional>
#include <string>
#include <thread>
#include <vector>

namespace typeflow::tsf {
namespace {

constexpr DWORD kNotifyConnectTimeoutMs = 150;
constexpr DWORD kNotifyWriteTimeoutMs = 250;
constexpr DWORD kTransformConnectTimeoutMs = 1500;
constexpr size_t kMaxResponseBytes = 256 * 1024;

class ScopedHandle final {
public:
    ScopedHandle() noexcept = default;
    explicit ScopedHandle(HANDLE handle) noexcept : m_handle(handle) {}
    ~ScopedHandle() noexcept { Reset(); }

    ScopedHandle(const ScopedHandle&) = delete;
    ScopedHandle& operator=(const ScopedHandle&) = delete;

    void Reset(HANDLE handle = nullptr) noexcept {
        if (m_handle != nullptr && m_handle != INVALID_HANDLE_VALUE) {
            CloseHandle(m_handle);
        }
        m_handle = handle;
    }

    HANDLE Get() const noexcept { return m_handle; }
    bool IsValid() const noexcept {
        return m_handle != nullptr && m_handle != INVALID_HANDLE_VALUE;
    }

private:
    HANDLE m_handle = nullptr;
};

std::string WideToUtf8(const std::wstring& wide) {
    if (wide.empty()) {
        return {};
    }
    const int needed = WideCharToMultiByte(
        CP_UTF8,
        0,
        wide.data(),
        static_cast<int>(wide.size()),
        nullptr,
        0,
        nullptr,
        nullptr
    );
    if (needed <= 0) {
        return {};
    }
    std::string utf8(static_cast<size_t>(needed), '\0');
    WideCharToMultiByte(
        CP_UTF8,
        0,
        wide.data(),
        static_cast<int>(wide.size()),
        utf8.data(),
        needed,
        nullptr,
        nullptr
    );
    return utf8;
}

std::wstring Utf8ToWide(const std::string& utf8) {
    if (utf8.empty()) {
        return {};
    }
    const int needed = MultiByteToWideChar(
        CP_UTF8,
        0,
        utf8.data(),
        static_cast<int>(utf8.size()),
        nullptr,
        0
    );
    if (needed <= 0) {
        return {};
    }
    std::wstring wide(static_cast<size_t>(needed), L'\0');
    MultiByteToWideChar(
        CP_UTF8,
        0,
        utf8.data(),
        static_cast<int>(utf8.size()),
        wide.data(),
        needed
    );
    return wide;
}

std::string EscapeJsonString(const std::string& input) {
    std::string out;
    out.reserve(input.size() + 8);
    out.push_back('"');
    for (unsigned char c : input) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8] = {};
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    out.push_back('"');
    return out;
}

void AppendUtf8CodePoint(std::string& out, uint32_t cp) {
    if (cp <= 0x7F) {
        out.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
        out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
        out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

struct ParsedTransformJson {
    bool ok = false;
    std::string text, commit;
    std::vector<std::string> candidates;
    std::string requestId;
    int latencyMs = 0;
    bool autoSpace = false, timingTracked = false, watchTail = false, candidateUI = false;
    int selection = 0;
    int command = -2;
    int predictionCount = 0;
    int caretBack = 0;
    std::string signal;
};

// Lightweight parser for transform response JSON:
// {"ok":true,"text":"...","candidates":[...],"requestId":"...","latencyMs":123}
class ResponseJsonParser final {
public:
    explicit ResponseJsonParser(const std::string& input) : m_input(input) {}

    bool ParseTransformResponse(ParsedTransformJson& out) {
        out = ParsedTransformJson{};

        SkipWhitespace();
        if (m_pos >= m_input.size() || m_input[m_pos] != '{') {
            return false;
        }
        ++m_pos;

        SkipWhitespace();
        if (m_pos < m_input.size() && m_input[m_pos] == '}') {
            ++m_pos;
            return true;
        }

        for (;;) {
            SkipWhitespace();
            const auto key = ParseString();
            if (!key.has_value()) {
                return false;
            }

            SkipWhitespace();
            if (m_pos >= m_input.size() || m_input[m_pos] != ':') {
                return false;
            }
            ++m_pos;
            SkipWhitespace();

            if (*key == "ok") {
                if (MatchLiteral("true")) {
                    out.ok = true;
                } else if (MatchLiteral("false")) {
                    out.ok = false;
                } else {
                    return false;
                }
            } else if (*key == "commit") {
                auto value = ParseString();
                if (!value) return false;
                out.commit = std::move(*value);
            } else if (*key == "text") {
                if (MatchLiteral("null")) {
                    out.text.clear();
                } else {
                    auto val = ParseString();
                    if (!val.has_value()) {
                        return false;
                    }
                    out.text = std::move(*val);
                }
            } else if (*key == "candidates") {
                if (MatchLiteral("null")) {
                    out.candidates.clear();
                } else if (!ParseStringArray(out.candidates)) {
                    return false;
                }
            } else if (*key == "requestId") {
                if (MatchLiteral("null")) {
                    out.requestId.clear();
                } else {
                    auto val = ParseString();
                    if (!val.has_value()) {
                        return false;
                    }
                    out.requestId = std::move(*val);
                }
            } else if (*key == "latencyMs") {
                if (MatchLiteral("null")) {
                    out.latencyMs = 0;
                } else if (!ParseInt(out.latencyMs)) {
                    return false;
                }
            } else if (*key == "candidateUI" && MatchLiteral("true")) {
                out.candidateUI = true;
            } else if (*key == "selection") {
                if (!ParseInt(out.selection)) return false;
            } else if (*key == "command") {
                if (!ParseInt(out.command)) return false;
            } else if (*key == "predictionCount") {
                if (!ParseInt(out.predictionCount)) return false;
            } else if (*key == "caretBack") {
                if (!ParseInt(out.caretBack)) return false;
            } else if (*key == "signal") {
                auto value = ParseString();
                if (!value) return false;
                out.signal = std::move(*value);
            } else if (*key == "autoSpace" && MatchLiteral("true")) {
                out.autoSpace = true;
            } else if (*key == "watchTail" && MatchLiteral("true")) {
                out.watchTail = true;
            } else if (*key == "timingTracked" && MatchLiteral("true")) {
                out.timingTracked = true;
            } else {
                if (!SkipValue(0)) {
                    return false;
                }
            }

            SkipWhitespace();
            if (m_pos < m_input.size() && m_input[m_pos] == ',') {
                ++m_pos;
                continue;
            }
            if (m_pos < m_input.size() && m_input[m_pos] == '}') {
                ++m_pos;
                return true;
            }
            return false;
        }
    }

private:
    static constexpr int kMaxDepth = 32;

    void SkipWhitespace() {
        while (m_pos < m_input.size() &&
               std::isspace(static_cast<unsigned char>(m_input[m_pos])) != 0) {
            ++m_pos;
        }
    }

    bool MatchLiteral(const char* lit) {
        size_t i = 0;
        while (lit[i] != '\0') {
            if (m_pos + i >= m_input.size() || m_input[m_pos + i] != lit[i]) {
                return false;
            }
            ++i;
        }
        m_pos += i;
        return true;
    }

    bool ParseHex4(uint32_t& out) {
        if (m_pos + 4 > m_input.size()) {
            return false;
        }
        uint32_t value = 0;
        for (int i = 0; i < 4; ++i) {
            const char c = m_input[m_pos++];
            value <<= 4;
            if (c >= '0' && c <= '9') {
                value |= static_cast<uint32_t>(c - '0');
            } else if (c >= 'a' && c <= 'f') {
                value |= static_cast<uint32_t>(c - 'a' + 10);
            } else if (c >= 'A' && c <= 'F') {
                value |= static_cast<uint32_t>(c - 'A' + 10);
            } else {
                return false;
            }
        }
        out = value;
        return true;
    }

    std::optional<std::string> ParseString() {
        if (m_pos >= m_input.size() || m_input[m_pos] != '"') {
            return std::nullopt;
        }
        ++m_pos;

        std::string out;
        while (m_pos < m_input.size()) {
            const char c = m_input[m_pos++];
            if (c == '"') {
                return out;
            }
            if (c == '\\') {
                if (m_pos >= m_input.size()) {
                    return std::nullopt;
                }
                const char esc = m_input[m_pos++];
                switch (esc) {
                    case '"':  out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/':  out.push_back('/'); break;
                    case 'b':  out.push_back('\b'); break;
                    case 'f':  out.push_back('\f'); break;
                    case 'n':  out.push_back('\n'); break;
                    case 'r':  out.push_back('\r'); break;
                    case 't':  out.push_back('\t'); break;
                    case 'u': {
                        uint32_t cp = 0;
                        if (!ParseHex4(cp)) {
                            return std::nullopt;
                        }
                        if (cp >= 0xD800 && cp <= 0xDBFF) {
                            if (m_pos + 2 <= m_input.size() &&
                                m_input[m_pos] == '\\' && m_input[m_pos + 1] == 'u') {
                                m_pos += 2;
                                uint32_t low = 0;
                                if (!ParseHex4(low) || low < 0xDC00 || low > 0xDFFF) {
                                    return std::nullopt;
                                }
                                cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                            }
                        }
                        AppendUtf8CodePoint(out, cp);
                        break;
                    }
                    default:
                        return std::nullopt;
                }
            } else {
                out.push_back(c);
            }
        }
        return std::nullopt;
    }

    bool ParseStringArray(std::vector<std::string>& out) {
        out.clear();
        if (m_pos >= m_input.size() || m_input[m_pos] != '[') {
            return false;
        }
        ++m_pos;

        SkipWhitespace();
        if (m_pos < m_input.size() && m_input[m_pos] == ']') {
            ++m_pos;
            return true;
        }

        for (;;) {
            SkipWhitespace();
            if (m_pos >= m_input.size()) {
                return false;
            }
            if (m_input[m_pos] == '"') {
                auto val = ParseString();
                if (!val.has_value()) {
                    return false;
                }
                if (!val->empty()) {
                    out.push_back(std::move(*val));
                }
            } else if (!SkipValue(1)) {
                return false;
            }

            SkipWhitespace();
            if (m_pos < m_input.size() && m_input[m_pos] == ',') {
                ++m_pos;
                continue;
            }
            if (m_pos < m_input.size() && m_input[m_pos] == ']') {
                ++m_pos;
                return true;
            }
            return false;
        }
    }

    bool ParseInt(int& out) {
        out = 0;
        SkipWhitespace();
        if (m_pos >= m_input.size()) {
            return false;
        }

        bool negative = false;
        if (m_input[m_pos] == '-') {
            negative = true;
            ++m_pos;
        }

        bool hasDigit = false;
        long long value = 0;
        while (m_pos < m_input.size() && std::isdigit(static_cast<unsigned char>(m_input[m_pos])) != 0) {
            hasDigit = true;
            const int digit = m_input[m_pos] - '0';
            if (value <= (std::numeric_limits<int>::max)() / 10) {
                value = value * 10 + digit;
            }
            ++m_pos;
        }

        if (m_pos < m_input.size() && m_input[m_pos] == '.') {
            ++m_pos;
            while (m_pos < m_input.size() && std::isdigit(static_cast<unsigned char>(m_input[m_pos])) != 0) {
                hasDigit = true;
                ++m_pos;
            }
        }
        if (m_pos < m_input.size() && (m_input[m_pos] == 'e' || m_input[m_pos] == 'E')) {
            ++m_pos;
            if (m_pos < m_input.size() && (m_input[m_pos] == '+' || m_input[m_pos] == '-')) {
                ++m_pos;
            }
            while (m_pos < m_input.size() && std::isdigit(static_cast<unsigned char>(m_input[m_pos])) != 0) {
                ++m_pos;
            }
        }

        if (!hasDigit) {
            return false;
        }

        if (negative) {
            value = -value;
        }
        if (value > (std::numeric_limits<int>::max)()) {
            out = (std::numeric_limits<int>::max)();
        } else if (value < (std::numeric_limits<int>::min)()) {
            out = (std::numeric_limits<int>::min)();
        } else {
            out = static_cast<int>(value);
        }
        return true;
    }

    bool SkipValue(int depth) {
        if (depth > kMaxDepth) {
            return false;
        }
        SkipWhitespace();
        if (m_pos >= m_input.size()) {
            return false;
        }
        const char c = m_input[m_pos];
        if (c == '"') {
            return ParseString().has_value();
        }
        if (c == '{') {
            ++m_pos;
            SkipWhitespace();
            if (m_pos < m_input.size() && m_input[m_pos] == '}') {
                ++m_pos;
                return true;
            }
            for (;;) {
                SkipWhitespace();
                if (!ParseString().has_value()) {
                    return false;
                }
                SkipWhitespace();
                if (m_pos >= m_input.size() || m_input[m_pos] != ':') {
                    return false;
                }
                ++m_pos;
                if (!SkipValue(depth + 1)) {
                    return false;
                }
                SkipWhitespace();
                if (m_pos < m_input.size() && m_input[m_pos] == ',') {
                    ++m_pos;
                    continue;
                }
                if (m_pos < m_input.size() && m_input[m_pos] == '}') {
                    ++m_pos;
                    return true;
                }
                return false;
            }
        }
        if (c == '[') {
            ++m_pos;
            SkipWhitespace();
            if (m_pos < m_input.size() && m_input[m_pos] == ']') {
                ++m_pos;
                return true;
            }
            for (;;) {
                if (!SkipValue(depth + 1)) {
                    return false;
                }
                SkipWhitespace();
                if (m_pos < m_input.size() && m_input[m_pos] == ',') {
                    ++m_pos;
                    continue;
                }
                if (m_pos < m_input.size() && m_input[m_pos] == ']') {
                    ++m_pos;
                    return true;
                }
                return false;
            }
        }
        if (MatchLiteral("true") || MatchLiteral("false") || MatchLiteral("null")) {
            return true;
        }
        if (c == '-' || std::isdigit(static_cast<unsigned char>(c)) != 0) {
            if (m_input[m_pos] == '-') {
                ++m_pos;
            }
            bool hasDigit = false;
            while (m_pos < m_input.size() && std::isdigit(static_cast<unsigned char>(m_input[m_pos])) != 0) {
                hasDigit = true;
                ++m_pos;
            }
            if (m_pos < m_input.size() && m_input[m_pos] == '.') {
                ++m_pos;
                while (m_pos < m_input.size() && std::isdigit(static_cast<unsigned char>(m_input[m_pos])) != 0) {
                    hasDigit = true;
                    ++m_pos;
                }
            }
            if (m_pos < m_input.size() && (m_input[m_pos] == 'e' || m_input[m_pos] == 'E')) {
                ++m_pos;
                if (m_pos < m_input.size() && (m_input[m_pos] == '+' || m_input[m_pos] == '-')) {
                    ++m_pos;
                }
                while (m_pos < m_input.size() && std::isdigit(static_cast<unsigned char>(m_input[m_pos])) != 0) {
                    ++m_pos;
                }
            }
            return hasDigit;
        }
        return false;
    }

    const std::string& m_input;
    size_t m_pos = 0;
};

DWORD RemainingMs(ULONGLONG deadline) noexcept {
    const ULONGLONG now = GetTickCount64();
    if (now >= deadline) {
        return 0;
    }
    const ULONGLONG diff = deadline - now;
    return diff > MAXDWORD ? MAXDWORD : static_cast<DWORD>(diff);
}

ScopedHandle ConnectPipeWithTimeout(DWORD timeoutMs) noexcept {
    const ULONGLONG deadline = GetTickCount64() + timeoutMs;

    for (;;) {
        HANDLE hPipe = CreateFileW(
            PipeBridge::kPipeName,
            GENERIC_READ | GENERIC_WRITE,
            0,
            nullptr,
            OPEN_EXISTING,
            FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
            nullptr
        );
        if (hPipe != INVALID_HANDLE_VALUE) {
            return ScopedHandle(hPipe);
        }

        const DWORD err = GetLastError();
        if (err != ERROR_PIPE_BUSY) {
            return {};
        }

        const DWORD waitMs = RemainingMs(deadline);
        if (waitMs == 0) {
            return {};
        }
        if (!WaitNamedPipeW(PipeBridge::kPipeName, waitMs)) {
            return {};
        }
    }
}

bool WriteAllOverlapped(HANDLE hPipe, const std::string& data, ULONGLONG deadline) noexcept {
    ScopedHandle hEvent(CreateEventW(nullptr, TRUE, FALSE, nullptr));
    if (!hEvent.IsValid()) {
        return false;
    }

    size_t offset = 0;
    while (offset < data.size()) {
        const DWORD waitMs = RemainingMs(deadline);
        if (waitMs == 0) {
            return false;
        }

        ResetEvent(hEvent.Get());
        OVERLAPPED ov{};
        ov.hEvent = hEvent.Get();

        const DWORD toWrite = static_cast<DWORD>(
            std::min<size_t>(data.size() - offset, 64 * 1024)
        );
        DWORD written = 0;
        const BOOL ok = WriteFile(hPipe, data.data() + offset, toWrite, &written, &ov);
        if (!ok) {
            const DWORD err = GetLastError();
            if (err != ERROR_IO_PENDING) {
                return false;
            }
            const DWORD waitRes = WaitForSingleObject(hEvent.Get(), waitMs);
            if (waitRes != WAIT_OBJECT_0) {
                CancelIoEx(hPipe, &ov);
                DWORD dummy = 0;
                GetOverlappedResult(hPipe, &ov, &dummy, TRUE);
                return false;
            }
            if (!GetOverlappedResult(hPipe, &ov, &written, FALSE)) {
                return false;
            }
        }
        if (written == 0) {
            return false;
        }
        offset += written;
    }

    return true;
}

bool ReadLineOverlapped(HANDLE hPipe, std::string& outLine, ULONGLONG deadline) {
    outLine.clear();
    ScopedHandle hEvent(CreateEventW(nullptr, TRUE, FALSE, nullptr));
    if (!hEvent.IsValid()) {
        return false;
    }

    char chunk[1024] = {};
    while (outLine.size() < kMaxResponseBytes) {
        const DWORD waitMs = RemainingMs(deadline);
        if (waitMs == 0) {
            return false;
        }

        ResetEvent(hEvent.Get());
        OVERLAPPED ov{};
        ov.hEvent = hEvent.Get();

        DWORD bytesRead = 0;
        const BOOL ok = ReadFile(hPipe, chunk, sizeof(chunk), &bytesRead, &ov);
        if (!ok) {
            const DWORD err = GetLastError();
            if (err == ERROR_IO_PENDING) {
                const DWORD waitRes = WaitForSingleObject(hEvent.Get(), waitMs);
                if (waitRes != WAIT_OBJECT_0) {
                    CancelIoEx(hPipe, &ov);
                    DWORD dummy = 0;
                    GetOverlappedResult(hPipe, &ov, &dummy, TRUE);
                    return false;
                }
                if (!GetOverlappedResult(hPipe, &ov, &bytesRead, FALSE)) {
                    const DWORD ovErr = GetLastError();
                    if ((ovErr == ERROR_BROKEN_PIPE || ovErr == ERROR_PIPE_NOT_CONNECTED) && !outLine.empty()) {
                        break;
                    }
                    return false;
                }
            } else if ((err == ERROR_BROKEN_PIPE || err == ERROR_PIPE_NOT_CONNECTED) && !outLine.empty()) {
                break;
            } else {
                return false;
            }
        }

        if (bytesRead == 0) {
            break;
        }

        for (DWORD i = 0; i < bytesRead; ++i) {
            if (chunk[i] == '\n') {
                if (!outLine.empty() && outLine.back() == '\r') {
                    outLine.pop_back();
                }
                return true;
            }
            outLine.push_back(chunk[i]);
            if (outLine.size() >= kMaxResponseBytes) {
                return false;
            }
        }
    }

    if (!outLine.empty() && outLine.back() == '\r') {
        outLine.pop_back();
    }
    return !outLine.empty();
}

void SendOneWayJson(const std::string& payload) noexcept {
    try {
        if (payload.empty() || !PipeBridge::IsDaemonAlive()) {
            return;
        }

        ScopedHandle pipe = ConnectPipeWithTimeout(kNotifyConnectTimeoutMs);
        if (!pipe.IsValid()) {
            return;
        }

        const ULONGLONG writeDeadline = GetTickCount64() + kNotifyWriteTimeoutMs;
        (void)WriteAllOverlapped(pipe.Get(), payload, writeDeadline);
    } catch (...) {
        // One-way IPC notifications are best-effort; never throw across thread boundaries.
    }
}

} // namespace

bool PipeBridge::IsDaemonAlive() noexcept {
    if (WaitNamedPipeW(kPipeName, 0)) {
        return true;
    }
    const DWORD err = GetLastError();
    return err == ERROR_SEM_TIMEOUT || err == ERROR_PIPE_BUSY;
}

void PipeBridge::NotifyFocus(
    bool active,
    HWND focusHwnd,
    HWND msgHwnd,
    DWORD pid, int64_t sequence
) noexcept {
    try {
        if (!IsDaemonAlive()) {
            return;
        }

        const auto hwndNum = static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(focusHwnd));
        const auto msgHwndNum = static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(msgHwnd));
        const auto pidNum = static_cast<unsigned long long>(pid);

        std::string payload;
        payload.reserve(128);
        payload += "{\"type\":\"focus\",\"active\":";
        payload += (active ? "true" : "false");
        payload += ",\"hwnd\":";
        payload += std::to_string(hwndNum);
        payload += ",\"msgHwnd\":";
        payload += std::to_string(msgHwndNum);
        payload += ",\"pid\":";
        payload += std::to_string(pidNum);
        payload += ",\"seq\":" + std::to_string(sequence);
        payload += "}\n";

        SendOneWayJson(payload);
    } catch (...) {
        // Focus sync is best-effort; never throw across thread boundaries.
    }
}

bool PipeBridge::QueryLocalMode(HWND focus, HWND service) noexcept {
    try {
        const auto deadline = GetTickCount64() + 25;
        auto pipe = ConnectPipeWithTimeout(5);
        if (!pipe.IsValid()) return false;
        auto request = "{\"type\":\"localMode\",\"hwnd\":" + std::to_string(reinterpret_cast<uintptr_t>(focus)) +
            ",\"service\":" + std::to_string(reinterpret_cast<uintptr_t>(service)) + "}\n";
        std::string line;
        ParsedTransformJson reply;
        return WriteAllOverlapped(pipe.Get(), request, deadline) &&
            ReadLineOverlapped(pipe.Get(), line, deadline) &&
            ResponseJsonParser(line).ParseTransformResponse(reply) && reply.ok;
    } catch (...) { return false; }
}

int PipeBridge::TakeCommand(HWND focus, HWND service, int64_t epoch, int64_t seq) noexcept {
    try {
        const auto deadline = GetTickCount64() + 25;
        auto pipe = ConnectPipeWithTimeout(5);
        if (!pipe.IsValid()) return -2;
        auto request = "{\"type\":\"takeCommand\",\"hwnd\":" + std::to_string(reinterpret_cast<uintptr_t>(focus)) +
            ",\"service\":" + std::to_string(reinterpret_cast<uintptr_t>(service)) +
            ",\"epoch\":" + std::to_string(epoch) + ",\"seq\":" + std::to_string(seq) + "}\n";
        std::string line;
        ParsedTransformJson reply;
        if (WriteAllOverlapped(pipe.Get(), request, deadline) && ReadLineOverlapped(pipe.Get(), line, deadline) &&
            ResponseJsonParser(line).ParseTransformResponse(reply) && reply.ok &&
            reply.command >= -1 && reply.command < 9) return reply.command;
    } catch (...) {}
    return -2;
}

LocalReply PipeBridge::LocalKey(HWND focus, HWND service, int64_t epoch, int64_t seq, int key, bool afterDigit, RECT caret, int prevChar, bool sentenceStart) noexcept {
    try {
        auto deadline = GetTickCount64() + 45;
        auto pipe = ConnectPipeWithTimeout(5);
        if (!pipe.IsValid()) return {};
        auto request = "{\"type\":\"local\",\"candidateUI\":true,\"commandV1\":true,\"hwnd\":" + std::to_string(reinterpret_cast<uintptr_t>(focus)) +
            ",\"service\":" + std::to_string(reinterpret_cast<uintptr_t>(service)) +
            ",\"epoch\":" + std::to_string(epoch) + ",\"seq\":" + std::to_string(seq) +
            ",\"key\":" + std::to_string(key) + ",\"afterDigit\":" + (afterDigit ? "true" : "false") +
            ",\"sentenceStart\":" + (sentenceStart ? "true" : "false") +
            ",\"prevChar\":" + std::to_string(prevChar) +
            ",\"caretRect\":{\"x\":" + std::to_string(caret.left) + ",\"y\":" + std::to_string(caret.top) +
            ",\"w\":" + std::to_string(caret.right - caret.left) + ",\"h\":" + std::to_string(caret.bottom - caret.top) + "}}\n";
        if (!WriteAllOverlapped(pipe.Get(), request, deadline) || key < 0) return {};
        std::string line;
        if (!ReadLineOverlapped(pipe.Get(), line, deadline)) return {};
        ParsedTransformJson reply;
        if (!ResponseJsonParser(line).ParseTransformResponse(reply) || !reply.ok) return {};
        LocalReply result{true, Utf8ToWide(reply.text), Utf8ToWide(reply.commit), reply.watchTail,
                          reply.candidateUI, {}, reply.selection, std::move(reply.signal),
                          reply.predictionCount, reply.caretBack, reply.autoSpace};
        for (const auto& item : reply.candidates) result.candidates.push_back(Utf8ToWide(item));
        return result;
    } catch (...) { return {}; }
}

TransformResponse PipeBridge::RequestTransform(
    const std::wstring& text,
    const std::string& action,
    HWND focusHwnd,
    int64_t triggerTimestamp,
    bool hasCaretRect,
    RECT caretRect,
    DWORD timeoutMs
) noexcept {
    TransformResponse response{};
    try {
        if (text.empty() || !IsDaemonAlive()) {
            return response;
        }

        const std::string textUtf8 = WideToUtf8(text);
        if (textUtf8.empty()) {
            return response;
        }

        const ULONGLONG deadline = GetTickCount64() + timeoutMs;
        const DWORD connectTimeout = std::min(timeoutMs, kTransformConnectTimeoutMs);

        ScopedHandle pipe = ConnectPipeWithTimeout(connectTimeout);
        if (!pipe.IsValid()) {
            return response;
        }

        const auto hwndNum = static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(focusHwnd));
        const std::string safeAction = action.empty() ? "convert" : action;

        std::string request;
        request.reserve(textUtf8.size() + 192);
        request += safeAction == "preview" ? "{\"type\":\"preview\",\"action\":" : "{\"type\":\"transform\",\"action\":";
        request += EscapeJsonString(safeAction);
        request += ",\"text\":";
        request += EscapeJsonString(textUtf8);
        request += ",\"hwnd\":";
        request += std::to_string(hwndNum);
        if (triggerTimestamp > 0) {
            request += ",\"triggerTimestamp\":";
            request += std::to_string(triggerTimestamp);
        }

        if (hasCaretRect) {
            const LONG width = std::max<LONG>(0, caretRect.right - caretRect.left);
            const LONG height = std::max<LONG>(0, caretRect.bottom - caretRect.top);
            if (width > 0 || height > 0 || caretRect.left != 0 || caretRect.top != 0) {
                request += ",\"caretRect\":{\"x\":";
                request += std::to_string(static_cast<long long>(caretRect.left));
                request += ",\"y\":";
                request += std::to_string(static_cast<long long>(caretRect.top));
                request += ",\"w\":";
                request += std::to_string(static_cast<long long>(width));
                request += ",\"h\":";
                request += std::to_string(static_cast<long long>(height));
                request += "}";
            }
        }

        request += "}\n";

        if (!WriteAllOverlapped(pipe.Get(), request, deadline)) {
            return response;
        }

        std::string responseLine;
        if (!ReadLineOverlapped(pipe.Get(), responseLine, deadline)) {
            return response;
        }

        ParsedTransformJson parsed{};
        ResponseJsonParser parser(responseLine);
        if (!parser.ParseTransformResponse(parsed) || !parsed.ok) {
            return response;
        }

        response.text = Utf8ToWide(parsed.text);
        response.candidates.reserve(parsed.candidates.size());
        for (const auto& candidateUtf8 : parsed.candidates) {
            std::wstring candidateWide = Utf8ToWide(candidateUtf8);
            if (!candidateWide.empty()) {
                response.candidates.push_back(std::move(candidateWide));
            }
        }

        if (response.candidates.empty() && !response.text.empty()) {
            response.candidates.push_back(response.text);
        }
        if (response.text.empty() && !response.candidates.empty()) {
            response.text = response.candidates[0];
        }
        if (response.candidates.empty()) {
            return TransformResponse{};
        }

        response.ok = true;
        response.requestId = std::move(parsed.requestId);
        response.latencyMs = parsed.latencyMs;
        response.timingTracked = parsed.timingTracked;
        return response;
    } catch (...) {
        return TransformResponse{};
    }
}

void PipeBridge::SendTransformCommitAsync(const std::string& requestId, int64_t committedTimestamp) noexcept {
    DllAddRef();
    try {
        std::thread([requestId, committedTimestamp]() noexcept {
            try {
                std::string payload = "{\"type\":\"transform_commit\",\"requestId\":";
                payload += EscapeJsonString(requestId);
                payload += ",\"committedTimestamp\":";
                payload += std::to_string(committedTimestamp);
                payload += "}\n";
                SendOneWayJson(payload);
            } catch (...) {
                // Timing is best-effort.
            }
            DllRelease();
        }).detach();
    } catch (...) {
        DllRelease();
    }
}

void PipeBridge::SendFeedback(
    const std::string& requestId,
    const std::string& outcome,
    int selectedIndex,
    const std::wstring& original,
    const std::wstring& rejected,
    const std::wstring& accepted
) noexcept {
    try {
        if (outcome.empty() || !IsDaemonAlive()) {
            return;
        }

        const std::string originalUtf8 = WideToUtf8(original);
        const std::string rejectedUtf8 = WideToUtf8(rejected);
        const std::string acceptedUtf8 = WideToUtf8(accepted);

        std::string payload;
        payload.reserve(requestId.size() + outcome.size() + originalUtf8.size() + rejectedUtf8.size() + acceptedUtf8.size() + 160);
        payload += "{\"type\":\"feedback\",\"requestId\":";
        payload += EscapeJsonString(requestId);
        payload += ",\"outcome\":";
        payload += EscapeJsonString(outcome);
        payload += ",\"selectedIndex\":";
        payload += std::to_string(selectedIndex);
        payload += ",\"original\":";
        payload += EscapeJsonString(originalUtf8);
        payload += ",\"rejected\":";
        payload += EscapeJsonString(rejectedUtf8);
        payload += ",\"accepted\":";
        payload += EscapeJsonString(acceptedUtf8);
        payload += "}\n";

        SendOneWayJson(payload);
    } catch (...) {
        // Feedback reporting is best-effort; never throw across thread boundaries.
    }
}

void PipeBridge::NotifyHudState(
    const std::string& action,
    int selectedIndex
) noexcept {
    try {
        if (action.empty() || !IsDaemonAlive()) {
            return;
        }

        std::string payload;
        payload.reserve(64);
        payload += "{\"type\":\"hud\",\"action\":";
        payload += EscapeJsonString(action);
        if (action == "select") {
            payload += ",\"index\":";
            payload += std::to_string(selectedIndex);
        }
        payload += "}\n";

        SendOneWayJson(payload);
    } catch (...) {
        // HUD state sync is best-effort; never throw across thread boundaries.
    }
}

} // namespace typeflow::tsf
