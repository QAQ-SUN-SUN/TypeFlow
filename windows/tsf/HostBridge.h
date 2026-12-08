#pragma once

#include <string>
#include <vector>

namespace typeflow::tsf {

struct HostConfig {
    std::string hostUrl = "http://127.0.0.1:8765";
    std::string accessToken;
    std::string selectedProfileId;
    bool suppressTrailingPeriod = true;
    bool addCjkSpacing = true;
    std::vector<std::string> protectedTerms;
};

class HostBridge final {
public:
    static HostConfig LoadConfig();

    // Synchronously posts inputText to /v1/transform and parses the SSE stream
    // (delta / done / error events) to return the primary transformed text.
    static bool TransformSync(
        const std::wstring& inputText,
        const std::string& action,
        std::wstring& outResult,
        std::string* outError = nullptr
    );
};

} // namespace typeflow::tsf
