#pragma once

#include <windows.h>

namespace typeflow::tsf {

// {9F5B2C8E-7D41-4A1E-B8C3-6E1F2A9D4B01}
inline constexpr CLSID CLSID_TypeFlowTextService = {
    0x9f5b2c8e, 0x7d41, 0x4a1e,
    { 0xb8, 0xc3, 0x6e, 0x1f, 0x2a, 0x9d, 0x4b, 0x01 }
};

// {4A7E9D12-3C58-4F90-91B6-8D2E5C7F1A02}
inline constexpr GUID GUID_TypeFlowProfile = {
    0x4a7e9d12, 0x3c58, 0x4f90,
    { 0x91, 0xb6, 0x8d, 0x2e, 0x5c, 0x7f, 0x1a, 0x02 }
};

// Simplified Chinese (zh-CN)
inline constexpr LANGID kTypeFlowLangId = MAKELANGID(LANG_CHINESE, SUBLANG_CHINESE_SIMPLIFIED);

inline constexpr wchar_t kTypeFlowDisplayName[] = L"TypeFlow";
inline constexpr wchar_t kTypeFlowClassDesc[] = L"TypeFlow AI Input Method";

} // namespace typeflow::tsf
