#pragma once

#include <windows.h>
#include <msctf.h>
#include <wrl/client.h>

#include <memory>
#include <string>

namespace typeflow::tsf {

class ReplaceTextEditSession final : public ITfEditSession {
public:
    ReplaceTextEditSession(
        ITfContext* pContext,
        ITfRange* anchor, std::wstring expected,
        std::wstring replacementText,
        std::weak_ptr<const std::string> timingRequest = {}
    ) noexcept;

    ~ReplaceTextEditSession() noexcept;

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppvObj) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    // ITfEditSession
    STDMETHODIMP DoEditSession(TfEditCookie ec) override;

private:
    LONG m_cRef;
    ITfContext* m_pContext;
    Microsoft::WRL::ComPtr<ITfRange> m_anchor;
    std::wstring m_expected;
    std::wstring m_replacementText;
    std::weak_ptr<const std::string> m_timingRequest;
};

class GetCaretRectEditSession final : public ITfEditSession {
public:
    GetCaretRectEditSession(
        ITfContext* pContext,
        RECT* pOutRect,
        bool* pOutSucceeded
    ) noexcept;

    ~GetCaretRectEditSession() noexcept;

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppvObj) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    // ITfEditSession
    STDMETHODIMP DoEditSession(TfEditCookie ec) override;

private:
    LONG m_cRef;
    ITfContext* m_pContext;
    RECT* m_pOutRect;
    bool* m_pOutSucceeded;
};

} // namespace typeflow::tsf
