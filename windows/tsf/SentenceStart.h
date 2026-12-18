#pragma once

#include <string_view>

namespace typeflow::tsf {

// Only the resulting bit leaves the client. A truncated window of whitespace
// cannot establish that the user is at the start of the document.
inline bool SentenceStart(std::wstring_view before, bool atStart) {
    const auto last = before.find_last_not_of(L" \t\u00a0\u3000\"'“”‘’()[]");
    if (last == std::wstring_view::npos) return atStart;
    if (before[last] == L'.') return last + 1 < before.size();
    return std::wstring_view(L"\r\n!?。！？").find(before[last]) != std::wstring_view::npos;
}

} // namespace typeflow::tsf
