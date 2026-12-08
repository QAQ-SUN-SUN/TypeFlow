#include "HostBridge.h"

#include <windows.h>
#include <winhttp.h>

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <variant>
#include <vector>

namespace typeflow::tsf {
namespace {

class WinHttpHandle final {
public:
    WinHttpHandle() noexcept = default;
    explicit WinHttpHandle(HINTERNET handle) noexcept : m_handle(handle) {}
    ~WinHttpHandle() noexcept { Reset(); }

    WinHttpHandle(const WinHttpHandle&) = delete;
    WinHttpHandle& operator=(const WinHttpHandle&) = delete;

    void Reset(HINTERNET handle = nullptr) noexcept {
        if (m_handle != nullptr) {
            WinHttpCloseHandle(m_handle);
        }
        m_handle = handle;
    }

    HINTERNET Get() const noexcept { return m_handle; }
    explicit operator bool() const noexcept { return m_handle != nullptr; }

private:
    HINTERNET m_handle = nullptr;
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

std::string TrimAscii(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && std::isspace(static_cast<unsigned char>(s[start])) != 0) {
        ++start;
    }
    size_t end = s.size();
    while (end > start && std::isspace(static_cast<unsigned char>(s[end - 1])) != 0) {
        --end;
    }
    return s.substr(start, end - start);
}

std::string ToLowerAscii(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
    });
    return s;
}

bool StartsWithCaseInsensitive(const std::string& text, const std::string& prefix) {
    if (text.size() < prefix.size()) {
        return false;
    }
    for (size_t i = 0; i < prefix.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(text[i])) !=
            std::tolower(static_cast<unsigned char>(prefix[i]))) {
            return false;
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Minimal self-contained JSON parser & serializer (zero external dependencies)
// ---------------------------------------------------------------------------

struct JsonArray;
struct JsonObject;

struct JsonValue {
    std::variant<
        std::nullptr_t,
        bool,
        double,
        std::string,
        std::shared_ptr<JsonArray>,
        std::shared_ptr<JsonObject>
    > data = nullptr;

    bool IsObject() const noexcept {
        return std::holds_alternative<std::shared_ptr<JsonObject>>(data) &&
               std::get<std::shared_ptr<JsonObject>>(data) != nullptr;
    }
    bool IsArray() const noexcept {
        return std::holds_alternative<std::shared_ptr<JsonArray>>(data) &&
               std::get<std::shared_ptr<JsonArray>>(data) != nullptr;
    }
    bool IsString() const noexcept { return std::holds_alternative<std::string>(data); }
    bool IsBool() const noexcept { return std::holds_alternative<bool>(data); }

    const JsonObject& AsObject() const { return *std::get<std::shared_ptr<JsonObject>>(data); }
    const JsonArray& AsArray() const { return *std::get<std::shared_ptr<JsonArray>>(data); }
    const std::string& AsString() const { return std::get<std::string>(data); }
    bool AsBool() const { return std::get<bool>(data); }
};

struct JsonArray {
    std::vector<JsonValue> items;
};

struct JsonObject {
    std::vector<std::pair<std::string, JsonValue>> fields;
};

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

class JsonParser final {
public:
    explicit JsonParser(const std::string& input) : m_input(input) {}

    std::optional<JsonValue> Parse() {
        SkipWhitespace();
        auto val = ParseValue(0);
        if (!val.has_value()) {
            return std::nullopt;
        }
        SkipWhitespace();
        return val;
    }

private:
    static constexpr int kMaxDepth = 64;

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

    std::optional<double> ParseNumber() {
        const size_t start = m_pos;
        if (m_pos < m_input.size() && m_input[m_pos] == '-') {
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
        if (!hasDigit) {
            return std::nullopt;
        }
        try {
            return std::stod(m_input.substr(start, m_pos - start));
        } catch (...) {
            return std::nullopt;
        }
    }

    std::optional<JsonValue> ParseValue(int depth) {
        if (depth > kMaxDepth) {
            return std::nullopt;
        }
        SkipWhitespace();
        if (m_pos >= m_input.size()) {
            return std::nullopt;
        }

        const char c = m_input[m_pos];
        if (c == '"') {
            auto s = ParseString();
            if (!s.has_value()) {
                return std::nullopt;
            }
            return JsonValue{std::move(*s)};
        }
        if (c == '{') {
            ++m_pos;
            auto obj = std::make_shared<JsonObject>();
            SkipWhitespace();
            if (m_pos < m_input.size() && m_input[m_pos] == '}') {
                ++m_pos;
                return JsonValue{std::move(obj)};
            }
            for (;;) {
                SkipWhitespace();
                auto key = ParseString();
                if (!key.has_value()) {
                    return std::nullopt;
                }
                SkipWhitespace();
                if (m_pos >= m_input.size() || m_input[m_pos] != ':') {
                    return std::nullopt;
                }
                ++m_pos;
                auto val = ParseValue(depth + 1);
                if (!val.has_value()) {
                    return std::nullopt;
                }
                obj->fields.emplace_back(std::move(*key), std::move(*val));
                SkipWhitespace();
                if (m_pos < m_input.size() && m_input[m_pos] == ',') {
                    ++m_pos;
                    continue;
                }
                if (m_pos < m_input.size() && m_input[m_pos] == '}') {
                    ++m_pos;
                    return JsonValue{std::move(obj)};
                }
                return std::nullopt;
            }
        }
        if (c == '[') {
            ++m_pos;
            auto arr = std::make_shared<JsonArray>();
            SkipWhitespace();
            if (m_pos < m_input.size() && m_input[m_pos] == ']') {
                ++m_pos;
                return JsonValue{std::move(arr)};
            }
            for (;;) {
                auto val = ParseValue(depth + 1);
                if (!val.has_value()) {
                    return std::nullopt;
                }
                arr->items.push_back(std::move(*val));
                SkipWhitespace();
                if (m_pos < m_input.size() && m_input[m_pos] == ',') {
                    ++m_pos;
                    continue;
                }
                if (m_pos < m_input.size() && m_input[m_pos] == ']') {
                    ++m_pos;
                    return JsonValue{std::move(arr)};
                }
                return std::nullopt;
            }
        }
        if (MatchLiteral("true")) {
            return JsonValue{true};
        }
        if (MatchLiteral("false")) {
            return JsonValue{false};
        }
        if (MatchLiteral("null")) {
            return JsonValue{nullptr};
        }
        if (c == '-' || std::isdigit(static_cast<unsigned char>(c)) != 0) {
            auto num = ParseNumber();
            if (!num.has_value()) {
                return std::nullopt;
            }
            return JsonValue{*num};
        }
        return std::nullopt;
    }

    const std::string& m_input;
    size_t m_pos = 0;
};

const JsonValue* FindKeyCaseInsensitive(const JsonObject& obj, const std::string& targetLower) {
    for (const auto& [k, v] : obj.fields) {
        if (ToLowerAscii(k) == targetLower) {
            return &v;
        }
    }
    return nullptr;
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

std::string ReadFileUtf8(const std::wstring& path) {
    HANDLE hFile = CreateFileW(
        path.c_str(),
        GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        nullptr
    );
    if (hFile == INVALID_HANDLE_VALUE) {
        return {};
    }

    LARGE_INTEGER fileSize{};
    if (!GetFileSizeEx(hFile, &fileSize) || fileSize.QuadPart <= 0 || fileSize.QuadPart > 4 * 1024 * 1024) {
        CloseHandle(hFile);
        return {};
    }

    std::string content(static_cast<size_t>(fileSize.QuadPart), '\0');
    DWORD totalRead = 0;
    while (totalRead < content.size()) {
        DWORD chunk = 0;
        const DWORD toRead = static_cast<DWORD>(content.size() - totalRead);
        if (!ReadFile(hFile, content.data() + totalRead, toRead, &chunk, nullptr) || chunk == 0) {
            break;
        }
        totalRead += chunk;
    }
    CloseHandle(hFile);
    content.resize(totalRead);

    // Strip UTF-8 BOM if present
    if (content.size() >= 3 &&
        static_cast<unsigned char>(content[0]) == 0xEF &&
        static_cast<unsigned char>(content[1]) == 0xBB &&
        static_cast<unsigned char>(content[2]) == 0xBF) {
        content.erase(0, 3);
    }
    return content;
}

std::wstring GetConfigFilePath() {
    const DWORD needed = GetEnvironmentVariableW(L"APPDATA", nullptr, 0);
    if (needed == 0) {
        return {};
    }
    std::wstring appData(needed, L'\0');
    const DWORD written = GetEnvironmentVariableW(L"APPDATA", appData.data(), needed);
    if (written == 0 || written >= needed) {
        return {};
    }
    appData.resize(written);
    return appData + L"\\TypeFlow\\config.json";
}

std::string NormalizeHostUrl(const std::string& rawUrl) {
    std::string url = TrimAscii(rawUrl);
    while (!url.empty() && url.back() == '/') {
        url.pop_back();
    }
    if (url.empty()) {
        return "http://127.0.0.1:8765";
    }
    if (!StartsWithCaseInsensitive(url, "http://") &&
        !StartsWithCaseInsensitive(url, "https://")) {
        url = "http://" + url;
    }
    return url;
}

std::string BuildTransformRequestJson(
    const std::string& textUtf8,
    const std::string& action,
    const HostConfig& cfg
) {
    std::string json;
    json.reserve(textUtf8.size() + 256);
    json += "{";
    json += "\"text\":" + EscapeJsonString(textUtf8) + ",";
    json += "\"action\":" + EscapeJsonString(action.empty() ? "convert" : action) + ",";
    if (TrimAscii(cfg.selectedProfileId).empty()) {
        json += "\"profile_id\":null,";
    } else {
        json += "\"profile_id\":" + EscapeJsonString(TrimAscii(cfg.selectedProfileId)) + ",";
    }
    json += "\"options\":{";
    json += "\"suppress_trailing_period\":";
    json += (cfg.suppressTrailingPeriod ? "true" : "false");
    json += ",\"add_cjk_spacing\":";
    json += (cfg.addCjkSpacing ? "true" : "false");
    json += ",\"enable_multi_candidates\":false,";
    json += "\"protected_terms\":[";
    for (size_t i = 0; i < cfg.protectedTerms.size(); ++i) {
        if (i > 0) {
            json += ",";
        }
        json += EscapeJsonString(cfg.protectedTerms[i]);
    }
    json += "]}}";
    return json;
}

std::string ExtractFirstCandidate(const JsonObject& obj) {
    const JsonValue* candidatesVal = FindKeyCaseInsensitive(obj, "candidates");
    if (candidatesVal == nullptr || !candidatesVal->IsArray()) {
        return {};
    }
    for (const JsonValue& item : candidatesVal->AsArray().items) {
        if (item.IsString() && !item.AsString().empty()) {
            return item.AsString();
        }
    }
    return {};
}

} // namespace

HostConfig HostBridge::LoadConfig() {
    HostConfig cfg;
    const std::wstring path = GetConfigFilePath();
    if (path.empty()) {
        return cfg;
    }

    const std::string content = ReadFileUtf8(path);
    if (content.empty()) {
        return cfg;
    }

    JsonParser parser(content);
    const auto parsed = parser.Parse();
    if (!parsed.has_value() || !parsed->IsObject()) {
        return cfg;
    }

    const JsonObject& root = parsed->AsObject();

    if (const auto* v = FindKeyCaseInsensitive(root, "hosturl"); v != nullptr && v->IsString()) {
        const std::string trimmed = TrimAscii(v->AsString());
        if (!trimmed.empty()) {
            cfg.hostUrl = trimmed;
        }
    }
    if (const auto* v = FindKeyCaseInsensitive(root, "accesstoken"); v != nullptr && v->IsString()) {
        cfg.accessToken = TrimAscii(v->AsString());
    }
    if (const auto* v = FindKeyCaseInsensitive(root, "selectedprofileid"); v != nullptr && v->IsString()) {
        cfg.selectedProfileId = TrimAscii(v->AsString());
    }
    if (const auto* v = FindKeyCaseInsensitive(root, "suppresstrailingperiod"); v != nullptr && v->IsBool()) {
        cfg.suppressTrailingPeriod = v->AsBool();
    }
    if (const auto* v = FindKeyCaseInsensitive(root, "addcjkspacing"); v != nullptr && v->IsBool()) {
        cfg.addCjkSpacing = v->AsBool();
    }
    if (const auto* v = FindKeyCaseInsensitive(root, "protectedterms"); v != nullptr && v->IsArray()) {
        cfg.protectedTerms.clear();
        for (const JsonValue& term : v->AsArray().items) {
            if (term.IsString() && !term.AsString().empty()) {
                cfg.protectedTerms.push_back(term.AsString());
            }
        }
    }

    return cfg;
}

bool HostBridge::TransformSync(
    const std::wstring& inputText,
    const std::string& action,
    std::wstring& outResult,
    std::string* outError
) {
    outResult.clear();
    if (outError != nullptr) {
        outError->clear();
    }

    const std::string textUtf8 = WideToUtf8(inputText);
    if (TrimAscii(textUtf8).empty()) {
        if (outError != nullptr) {
            *outError = "Input text is empty";
        }
        return false;
    }

    const HostConfig cfg = LoadConfig();
    const std::string baseUrl = NormalizeHostUrl(cfg.hostUrl);
    const std::wstring fullUrlWide = Utf8ToWide(baseUrl + "/v1/transform");
    if (fullUrlWide.empty()) {
        if (outError != nullptr) {
            *outError = "Invalid host URL";
        }
        return false;
    }

    URL_COMPONENTS urlComp{};
    urlComp.dwStructSize = sizeof(urlComp);
    urlComp.dwSchemeLength = static_cast<DWORD>(-1);
    urlComp.dwHostNameLength = static_cast<DWORD>(-1);
    urlComp.dwUrlPathLength = static_cast<DWORD>(-1);
    urlComp.dwExtraInfoLength = static_cast<DWORD>(-1);

    if (!WinHttpCrackUrl(
            fullUrlWide.c_str(),
            static_cast<DWORD>(fullUrlWide.size()),
            0,
            &urlComp)) {
        if (outError != nullptr) {
            *outError = "WinHttpCrackUrl failed";
        }
        return false;
    }

    if (urlComp.lpszHostName == nullptr || urlComp.dwHostNameLength == 0) {
        if (outError != nullptr) {
            *outError = "Host URL is missing hostname";
        }
        return false;
    }

    const std::wstring hostName(urlComp.lpszHostName, urlComp.dwHostNameLength);
    std::wstring urlPath;
    if (urlComp.dwUrlPathLength > 0 && urlComp.lpszUrlPath != nullptr) {
        urlPath.assign(urlComp.lpszUrlPath, urlComp.dwUrlPathLength);
    } else {
        urlPath = L"/v1/transform";
    }
    if (urlComp.dwExtraInfoLength > 0 && urlComp.lpszExtraInfo != nullptr) {
        urlPath.append(urlComp.lpszExtraInfo, urlComp.dwExtraInfoLength);
    }

    const bool isHttps = (urlComp.nScheme == INTERNET_SCHEME_HTTPS);

    WinHttpHandle hSession(WinHttpOpen(
        L"TypeFlowTSF/1.0",
        WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
        WINHTTP_NO_PROXY_NAME,
        WINHTTP_NO_PROXY_BYPASS,
        0
    ));
    if (!hSession) {
        if (outError != nullptr) {
            *outError = "WinHttpOpen failed";
        }
        return false;
    }

    WinHttpSetTimeouts(hSession.Get(), 5000, 5000, 15000, 20000);

    WinHttpHandle hConnect(WinHttpConnect(hSession.Get(), hostName.c_str(), urlComp.nPort, 0));
    if (!hConnect) {
        if (outError != nullptr) {
            *outError = "WinHttpConnect failed";
        }
        return false;
    }

    WinHttpHandle hRequest(WinHttpOpenRequest(
        hConnect.Get(),
        L"POST",
        urlPath.c_str(),
        nullptr,
        WINHTTP_NO_REFERER,
        WINHTTP_DEFAULT_ACCEPT_TYPES,
        isHttps ? WINHTTP_FLAG_SECURE : 0
    ));
    if (!hRequest) {
        if (outError != nullptr) {
            *outError = "WinHttpOpenRequest failed";
        }
        return false;
    }

    std::wstring headers = L"Content-Type: application/json; charset=utf-8\r\n"
                           L"Accept: text/event-stream\r\n";
    if (!cfg.accessToken.empty()) {
        headers += L"Authorization: Bearer " + Utf8ToWide(cfg.accessToken) + L"\r\n";
    }

    const std::string requestBody = BuildTransformRequestJson(textUtf8, action, cfg);

    if (!WinHttpSendRequest(
            hRequest.Get(),
            headers.c_str(),
            static_cast<DWORD>(headers.size()),
            const_cast<char*>(requestBody.data()),
            static_cast<DWORD>(requestBody.size()),
            static_cast<DWORD>(requestBody.size()),
            0)) {
        if (outError != nullptr) {
            *outError = "WinHttpSendRequest failed";
        }
        return false;
    }

    if (!WinHttpReceiveResponse(hRequest.Get(), nullptr)) {
        if (outError != nullptr) {
            *outError = "WinHttpReceiveResponse failed";
        }
        return false;
    }

    DWORD statusCode = 0;
    DWORD statusCodeSize = sizeof(statusCode);
    if (!WinHttpQueryHeaders(
            hRequest.Get(),
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            WINHTTP_HEADER_NAME_BY_INDEX,
            &statusCode,
            &statusCodeSize,
            WINHTTP_NO_HEADER_INDEX) ||
        statusCode != 200) {
        if (outError != nullptr) {
            *outError = "Host returned HTTP " + std::to_string(statusCode);
        }
        return false;
    }

    std::string lineBuffer;
    std::string latestCandidate;
    bool finished = false;
    bool hasError = false;

    auto processLine = [&](const std::string& rawLine) {
        const std::string trimmed = TrimAscii(rawLine);
        if (trimmed.rfind("data:", 0) != 0) {
            return;
        }
        const std::string dataJson = TrimAscii(trimmed.substr(5));
        if (dataJson.empty()) {
            return;
        }

        JsonParser parser(dataJson);
        const auto parsed = parser.Parse();
        if (!parsed.has_value() || !parsed->IsObject()) {
            return;
        }
        const JsonObject& obj = parsed->AsObject();
        const JsonValue* typeVal = FindKeyCaseInsensitive(obj, "type");
        if (typeVal == nullptr || !typeVal->IsString()) {
            return;
        }

        const std::string& eventType = typeVal->AsString();
        if (eventType == "error") {
            hasError = true;
            finished = true;
            if (outError != nullptr) {
                const JsonValue* msgVal = FindKeyCaseInsensitive(obj, "message");
                *outError = (msgVal != nullptr && msgVal->IsString())
                                ? msgVal->AsString()
                                : "Host returned error event";
            }
        } else if (eventType == "delta") {
            const std::string candidate = ExtractFirstCandidate(obj);
            if (!candidate.empty()) {
                latestCandidate = candidate;
            }
        } else if (eventType == "done") {
            const std::string candidate = ExtractFirstCandidate(obj);
            if (!candidate.empty()) {
                latestCandidate = candidate;
            }
            finished = true;
        }
    };

    while (!finished) {
        DWORD bytesAvailable = 0;
        if (!WinHttpQueryDataAvailable(hRequest.Get(), &bytesAvailable)) {
            break;
        }
        if (bytesAvailable == 0) {
            break;
        }

        std::string chunk(bytesAvailable, '\0');
        DWORD bytesRead = 0;
        if (!WinHttpReadData(hRequest.Get(), chunk.data(), bytesAvailable, &bytesRead) || bytesRead == 0) {
            break;
        }
        chunk.resize(bytesRead);
        lineBuffer.append(chunk);

        size_t nlPos = std::string::npos;
        while ((nlPos = lineBuffer.find('\n')) != std::string::npos) {
            std::string line = lineBuffer.substr(0, nlPos);
            lineBuffer.erase(0, nlPos + 1);
            processLine(line);
            if (finished) {
                break;
            }
        }
    }

    if (!finished && !lineBuffer.empty()) {
        processLine(lineBuffer);
    }

    if (hasError || latestCandidate.empty()) {
        return false;
    }

    outResult = Utf8ToWide(latestCandidate);
    return !outResult.empty();
}

} // namespace typeflow::tsf
