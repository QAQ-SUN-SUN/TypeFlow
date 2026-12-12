#pragma once

#include <windows.h>
#include <msctf.h>
#include <wrl/implements.h>
#include <functional>
#include <string>
#include <vector>

namespace typeflow::tsf {

// Rime supplies one page at a time. TSF indices always refer to the visible,
// reranked page, just like the number keys sent to the desktop process.
class CandidatePage final : public Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>,
    Microsoft::WRL::ChainInterfaces<ITfCandidateListUIElement, ITfUIElement>> {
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

private:
    friend class CandidateUI;
    Microsoft::WRL::ComPtr<ITfDocumentMgr> document;
    std::vector<std::wstring> items;
    std::vector<UINT> pages;
    UINT selected = 0;
    BOOL shown = FALSE;
    std::function<void(bool)> visibility;
};

class CandidateUI {
public:
    void Update(ITfUIElementMgr* manager, ITfDocumentMgr* document, std::vector<std::wstring> items,
                UINT selected, bool allowFallback, std::function<void(bool)> visibility);
    void End();

private:
    Microsoft::WRL::ComPtr<ITfUIElementMgr> owner;
    Microsoft::WRL::ComPtr<CandidatePage> page;
    DWORD id = TF_INVALID_UIELEMENTID;
};

} // namespace typeflow::tsf
