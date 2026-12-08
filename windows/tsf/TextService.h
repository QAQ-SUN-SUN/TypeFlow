#pragma once

#include <windows.h>
#include <msctf.h>

#include <string>

namespace typeflow::tsf {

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

    bool InitThreadMgrEventSink() noexcept;
    void UninitThreadMgrEventSink() noexcept;
    bool InitKeyEventSink() noexcept;
    void UninitKeyEventSink() noexcept;

    void ResetState() noexcept;
    bool IsPlainCapsLock(WPARAM wParam) const noexcept;
    bool IsAltEnter(WPARAM wParam) const noexcept;
    bool IsUndoEsc(WPARAM wParam) const noexcept;
    bool ConsumeSyntheticCapsLock(bool isKeyUp) noexcept;
    void RestoreCapsLockToggle() noexcept;

    void TrackPassthroughKeyDown(WPARAM wParam, LPARAM lParam);
    void PerformConvert(ITfContext* pic);
    void PerformUndo(ITfContext* pic);
    bool RequestReplaceText(ITfContext* pic, LONG charsToReplace, const std::wstring& replacement);

    LONG m_cRef;
    ITfThreadMgr* m_pThreadMgr;
    TfClientId m_tfClientId;
    DWORD m_dwThreadMgrEventSinkCookie;

    std::wstring m_buffer;
    std::wstring m_lastOriginal;
    LONG m_lastReplacedLen;
    bool m_canUndo;
    bool m_ateCapsLockDown;
    bool m_isConverting;
    int m_syntheticCapsDownRemaining;
    int m_syntheticCapsUpRemaining;
    ULONGLONG m_syntheticCapsDeadline;
};

} // namespace typeflow::tsf
