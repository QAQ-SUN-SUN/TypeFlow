#include "Register.h"

#include "ClassFactory.h"
#include "Guids.h"

#include <msctf.h>
#include <objbase.h>

#include <array>
#include <cwchar>
#include <iterator>
#include <string>

namespace typeflow::tsf {
namespace {

#ifdef _WIN64
const std::array<GUID, 5>& GetSupportCategories() noexcept {
    static const std::array<GUID, 5> kSupportCategories = {
        GUID_TFCAT_TIP_KEYBOARD,
        GUID_TFCAT_TIPCAP_IMMERSIVESUPPORT,
        GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT,
        GUID_TFCAT_TIPCAP_COMLESS,
        GUID_TFCAT_TIPCAP_UIELEMENTENABLED,
    };
    return kSupportCategories;
}

struct ComScope final {
    bool initialized = false;
    HRESULT hr = S_OK;

    ComScope() noexcept {
        hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        if (SUCCEEDED(hr)) {
            initialized = true;
        } else if (hr == RPC_E_CHANGED_MODE) {
            // COM is already initialized on this thread with a different apartment model.
            hr = S_OK;
        }
    }

    ~ComScope() noexcept {
        if (initialized) {
            CoUninitialize();
        }
    }
};

#endif

std::wstring GuidToString(REFGUID guid) {
    wchar_t buf[64] = {};
    const int len = StringFromGUID2(guid, buf, static_cast<int>(std::size(buf)));
    if (len <= 0) {
        return {};
    }
    return std::wstring(buf);
}

std::wstring GetDllPath() {
    std::wstring path(MAX_PATH, L'\0');
    for (;;) {
        const DWORD copied = GetModuleFileNameW(
            GetModuleInstance(),
            path.data(),
            static_cast<DWORD>(path.size())
        );
        if (copied == 0) {
            return {};
        }
        if (copied < path.size() - 1) {
            path.resize(copied);
            return path;
        }
        if (path.size() >= 32768) {
            return {};
        }
        path.resize(path.size() * 2);
    }
}

HRESULT RegisterComClsid(const std::wstring& clsidStr, const std::wstring& dllPath) {
    const std::wstring clsidKeyPath = L"Software\\Classes\\CLSID\\" + clsidStr;
    HKEY hClsidKey = nullptr;
    LONG status = RegCreateKeyExW(
        HKEY_LOCAL_MACHINE,
        clsidKeyPath.c_str(),
        0,
        nullptr,
        REG_OPTION_NON_VOLATILE,
        KEY_WRITE,
        nullptr,
        &hClsidKey,
        nullptr
    );
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }

    const DWORD descBytes = static_cast<DWORD>((std::wcslen(kTypeFlowClassDesc) + 1) * sizeof(wchar_t));
    status = RegSetValueExW(
        hClsidKey,
        nullptr,
        0,
        REG_SZ,
        reinterpret_cast<const BYTE*>(kTypeFlowClassDesc),
        descBytes
    );
    if (status != ERROR_SUCCESS) {
        RegCloseKey(hClsidKey);
        return HRESULT_FROM_WIN32(status);
    }

    HKEY hInprocKey = nullptr;
    status = RegCreateKeyExW(
        hClsidKey,
        L"InprocServer32",
        0,
        nullptr,
        REG_OPTION_NON_VOLATILE,
        KEY_WRITE,
        nullptr,
        &hInprocKey,
        nullptr
    );
    RegCloseKey(hClsidKey);
    if (status != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(status);
    }

    const DWORD pathBytes = static_cast<DWORD>((dllPath.size() + 1) * sizeof(wchar_t));
    status = RegSetValueExW(
        hInprocKey,
        nullptr,
        0,
        REG_SZ,
        reinterpret_cast<const BYTE*>(dllPath.c_str()),
        pathBytes
    );
    if (status == ERROR_SUCCESS) {
        constexpr wchar_t kThreadingModel[] = L"Apartment";
        status = RegSetValueExW(
            hInprocKey,
            L"ThreadingModel",
            0,
            REG_SZ,
            reinterpret_cast<const BYTE*>(kThreadingModel),
            static_cast<DWORD>(sizeof(kThreadingModel))
        );
    }

    RegCloseKey(hInprocKey);
    return status == ERROR_SUCCESS ? S_OK : HRESULT_FROM_WIN32(status);
}

#ifdef _WIN64
HRESULT RegisterProfiles(const std::wstring& dllPath) noexcept {
    ITfInputProcessorProfileMgr* pProfileMgr = nullptr;
    HRESULT hr = CoCreateInstance(
        CLSID_TF_InputProcessorProfiles,
        nullptr,
        CLSCTX_INPROC_SERVER,
        IID_ITfInputProcessorProfileMgr,
        reinterpret_cast<void**>(&pProfileMgr)
    );
    if (FAILED(hr) || pProfileMgr == nullptr) {
        return FAILED(hr) ? hr : E_FAIL;
    }

    hr = pProfileMgr->RegisterProfile(
        CLSID_TypeFlowTextService,
        kTypeFlowLangId,
        GUID_TypeFlowProfile,
        kTypeFlowDisplayName,
        static_cast<ULONG>(std::wcslen(kTypeFlowDisplayName)),
        dllPath.c_str(),
        static_cast<ULONG>(dllPath.size()),
        0,
        nullptr,
        0,
        TRUE,
        0
    );

    pProfileMgr->Release();
    return hr;
}

HRESULT RegisterCategories() noexcept {
    ITfCategoryMgr* pCategoryMgr = nullptr;
    HRESULT hr = CoCreateInstance(
        CLSID_TF_CategoryMgr,
        nullptr,
        CLSCTX_INPROC_SERVER,
        IID_ITfCategoryMgr,
        reinterpret_cast<void**>(&pCategoryMgr)
    );
    if (FAILED(hr) || pCategoryMgr == nullptr) {
        return FAILED(hr) ? hr : E_FAIL;
    }

    for (const GUID& cat : GetSupportCategories()) {
        hr = pCategoryMgr->RegisterCategory(
            CLSID_TypeFlowTextService,
            cat,
            CLSID_TypeFlowTextService
        );
        if (FAILED(hr)) {
            break;
        }
    }

    pCategoryMgr->Release();
    return hr;
}

// Machine-wide profile registration alone does not add the TIP to the
// installing user's saved keyboard list. Leave their default layout intact.
HRESULT SetUserProfileEnabled(bool enabled) {
    const auto clsid = GuidToString(CLSID_TypeFlowTextService);
    const auto profile = GuidToString(GUID_TypeFlowProfile);
    if (clsid.empty() || profile.empty()) return E_FAIL;
    wchar_t prefix[8]{};
    swprintf_s(prefix, L"0x%04X:", static_cast<unsigned>(kTypeFlowLangId));
    const auto tip = prefix + clsid + profile;

    HMODULE input = LoadLibraryExW(L"input.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!input) return HRESULT_FROM_WIN32(GetLastError());
    using InstallLayoutOrTipFn = BOOL (WINAPI*)(LPCWSTR, DWORD);
    const auto install = reinterpret_cast<InstallLayoutOrTipFn>(GetProcAddress(input, "InstallLayoutOrTip"));
    constexpr DWORD kUninstall = 0x00000001; // ILOT_UNINSTALL
    const BOOL success = install && install(tip.c_str(), enabled ? 0 : kUninstall);
    FreeLibrary(input);
    return success ? S_OK : E_FAIL;
}

void UnregisterProfiles() noexcept {
    ITfInputProcessorProfileMgr* pProfileMgr = nullptr;
    const HRESULT hr = CoCreateInstance(
        CLSID_TF_InputProcessorProfiles,
        nullptr,
        CLSCTX_INPROC_SERVER,
        IID_ITfInputProcessorProfileMgr,
        reinterpret_cast<void**>(&pProfileMgr)
    );
    if (SUCCEEDED(hr) && pProfileMgr != nullptr) {
        pProfileMgr->UnregisterProfile(
            CLSID_TypeFlowTextService,
            kTypeFlowLangId,
            GUID_TypeFlowProfile,
            0
        );
        pProfileMgr->Release();
    }
}

void UnregisterCategories() noexcept {
    ITfCategoryMgr* pCategoryMgr = nullptr;
    const HRESULT hr = CoCreateInstance(
        CLSID_TF_CategoryMgr,
        nullptr,
        CLSCTX_INPROC_SERVER,
        IID_ITfCategoryMgr,
        reinterpret_cast<void**>(&pCategoryMgr)
    );
    if (SUCCEEDED(hr) && pCategoryMgr != nullptr) {
        for (const GUID& cat : GetSupportCategories()) {
            pCategoryMgr->UnregisterCategory(
                CLSID_TypeFlowTextService,
                cat,
                CLSID_TypeFlowTextService
            );
        }
        pCategoryMgr->Release();
    }
}

#endif

HRESULT UnregisterComClsid(const std::wstring& clsidStr) {
    const std::wstring clsidKeyPath = L"Software\\Classes\\CLSID\\" + clsidStr;
    const LONG status = RegDeleteTreeW(HKEY_LOCAL_MACHINE, clsidKeyPath.c_str());
    if (status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND) {
        return S_OK;
    }
    return HRESULT_FROM_WIN32(status);
}

} // namespace

HRESULT RegisterServer() noexcept {
    try {
        const std::wstring clsidStr = GuidToString(CLSID_TypeFlowTextService);
        const std::wstring dllPath = GetDllPath();
        if (clsidStr.empty() || dllPath.empty()) {
            return E_FAIL;
        }

        HRESULT hr = RegisterComClsid(clsidStr, dllPath);
#ifndef _WIN64
        // WOW64 redirects CLSID. Only the native DLL owns the shared TIP,
        // category list and user keyboard selection, including during rollback.
        return hr;
#else
        if (FAILED(hr)) {
            return hr;
        }

        ComScope com;
        if (FAILED(com.hr)) {
            return com.hr;
        }

        // The installer owns rollback. A failed repair must never uninstall
        // the pre-existing profile or remove it from the user's list.
        hr = RegisterProfiles(dllPath);
        if (FAILED(hr)) {
            return hr;
        }

        hr = RegisterCategories();
        if (SUCCEEDED(hr)) {
            hr = SetUserProfileEnabled(true);
        }
        return hr;
#endif
    } catch (...) {
        return E_OUTOFMEMORY;
    }
}

HRESULT UnregisterServer() noexcept {
    try {
#ifdef _WIN64
        ComScope com;
        if (FAILED(com.hr)) return com.hr;
        SetUserProfileEnabled(false);
        UnregisterCategories();
        UnregisterProfiles();
#endif

        const std::wstring clsidStr = GuidToString(CLSID_TypeFlowTextService);
        if (clsidStr.empty()) {
            return E_FAIL;
        }
        return UnregisterComClsid(clsidStr);
    } catch (...) {
        return E_OUTOFMEMORY;
    }
}

} // namespace typeflow::tsf
