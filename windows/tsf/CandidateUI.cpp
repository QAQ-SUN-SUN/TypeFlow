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

void CandidateUI::Update(ITfUIElementMgr* manager, ITfDocumentMgr* document,
                         std::vector<std::wstring> items, UINT selected, bool allowFallback,
                         std::function<void(bool)> visibility) {
    if (page && (owner.Get() != manager || document != page->document.Get())) End();
    if (!manager) { visibility(allowFallback); return; }
    auto current = page ? page : Microsoft::WRL::Make<CandidatePage>();
    if (!current) { visibility(allowFallback); return; }
    current->document = document;
    if (current->items != items)
        current->pages = items.empty() ? std::vector<UINT>{} : std::vector<UINT>{0};
    current->items = std::move(items);
    current->selected = selected < current->items.size() ? selected : 0;
    if (!page) {
        page = current;
        owner = manager;
        DWORD token = TF_INVALID_UIELEMENTID;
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
        current->shown = show;
    }
    current->visibility = std::move(visibility);
    current->Show(current->shown);
    if (!current->shown && page.Get() == current.Get()) manager->UpdateUIElement(id);
}

void CandidateUI::End() {
    auto old = std::move(page);
    auto manager = std::move(owner);
    DWORD token = std::exchange(id, TF_INVALID_UIELEMENTID);
    if (!old) return;
    old->visibility = {};
    old->shown = FALSE;
    old->document.Reset();
    old->items.clear();
    old->pages.clear();
    if (manager && token != TF_INVALID_UIELEMENTID) manager->EndUIElement(token);
}

} // namespace typeflow::tsf
