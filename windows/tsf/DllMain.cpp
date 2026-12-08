#include "ClassFactory.h"
#include "Guids.h"
#include "Register.h"

#include <olectl.h>

#include <atomic>
#include <new>

namespace typeflow::tsf {
namespace {

HINSTANCE g_hInst = nullptr;
std::atomic<LONG> g_cDllRef{0};

} // namespace

HINSTANCE GetModuleInstance() noexcept {
    return g_hInst;
}

void DllAddRef() noexcept {
    g_cDllRef.fetch_add(1, std::memory_order_relaxed);
}

void DllRelease() noexcept {
    g_cDllRef.fetch_sub(1, std::memory_order_acq_rel);
}

LONG GetDllRefCount() noexcept {
    return g_cDllRef.load(std::memory_order_acquire);
}

} // namespace typeflow::tsf

BOOL WINAPI DllMain(HINSTANCE hInstance, DWORD dwReason, LPVOID /*lpReserved*/) {
    if (dwReason == DLL_PROCESS_ATTACH) {
        typeflow::tsf::g_hInst = hInstance;
        DisableThreadLibraryCalls(hInstance);
    }
    return TRUE;
}

STDAPI DllGetClassObject(_In_ REFCLSID rclsid, _In_ REFIID riid, _Outptr_ LPVOID* ppv) {
    if (ppv == nullptr) {
        return E_INVALIDARG;
    }
    *ppv = nullptr;

    if (!IsEqualCLSID(rclsid, typeflow::tsf::CLSID_TypeFlowTextService)) {
        return CLASS_E_CLASSNOTAVAILABLE;
    }

    auto* factory = new (std::nothrow) typeflow::tsf::ClassFactory();
    if (factory == nullptr) {
        return E_OUTOFMEMORY;
    }

    const HRESULT hr = factory->QueryInterface(riid, ppv);
    factory->Release();
    return hr;
}

STDAPI DllCanUnloadNow(void) {
    return typeflow::tsf::GetDllRefCount() == 0 ? S_OK : S_FALSE;
}

STDAPI DllRegisterServer(void) {
    return typeflow::tsf::RegisterServer();
}

STDAPI DllUnregisterServer(void) {
    return typeflow::tsf::UnregisterServer();
}
