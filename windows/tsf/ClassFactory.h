#pragma once

#include <windows.h>
#include <unknwn.h>

namespace typeflow::tsf {

HINSTANCE GetModuleInstance() noexcept;
void DllAddRef() noexcept;
void DllRelease() noexcept;
LONG GetDllRefCount() noexcept;

class ClassFactory final : public IClassFactory {
public:
    ClassFactory() noexcept;
    ~ClassFactory() noexcept;

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppvObj) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    // IClassFactory
    STDMETHODIMP CreateInstance(IUnknown* pUnkOuter, REFIID riid, void** ppvObj) override;
    STDMETHODIMP LockServer(BOOL fLock) override;

private:
    LONG m_cRef;
};

} // namespace typeflow::tsf
