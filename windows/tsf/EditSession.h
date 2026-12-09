#pragma once

#include <windows.h>
#include <msctf.h>

#include <string>

namespace typeflow::tsf {

class ReplaceTextEditSession final : public ITfEditSession {
public:
    ReplaceTextEditSession(
        ITfContext* pContext,
        LONG charsToReplace,
        std::wstring replacementText,
        bool* pSucceeded = nullptr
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
    LONG m_charsToReplace;
    std::wstring m_replacementText;
    bool* m_pSucceeded;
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
