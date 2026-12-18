#pragma once

#include <windows.h>
#include <msctf.h>
#include <wrl/client.h>
#include "CandidateUI.h"
#include "LocalMode.h"

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace typeflow::tsf {

inline constexpr UINT WM_TYPEFLOW_CANDIDATE = WM_APP + 0x104;
inline constexpr UINT WM_TYPEFLOW_TAKE_COMMAND = WM_APP + 0x109;
static_assert(WM_TYPEFLOW_TAKE_COMMAND != WM_TYPEFLOW_PAGE_ACTION);
inline constexpr UINT WM_TYPEFLOW_PREVIEW = WM_APP + 0x103;
inline constexpr UINT WM_TYPEFLOW_TRIGGER = WM_APP + 0x101;
inline constexpr UINT WM_TYPEFLOW_APPLY_RESULT = WM_APP + 0x102;
inline constexpr int kDeleteCandidate = 0x10020;
inline constexpr int kPickPrediction = 0x10030;

struct TransformResultPayload {
    uint64_t seq = 0;
    HWND focusHwnd = nullptr;
    std::wstring originalText;
    std::wstring convertedText;
    std::vector<std::wstring> candidates;
    std::string requestId;
    int latencyMs = 0;
    bool timingTracked = false;
};

class TextService final
    : public ITfTextInputProcessorEx,
      public ITfThreadMgrEventSink,
      public ITfKeyEventSink,
      public ITfCompositionSink {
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

    STDMETHODIMP OnCompositionTerminated(TfEditCookie ec, ITfComposition* composition) override;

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
    static void SendFeedbackAsync(
        std::string requestId,
        std::string outcome,
        int selectedIndex,
        std::wstring original,
        std::wstring rejected,
        std::wstring accepted
    ) noexcept;
    static void NotifyHudStateAsync(std::string action, int selectedIndex = -1) noexcept;
    static HWND GetCurrentFocusHwnd() noexcept;

    bool CreateMessageWindow() noexcept;
    void DestroyMessageWindow() noexcept;

    bool InitThreadMgrEventSink() noexcept;
    void UninitThreadMgrEventSink() noexcept;
    bool InitKeyEventSink() noexcept;
    void UninitKeyEventSink() noexcept;

    void ResetState() noexcept;
    uint64_t AdvanceRequestSequence() noexcept;
    void FinalizePendingCandidateSession(bool hideHud) noexcept;
    bool IsUndoEsc(WPARAM wParam) const noexcept;
    bool TryGetCandidateSwitchIndex(WPARAM wParam, size_t& outIndex) const noexcept;
    bool TryGetCaretRect(RECT& outRect) noexcept;

    void ObservePassthrough(WPARAM vk, LPARAM flags, bool testing);
    LONG observedTime = -1;
    WPARAM observedKey = 0;
    LPARAM observedFlags = 0;
    void TrackPassthroughKeyDown(WPARAM wParam, LPARAM lParam);
    void StartAsyncTransform(const std::string& action, int64_t triggerTimestamp);
    void OnTriggerTransform(WPARAM actionCode, LPARAM triggerTimestamp);
    void OnApplyTransformResult(TransformResultPayload* rawPayload);
    void SwitchCandidate(ITfContext* pic, size_t targetIndex);
    void PerformUndo(ITfContext* pic);
    bool RequestReplaceTextAsync(
        ITfContext* pic,
        LONG charsToReplace,
        const std::wstring& replacement,
        std::weak_ptr<const std::string> timingRequest = {}
    );

    LocalMode localMode;
    HWND gamePassthrough = nullptr;
    HANDLE commandSignal = nullptr;
    bool deferredCommand = false;
    std::string signalId;
    void WatchCommands(const std::string& id);
    void TakeCommand();
    bool afterDigit = false, ending = false;
    bool uiLess = false;
    CandidateUI candidateUI;
    HWND LocalFocusWindow() const noexcept;
    int64_t localEpoch = 0, localSeq = 0;
    HWND localFocus = nullptr;
    Microsoft::WRL::ComPtr<ITfRange> aiCaret;
    bool CaptureAiCaret();
    Microsoft::WRL::ComPtr<ITfContext> localContext;
    Microsoft::WRL::ComPtr<ITfComposition> composition;
    int LocalKeyCode(WPARAM vk, LPARAM flags);
    bool localBusy = false, deferredAction = false;
    int predictionCount = 0;
    bool HasLocalFocus(ITfContext* context) const;
    bool HandleLocalKey(ITfContext* context, int key);
    bool ProcessLocalKey(ITfContext* context, int key);
    enum class LocalWrite { Rejected, Uncertain, Applied };
    LocalWrite WriteLocal(ITfContext* context, const std::wstring& commit,
                          const std::wstring& preedit, bool watchTail = false, int caretBack = 0, bool autoSpace = false);
    void ReleaseLocal();
    bool AllowsLocalInput(ITfContext* context);
    void CheckTail();
    void ClearTail();
    Microsoft::WRL::ComPtr<ITfRange> englishSpace;
    Microsoft::WRL::ComPtr<ITfRange> tailRange;
    Microsoft::WRL::ComPtr<ITfContext> tailContext;
    std::wstring tailWord;
    ULONGLONG tailDeadline = 0;
    int backspaces = 0;
    LONG m_cRef;
    ITfThreadMgr* m_pThreadMgr;
    TfClientId m_tfClientId;
    DWORD m_dwThreadMgrEventSinkCookie;
    HWND m_msgHwnd;

    uint64_t m_requestSeq;
    std::shared_ptr<const std::string> m_pendingTimingRequest;
    std::wstring m_buffer;
    std::wstring m_lastOriginal;
    std::vector<std::wstring> m_candidates;
    size_t m_selectedIndex;
    std::string m_requestId;
    LONG m_lastReplacedLen;
    bool m_canUndo;
    bool m_feedbackSent;
};

} // namespace typeflow::tsf
