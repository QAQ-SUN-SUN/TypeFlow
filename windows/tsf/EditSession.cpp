#include "EditSession.h"
#include "PipeBridge.h"

#include <utility>

namespace typeflow::tsf {

ReplaceTextEditSession::ReplaceTextEditSession(
    ITfContext* pContext,
    ITfRange* anchor, std::wstring expected,
    std::wstring replacementText,
    std::weak_ptr<const std::string> timingRequest
) noexcept
    : m_cRef(1),
      m_pContext(pContext),
      m_anchor(anchor), m_expected(std::move(expected)),
      m_replacementText(std::move(replacementText)),
      m_timingRequest(std::move(timingRequest)) {
    if (m_pContext != nullptr) {
        m_pContext->AddRef();
    }
}

ReplaceTextEditSession::~ReplaceTextEditSession() noexcept {
    if (m_pContext != nullptr) {
        m_pContext->Release();
        m_pContext = nullptr;
    }
}

STDMETHODIMP ReplaceTextEditSession::QueryInterface(REFIID riid, void** ppvObj) {
    if (ppvObj == nullptr) {
        return E_INVALIDARG;
    }
    *ppvObj = nullptr;

    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_ITfEditSession)) {
        *ppvObj = static_cast<ITfEditSession*>(this);
        AddRef();
        return S_OK;
    }

    return E_NOINTERFACE;
}

STDMETHODIMP_(ULONG) ReplaceTextEditSession::AddRef() {
    return static_cast<ULONG>(InterlockedIncrement(&m_cRef));
}

STDMETHODIMP_(ULONG) ReplaceTextEditSession::Release() {
    const LONG count = InterlockedDecrement(&m_cRef);
    if (count == 0) {
        delete this;
    }
    return static_cast<ULONG>(count);
}

STDMETHODIMP ReplaceTextEditSession::DoEditSession(TfEditCookie ec) {
    if (m_pContext == nullptr) {
        return E_FAIL;
    }

    TF_SELECTION selection{};
    ULONG fetched = 0;
    HRESULT hr = m_pContext->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &selection, &fetched);
    if (FAILED(hr) || fetched == 0 || selection.range == nullptr) {
        return FAILED(hr) ? hr : E_FAIL;
    }

    ITfRange* pRange = selection.range;

    // Collapse to the current caret position before shifting backwards over buffered input.
    LONG start = -1, end = -1;
    if (FAILED(pRange->CompareStart(ec, m_anchor.Get(), TF_ANCHOR_END, &start)) ||
        FAILED(pRange->CompareEnd(ec, m_anchor.Get(), TF_ANCHOR_END, &end)) || start || end) hr = E_FAIL;
    if (SUCCEEDED(hr)) {
        LONG shifted = 0;
        const LONG length = static_cast<LONG>(m_expected.size());
        hr = pRange->ShiftStart(ec, -length, &shifted, nullptr);
        std::wstring actual(m_expected.size(), L'\0');
        ULONG count = 0;
        if (FAILED(hr) || shifted != -length || FAILED(pRange->GetText(ec, 0, actual.data(), length, &count)) ||
            count != actual.size() || actual != m_expected) hr = E_FAIL;
    }

    if (SUCCEEDED(hr)) {
        hr = pRange->SetText(
            ec,
            0,
            m_replacementText.c_str(),
            static_cast<LONG>(m_replacementText.size())
        );
    }

    LARGE_INTEGER committedTimestamp{};
    if (SUCCEEDED(hr)) {
        if (!m_timingRequest.expired()) {
            QueryPerformanceCounter(&committedTimestamp);
        }
        pRange->Collapse(ec, TF_ANCHOR_END);
        selection.style.ase = TF_AE_NONE;
        selection.style.fInterimChar = FALSE;
        m_pContext->SetSelection(ec, 1, &selection);
    }

    pRange->Release();
    if (committedTimestamp.QuadPart > 0) {
        if (const auto requestId = m_timingRequest.lock()) {
            PipeBridge::SendTransformCommitAsync(*requestId, committedTimestamp.QuadPart);
        }
    }
    return hr;
}

GetCaretRectEditSession::GetCaretRectEditSession(
    ITfContext* pContext,
    RECT* pOutRect,
    bool* pOutSucceeded
) noexcept
    : m_cRef(1),
      m_pContext(pContext),
      m_pOutRect(pOutRect),
      m_pOutSucceeded(pOutSucceeded) {
    if (m_pContext != nullptr) {
        m_pContext->AddRef();
    }
}

GetCaretRectEditSession::~GetCaretRectEditSession() noexcept {
    if (m_pContext != nullptr) {
        m_pContext->Release();
        m_pContext = nullptr;
    }
}

STDMETHODIMP GetCaretRectEditSession::QueryInterface(REFIID riid, void** ppvObj) {
    if (ppvObj == nullptr) {
        return E_INVALIDARG;
    }
    *ppvObj = nullptr;

    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_ITfEditSession)) {
        *ppvObj = static_cast<ITfEditSession*>(this);
        AddRef();
        return S_OK;
    }

    return E_NOINTERFACE;
}

STDMETHODIMP_(ULONG) GetCaretRectEditSession::AddRef() {
    return static_cast<ULONG>(InterlockedIncrement(&m_cRef));
}

STDMETHODIMP_(ULONG) GetCaretRectEditSession::Release() {
    const LONG count = InterlockedDecrement(&m_cRef);
    if (count == 0) {
        delete this;
    }
    return static_cast<ULONG>(count);
}

STDMETHODIMP GetCaretRectEditSession::DoEditSession(TfEditCookie ec) {
    if (m_pOutSucceeded != nullptr) {
        *m_pOutSucceeded = false;
    }
    if (m_pOutRect != nullptr) {
        *m_pOutRect = RECT{};
    }
    if (m_pContext == nullptr) {
        return E_FAIL;
    }

    TF_SELECTION selection{};
    ULONG fetched = 0;
    HRESULT hr = m_pContext->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &selection, &fetched);
    if (FAILED(hr) || fetched == 0 || selection.range == nullptr) {
        return FAILED(hr) ? hr : E_FAIL;
    }

    ITfRange* pRange = selection.range;
    hr = pRange->Collapse(ec, TF_ANCHOR_END);
    if (SUCCEEDED(hr)) {
        ITfContextView* pView = nullptr;
        hr = m_pContext->GetActiveView(&pView);
        if (SUCCEEDED(hr) && pView != nullptr) {
            RECT rc{};
            BOOL fClipped = FALSE;
            hr = pView->GetTextExt(ec, pRange, &rc, &fClipped);
            pView->Release();
            if (SUCCEEDED(hr)) {
                if (m_pOutRect != nullptr) {
                    *m_pOutRect = rc;
                }
                if (m_pOutSucceeded != nullptr) {
                    *m_pOutSucceeded = true;
                }
            }
        }
    }

    pRange->Release();
    return hr;
}

} // namespace typeflow::tsf
