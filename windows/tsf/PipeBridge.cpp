#include "PipeBridge.h"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <optional>
#include <string>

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

// Lightweight parser for flat transform response JSON: {"ok":true,"text":"..."}
class ResponseJsonParser final {
public:
    explicit ResponseJsonParser(const std::string& input) : m_input(input) {}

    bool ParseTransformResponse(bool& outOk, std::string& outText) {
        outOk = false;
        outText.clear();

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
                    outOk = true;
                } else if (MatchLiteral("false")) {
                    outOk = false;
                } else {
                    return false;
                }
            } else if (*key == "text") {
                if (MatchLiteral("null")) {
                    outText.clear();
                } else {
                    auto val = ParseString();
                    if (!val.has_value()) {
                        return false;
                    }
                    outText = std::move(*val);
                }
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
            FILE_FLAG_OVERLAPPED,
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
    DWORD pid
) noexcept {
    try {
        if (!IsDaemonAlive()) {
            return;
        }

        ScopedHandle pipe = ConnectPipeWithTimeout(kNotifyConnectTimeoutMs);
        if (!pipe.IsValid()) {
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
        payload += "}\n";

        const ULONGLONG writeDeadline = GetTickCount64() + kNotifyWriteTimeoutMs;
        (void)WriteAllOverlapped(pipe.Get(), payload, writeDeadline);
    } catch (...) {
        // Focus sync is best-effort; never throw across thread boundaries.
    }
}

std::wstring PipeBridge::RequestTransform(
    const std::wstring& text,
    const std::string& action,
    HWND focusHwnd,
    DWORD timeoutMs
) noexcept {
    try {
        if (text.empty() || !IsDaemonAlive()) {
            return {};
        }

        const std::string textUtf8 = WideToUtf8(text);
        if (textUtf8.empty()) {
            return {};
        }

        const ULONGLONG deadline = GetTickCount64() + timeoutMs;
        const DWORD connectTimeout = std::min(timeoutMs, kTransformConnectTimeoutMs);

        ScopedHandle pipe = ConnectPipeWithTimeout(connectTimeout);
        if (!pipe.IsValid()) {
            return {};
        }

        const auto hwndNum = static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(focusHwnd));
        const std::string safeAction = action.empty() ? "convert" : action;

        std::string request;
        request.reserve(textUtf8.size() + 128);
        request += "{\"type\":\"transform\",\"action\":";
        request += EscapeJsonString(safeAction);
        request += ",\"text\":";
        request += EscapeJsonString(textUtf8);
        request += ",\"hwnd\":";
        request += std::to_string(hwndNum);
        request += "}\n";

        if (!WriteAllOverlapped(pipe.Get(), request, deadline)) {
            return {};
        }

        std::string responseLine;
        if (!ReadLineOverlapped(pipe.Get(), responseLine, deadline)) {
            return {};
        }

        bool ok = false;
        std::string convertedUtf8;
        ResponseJsonParser parser(responseLine);
        if (!parser.ParseTransformResponse(ok, convertedUtf8) || !ok || convertedUtf8.empty()) {
            return {};
        }

        return Utf8ToWide(convertedUtf8);
    } catch (...) {
        return {};
    }
}

} // namespace typeflow::tsf
