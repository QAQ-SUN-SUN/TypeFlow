#pragma once

#include <windows.h>
#include <msctf.h>
#include <wrl/implements.h>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace typeflow::tsf {

// The message only wakes the STA. Never take an index or pointer from it.
inline constexpr UINT WM_TYPEFLOW_PAGE_ACTION = WM_APP + 0x108;
inline constexpr int kPickCandidate = 0x10000;
inline constexpr int kHighlightCandidate = 0x10010;

struct CandidateTarget {
    HWND window;
    int64_t epoch;
    int64_t seq;
};

// Rime supplies one page at a time. TSF indices always refer to the visible,
// reranked page, just like the number keys sent to the desktop process.
class CandidatePage final : public Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>,
    Microsoft::WRL::ChainInterfaces<ITfCandidateListUIElementBehavior, ITfCandidateListUIElement, ITfUIElement>> {
public:
    CandidatePage();
    ~CandidatePage() override;
    STDMETHODIMP GetDescription(BSTR* result) override;
    STDMETHODIMP GetGUID(GUID* result) override;
    STDMETHODIMP Show(BOOL show) override;
    STDMETHODIMP IsShown(BOOL* result) override;
    STDMETHODIMP GetUpdatedFlags(DWORD* result) override;
    STDMETHODIMP GetDocumentMgr(ITfDocumentMgr** result) override;
    STDMETHODIMP GetCount(UINT* result) override;
    STDMETHODIMP GetSelection(UINT* result) override;
    STDMETHODIMP GetString(UINT index, BSTR* result) override;
    STDMETHODIMP GetPageIndex(UINT* indices, UINT size, UINT* count) override;
    STDMETHODIMP SetPageIndex(UINT* indices, UINT count) override;
    STDMETHODIMP GetCurrentPage(UINT* result) override;
    STDMETHODIMP SetSelection(UINT index) override;
    STDMETHODIMP Finalize() override;
    STDMETHODIMP Abort() override;

private:
    friend class CandidateUI;
    HRESULT Queue(int key);
    const DWORD thread = GetCurrentThreadId();
    CandidateTarget target{};
    int pending = 0;
    bool closed = false;
    bool updating = false;
    Microsoft::WRL::ComPtr<ITfDocumentMgr> document;
    std::vector<std::wstring> items;
    std::vector<UINT> pages;
    UINT selected = 0;
    BOOL shown = FALSE;
    std::function<void(bool)> visibility;
};

class CandidateUI {
public:
    ~CandidateUI() { End(); }
    void Update(ITfUIElementMgr* manager, ITfDocumentMgr* document, std::vector<std::wstring> items,
                UINT selected, bool allowFallback, std::function<void(bool)> visibility, CandidateTarget target);
    int TakeAction(CandidateTarget target);
    void End();

private:
    Microsoft::WRL::ComPtr<ITfUIElementMgr> owner;
    Microsoft::WRL::ComPtr<CandidatePage> page;
    DWORD id = TF_INVALID_UIELEMENTID;
};

} // namespace typeflow::tsf
