#pragma once

#include <windows.h>
#include <msctf.h>

#include <cstdint>
#include <string>

namespace typeflow::tsf {

inline constexpr UINT WM_TYPEFLOW_TRIGGER = WM_APP + 0x101;
inline constexpr UINT WM_TYPEFLOW_APPLY_RESULT = WM_APP + 0x102;

struct TransformResultPayload {
    uint64_t seq = 0;
    HWND focusHwnd = nullptr;
    std::wstring originalText;
    std::wstring convertedText;
};

class TextService final
    : public ITfTextInputProcessorEx,
      public ITfThreadMgrEventSink,
      public ITfKeyEventSink {
public:
    TextService() noexcept;
    ~TextService() noexcept;

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppvObj) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    // ITfTextInputProcessor
    STDMETHODIMP Activate(ITfThreadMgr* ptim, TfClientId tid) override;
    STDMETHODIMP Deactivate() override;

    // ITfTextInputProcessorEx
    STDMETHODIMP ActivateEx(ITfThreadMgr* ptim, TfClientId tid, DWORD dwFlags) override;

    // ITfThreadMgrEventSink
    STDMETHODIMP OnInitDocumentMgr(ITfDocumentMgr* pdim) override;
    STDMETHODIMP OnUninitDocumentMgr(ITfDocumentMgr* pdim) override;
    STDMETHODIMP OnSetFocus(ITfDocumentMgr* pdimFocus, ITfDocumentMgr* pdimPrevFocus) override;
    STDMETHODIMP OnPushContext(ITfContext* pic) override;
    STDMETHODIMP OnPopContext(ITfContext* pic) override;

    // ITfKeyEventSink
    STDMETHODIMP OnSetFocus(BOOL fForeground) override;
    STDMETHODIMP OnTestKeyDown(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnTestKeyUp(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnKeyDown(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnKeyUp(ITfContext* pic, WPARAM wParam, LPARAM lParam, BOOL* pfEaten) override;
    STDMETHODIMP OnPreservedKey(ITfContext* pic, REFGUID rguid, BOOL* pfEaten) override;

private:
    static constexpr size_t kMaxBufferChars = 512;
    static constexpr wchar_t kMsgWndClassName[] = L"TypeFlowTsfMsgWnd";

    static LRESULT CALLBACK MessageWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam);
    static void NotifyFocusAsync(bool active, HWND focusHwnd, HWND msgHwnd) noexcept;
    static HWND GetCurrentFocusHwnd() noexcept;

    bool CreateMessageWindow() noexcept;
    void DestroyMessageWindow() noexcept;

    bool InitThreadMgrEventSink() noexcept;
    void UninitThreadMgrEventSink() noexcept;
    bool InitKeyEventSink() noexcept;
    void UninitKeyEventSink() noexcept;

    void ResetState() noexcept;
    bool IsAltEnter(WPARAM wParam) const noexcept;
    bool IsUndoEsc(WPARAM wParam) const noexcept;

    void TrackPassthroughKeyDown(WPARAM wParam, LPARAM lParam);
    void StartAsyncTransform(const std::string& action);
    void OnTriggerTransform(WPARAM actionCode);
    void OnApplyTransformResult(TransformResultPayload* rawPayload);
    void PerformUndo(ITfContext* pic);
    bool RequestReplaceTextAsync(ITfContext* pic, LONG charsToReplace, const std::wstring& replacement);

    LONG m_cRef;
    ITfThreadMgr* m_pThreadMgr;
    TfClientId m_tfClientId;
    DWORD m_dwThreadMgrEventSinkCookie;
    HWND m_msgHwnd;

    uint64_t m_requestSeq;
    std::wstring m_buffer;
    std::wstring m_lastOriginal;
    LONG m_lastReplacedLen;
    bool m_canUndo;
};

} // namespace typeflow::tsf
