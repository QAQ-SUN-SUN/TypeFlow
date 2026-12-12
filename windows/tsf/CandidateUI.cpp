#include "CandidateUI.h"
#include "ClassFactory.h"

#include <algorithm>
#include <utility>

namespace typeflow::tsf {

CandidatePage::CandidatePage() { DllAddRef(); }
CandidatePage::~CandidatePage() { DllRelease(); }

STDMETHODIMP CandidatePage::GetDescription(BSTR* result) {
    if (!result) return E_POINTER;
    *result = SysAllocString(L"TypeFlow");
    return *result ? S_OK : E_OUTOFMEMORY;
}

STDMETHODIMP CandidatePage::GetGUID(GUID* result) {
    if (!result) return E_POINTER;
    *result = {0xbd44f5e8, 0x480f, 0x469e, {0xb8,0x66,0xe4,0x82,0x03,0xc6,0x56,0x71}};
    return S_OK;
}

STDMETHODIMP CandidatePage::Show(BOOL show) {
    if (GetCurrentThreadId() != thread) return RPC_E_WRONG_THREAD;
    if (!target.window) return S_FALSE;
    shown = !!show;
    auto callback = visibility;
    if (callback) callback(shown != FALSE);
    return S_OK;
}

STDMETHODIMP CandidatePage::IsShown(BOOL* result) {
    if (!result) return E_POINTER;
    *result = shown;
    return S_OK;
}

STDMETHODIMP CandidatePage::GetUpdatedFlags(DWORD* result) {
    if (!result) return E_POINTER;
    *result = TF_CLUIE_DOCUMENTMGR | TF_CLUIE_COUNT | TF_CLUIE_SELECTION |
              TF_CLUIE_STRING | TF_CLUIE_PAGEINDEX | TF_CLUIE_CURRENTPAGE;
    return S_OK;
}

STDMETHODIMP CandidatePage::GetDocumentMgr(ITfDocumentMgr** result) {
    if (!result) return E_POINTER;
    return document.CopyTo(result);
}

STDMETHODIMP CandidatePage::GetCount(UINT* result) {
    if (!result) return E_POINTER;
    *result = static_cast<UINT>(items.size());
    return S_OK;
}

STDMETHODIMP CandidatePage::GetSelection(UINT* result) {
    if (!result) return E_POINTER;
    *result = selected;
    return items.empty() ? S_FALSE : S_OK;
}

STDMETHODIMP CandidatePage::GetString(UINT index, BSTR* result) {
    if (!result) return E_POINTER;
    *result = nullptr;
    if (index >= items.size()) return E_INVALIDARG;
    *result = SysAllocString(items[index].c_str());
    return *result ? S_OK : E_OUTOFMEMORY;
}

STDMETHODIMP CandidatePage::GetPageIndex(UINT* indices, UINT size, UINT* count) {
    if (!count || (size && !indices)) return E_POINTER;
    *count = static_cast<UINT>(pages.size());
    if (indices && size) std::copy_n(pages.begin(), (std::min)(size, *count), indices);
    return size < *count ? S_FALSE : S_OK;
}

STDMETHODIMP CandidatePage::SetPageIndex(UINT* indices, UINT count) {
    if (GetCurrentThreadId() != thread) return RPC_E_WRONG_THREAD;
    if (!indices || !count || count > items.size() || indices[0]) return E_INVALIDARG;
    for (UINT i = 1; i < count; ++i)
        if (indices[i] <= indices[i-1] || indices[i] >= items.size()) return E_INVALIDARG;
    pages.assign(indices, indices + count);
    return S_OK;
}

STDMETHODIMP CandidatePage::GetCurrentPage(UINT* result) {
    if (!result) return E_POINTER;
    *result = 0;
    while (*result + 1 < pages.size() && pages[*result + 1] <= selected) ++*result;
    return S_OK;
}

HRESULT CandidatePage::Queue(int key) {
    // SetSelection followed immediately by Finalize is a single pick. Each
    // absolute selection supersedes an earlier one until the STA consumes it.
    if (closed || !target.window) return E_FAIL;
    if (!pending && !PostMessageW(target.window, WM_TYPEFLOW_PAGE_ACTION, 0, 0)) return E_FAIL;
    pending = key;
    return S_OK;
}

STDMETHODIMP CandidatePage::SetSelection(UINT index) {
    if (GetCurrentThreadId() != thread) return RPC_E_WRONG_THREAD;
    if (closed || !target.window) return E_FAIL;
    if (index >= items.size() || index >= 9) return E_INVALIDARG;
    if (index == selected) return S_OK;
    HRESULT hr = Queue(kHighlightCandidate + static_cast<int>(index));
    if (hr == S_OK) selected = index;
    return hr;
}

STDMETHODIMP CandidatePage::Finalize() {
    if (GetCurrentThreadId() != thread) return RPC_E_WRONG_THREAD;
    if (selected >= items.size() || selected >= 9) return E_FAIL;
    HRESULT hr = Queue(kPickCandidate + static_cast<int>(selected));
    if (hr == S_OK) closed = true;
    return hr;
}

STDMETHODIMP CandidatePage::Abort() {
    if (GetCurrentThreadId() != thread) return RPC_E_WRONG_THREAD;
    HRESULT hr = Queue(0xff1b);
    if (hr == S_OK) closed = true;
    return hr;
}

int CandidateUI::TakeAction(CandidateTarget target) {
    if (!page || page->thread != GetCurrentThreadId() || !page->pending) return 0;
    const int key = std::exchange(page->pending, 0);
    page->closed = true;
    return page->target.window == target.window && page->target.epoch == target.epoch &&
           page->target.seq == target.seq ? key : 0;
}

void CandidateUI::Update(ITfUIElementMgr* manager, ITfDocumentMgr* document,
                         std::vector<std::wstring> items, UINT selected, bool allowFallback,
                         std::function<void(bool)> visibility, CandidateTarget target) {
    if (page && (owner.Get() != manager || document != page->document.Get())) End();
    if (!manager) { visibility(allowFallback); return; }
    auto current = page ? page : Microsoft::WRL::Make<CandidatePage>();
    if (!current) { visibility(allowFallback); return; }
    current->document = document;
    if (current->items != items)
        current->pages = items.empty() ? std::vector<UINT>{} : std::vector<UINT>{0};
    current->items = std::move(items);
    current->selected = selected < current->items.size() ? selected : 0;
    current->target = target;
    current->pending = 0;
    current->closed = false;
    if (!page) {
        page = current;
        owner = manager;
        DWORD token = TF_INVALID_UIELEMENTID;
        current->shown = TRUE;
        BOOL show = TRUE;
        HRESULT hr = manager->BeginUIElement(current.Get(), &show, &token);
        // The host can synchronously change focus from inside BeginUIElement.
        if (page.Get() != current.Get()) {
            if (SUCCEEDED(hr) && token != TF_INVALID_UIELEMENTID) manager->EndUIElement(token);
            return;
        }
        if (FAILED(hr) || token == TF_INVALID_UIELEMENTID) {
            End();
            visibility(allowFallback);
            return;
        }
        id = token;
        current->shown = show && current->shown;
    }
    current->visibility = std::move(visibility);
    current->Show(current->shown);
    if (!current->shown && page.Get() == current.Get() && !current->updating) {
        // TSF can reject EndUIElement from inside a sink's UpdateUIElement.
        // Disconnect immediately on focus loss, then end after the sink returns.
        const DWORD token = id;
        auto active = owner;
        current->updating = true;
        active->UpdateUIElement(token);
        current->updating = false;
        if (page.Get() != current.Get()) active->EndUIElement(token);
    }
}

void CandidateUI::End() {
    auto old = std::move(page);
    auto manager = std::move(owner);
    DWORD token = std::exchange(id, TF_INVALID_UIELEMENTID);
    if (!old) return;
    old->target = {};
    old->pending = 0;
    old->closed = true;
    old->visibility = {};
    old->shown = FALSE;
    old->document.Reset();
    old->items.clear();
    old->pages.clear();
    if (manager && token != TF_INVALID_UIELEMENTID && !old->updating) manager->EndUIElement(token);
}

} // namespace typeflow::tsf
