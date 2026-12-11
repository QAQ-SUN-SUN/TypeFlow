#include "TextService.h"

#include "ClassFactory.h"
#include "EditSession.h"
#include "PipeBridge.h"

#include <iterator>
#include <memory>
#include <new>
#include <thread>
#include <utility>

namespace typeflow::tsf {
namespace {

bool IsKeyDown(int vk) noexcept {
    return (GetKeyState(vk) & 0x8000) != 0;
}

bool IsModifierKey(WPARAM vk) noexcept {
    switch (vk) {
        case VK_SHIFT:
        case VK_LSHIFT:
        case VK_RSHIFT:
        case VK_CONTROL:
        case VK_LCONTROL:
        case VK_RCONTROL:
        case VK_MENU:
        case VK_LMENU:
        case VK_RMENU:
        case VK_CAPITAL:
        case VK_NUMLOCK:
        case VK_SCROLL:
            return true;
        default:
            return false;
    }
}

bool IsBoundaryKey(WPARAM vk) noexcept {
    switch (vk) {
        case VK_RETURN:
        case VK_TAB:
        case VK_ESCAPE:
        case VK_LEFT:
        case VK_RIGHT:
        case VK_UP:
        case VK_DOWN:
        case VK_HOME:
        case VK_END:
        case VK_PRIOR:
        case VK_NEXT:
        case VK_DELETE:
        case VK_INSERT:
            return true;
        default:
            return false;
    }
}

const char* ActionCodeToName(WPARAM actionCode) noexcept {
    switch (actionCode) {
        case 1:
            return "polish";
        case 2:
            return "translate";
        case 0:
        default:
            return "convert";
    }
}

int64_t MonotonicTimestamp() noexcept {
    LARGE_INTEGER timestamp{};
    QueryPerformanceCounter(&timestamp);
    return timestamp.QuadPart;
}

struct DllRefGuard final {
    DllRefGuard() noexcept = default;
    ~DllRefGuard() noexcept { DllRelease(); }
    DllRefGuard(const DllRefGuard&) = delete;
    DllRefGuard& operator=(const DllRefGuard&) = delete;
};

} // namespace

TextService::TextService() noexcept
    : m_cRef(1),
      m_pThreadMgr(nullptr),
      m_tfClientId(TF_CLIENTID_NULL),
      m_dwThreadMgrEventSinkCookie(TF_INVALID_COOKIE),
      m_msgHwnd(nullptr),
      m_requestSeq(0),
      m_selectedIndex(0),
      m_lastReplacedLen(0),
      m_canUndo(false),
      m_feedbackSent(false) {
    DllAddRef();
}

TextService::~TextService() noexcept {
    Deactivate();
    DllRelease();
}

// ---------------------------------------------------------------------------
// IUnknown
// ---------------------------------------------------------------------------

STDMETHODIMP TextService::QueryInterface(REFIID riid, void** ppvObj) {
    if (ppvObj == nullptr) {
        return E_INVALIDARG;
    }
    *ppvObj = nullptr;

    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_ITfTextInputProcessorEx)) {
        *ppvObj = static_cast<ITfTextInputProcessorEx*>(this);
    } else if (IsEqualIID(riid, IID_ITfTextInputProcessor)) {
        *ppvObj = static_cast<ITfTextInputProcessor*>(this);
    } else if (IsEqualIID(riid, IID_ITfThreadMgrEventSink)) {
        *ppvObj = static_cast<ITfThreadMgrEventSink*>(this);
    } else if (IsEqualIID(riid, IID_ITfKeyEventSink)) {
        *ppvObj = static_cast<ITfKeyEventSink*>(this);
    }

    if (*ppvObj != nullptr) {
        AddRef();
        return S_OK;
    }
    return E_NOINTERFACE;
}

STDMETHODIMP_(ULONG) TextService::AddRef() {
    return static_cast<ULONG>(InterlockedIncrement(&m_cRef));
}

STDMETHODIMP_(ULONG) TextService::Release() {
    const LONG count = InterlockedDecrement(&m_cRef);
    if (count == 0) {
        delete this;
    }
    return static_cast<ULONG>(count);
}

// ---------------------------------------------------------------------------
// ITfTextInputProcessor / ITfTextInputProcessorEx
// ---------------------------------------------------------------------------

STDMETHODIMP TextService::Activate(ITfThreadMgr* ptim, TfClientId tid) {
    return ActivateEx(ptim, tid, 0);
}

STDMETHODIMP TextService::ActivateEx(ITfThreadMgr* ptim, TfClientId tid, DWORD /*dwFlags*/) {
    if (ptim == nullptr) {
        return E_INVALIDARG;
    }

    if (m_pThreadMgr != nullptr) {
        Deactivate();
    }

    m_pThreadMgr = ptim;
    m_pThreadMgr->AddRef();
    m_tfClientId = tid;
    ResetState();

    if (!CreateMessageWindow() || !InitThreadMgrEventSink() || !InitKeyEventSink()) {
        Deactivate();
        return E_FAIL;
    }

    NotifyFocusAsync(true, GetCurrentFocusHwnd(), m_msgHwnd);
    return S_OK;
}

STDMETHODIMP TextService::Deactivate() {
    const HWND oldMsgHwnd = m_msgHwnd;
    const bool wasActive = (m_pThreadMgr != nullptr || oldMsgHwnd != nullptr);

    UninitKeyEventSink();
    UninitThreadMgrEventSink();
    ResetState();
    DestroyMessageWindow();

    if (m_pThreadMgr != nullptr) {
        m_pThreadMgr->Release();
        m_pThreadMgr = nullptr;
    }
    m_tfClientId = TF_CLIENTID_NULL;

    if (wasActive) {
        NotifyFocusAsync(false, nullptr, oldMsgHwnd);
    }
    return S_OK;
}

// ---------------------------------------------------------------------------
// ITfThreadMgrEventSink
// ---------------------------------------------------------------------------

STDMETHODIMP TextService::OnInitDocumentMgr(ITfDocumentMgr* /*pdim*/) {
    return S_OK;
}

STDMETHODIMP TextService::OnUninitDocumentMgr(ITfDocumentMgr* /*pdim*/) {
    return S_OK;
}

STDMETHODIMP TextService::OnSetFocus(ITfDocumentMgr* pdimFocus, ITfDocumentMgr* /*pdimPrevFocus*/) {
    ResetState();
    const bool active = (pdimFocus != nullptr);
    NotifyFocusAsync(active, active ? GetCurrentFocusHwnd() : nullptr, m_msgHwnd);
    return S_OK;
}

STDMETHODIMP TextService::OnPushContext(ITfContext* /*pic*/) {
    return S_OK;
}

STDMETHODIMP TextService::OnPopContext(ITfContext* /*pic*/) {
    ResetState();
    return S_OK;
}

// ---------------------------------------------------------------------------
// ITfKeyEventSink
// ---------------------------------------------------------------------------

STDMETHODIMP TextService::OnSetFocus(BOOL fForeground) {
    if (!fForeground) {
        ResetState();
    }
    NotifyFocusAsync(fForeground != FALSE, fForeground ? GetCurrentFocusHwnd() : nullptr, m_msgHwnd);
    return S_OK;
}

STDMETHODIMP TextService::OnTestKeyDown(
    ITfContext* /*pic*/,
    WPARAM wParam,
    LPARAM /*lParam*/,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }

    // Built-in fuse: degrade immediately to 100% pass-through when daemon is offline.
    if (!PipeBridge::IsDaemonAlive()) {
        *pfEaten = FALSE;
        return S_OK;
    }

    if (IsUndoEsc(wParam)) {
        *pfEaten = TRUE;
        return S_OK;
    }

    size_t targetIndex = 0;
    if (TryGetCandidateSwitchIndex(wParam, targetIndex)) {
        *pfEaten = TRUE;
        return S_OK;
    }

    *pfEaten = FALSE;
    return S_OK;
}

STDMETHODIMP TextService::OnTestKeyUp(
    ITfContext* /*pic*/,
    WPARAM /*wParam*/,
    LPARAM /*lParam*/,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }

    if (!PipeBridge::IsDaemonAlive()) {
        *pfEaten = FALSE;
        return S_OK;
    }

    *pfEaten = FALSE;
    return S_OK;
}

STDMETHODIMP TextService::OnKeyDown(
    ITfContext* pic,
    WPARAM wParam,
    LPARAM lParam,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }
    *pfEaten = FALSE;

    // Built-in fuse: degrade immediately to 100% pass-through when daemon is offline.
    if (!PipeBridge::IsDaemonAlive()) {
        return S_OK;
    }

    if (IsUndoEsc(wParam)) {
        *pfEaten = TRUE;
        if (pic != nullptr) {
            PerformUndo(pic);
        }
        return S_OK;
    }

    size_t targetIndex = 0;
    if (TryGetCandidateSwitchIndex(wParam, targetIndex)) {
        *pfEaten = TRUE;
        if (pic != nullptr) {
            SwitchCandidate(pic, targetIndex);
        }
        return S_OK;
    }

    // Normal keys pass straight through to the host application while we track
    // the pre-caret buffer in microseconds for async conversion.
    TrackPassthroughKeyDown(wParam, lParam);
    return S_OK;
}

STDMETHODIMP TextService::OnKeyUp(
    ITfContext* /*pic*/,
    WPARAM /*wParam*/,
    LPARAM /*lParam*/,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }

    if (!PipeBridge::IsDaemonAlive()) {
        *pfEaten = FALSE;
        return S_OK;
    }

    *pfEaten = FALSE;
    return S_OK;
}

STDMETHODIMP TextService::OnPreservedKey(
    ITfContext* /*pic*/,
    REFGUID /*rguid*/,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }
    *pfEaten = FALSE;
    return S_OK;
}

// ---------------------------------------------------------------------------
// Thread-local hidden message window
// ---------------------------------------------------------------------------

LRESULT CALLBACK TextService::MessageWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    if (msg == WM_NCCREATE) {
        const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lParam);
        if (cs != nullptr) {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    auto* self = reinterpret_cast<TextService*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (msg == WM_TYPEFLOW_APPLY_RESULT) {
        auto* payload = reinterpret_cast<TransformResultPayload*>(lParam);
        if (self != nullptr) {
            self->OnApplyTransformResult(payload);
        } else {
            delete payload;
        }
        return 0;
    }

    if (msg == WM_TYPEFLOW_CANDIDATE) {
        if (!self || !self->m_canUndo || !self->m_pThreadMgr || !GetFocus()) return 0;
        ITfDocumentMgr* document = nullptr;
        if (SUCCEEDED(self->m_pThreadMgr->GetFocus(&document)) && document) {
            ITfContext* context = nullptr;
            if (SUCCEEDED(document->GetTop(&context)) && context) {
                if (wParam == 0) self->PerformUndo(context);
                else self->SwitchCandidate(context, wParam - 1);
                context->Release();
            }
            document->Release();
        }
        return 0;
    }
    if (msg == WM_TYPEFLOW_PREVIEW) {
        if (self != nullptr) self->OnTriggerTransform(3, 0);
        return 0;
    }

    if (msg == WM_TYPEFLOW_TRIGGER) {
        if (self != nullptr) {
            self->OnTriggerTransform(wParam, lParam);
        }
        return 0;
    }

    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

bool TextService::CreateMessageWindow() noexcept {
    if (m_msgHwnd != nullptr) {
        return true;
    }

    HINSTANCE hInst = GetModuleInstance();
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = &TextService::MessageWndProc;
    wc.hInstance = hInst;
    wc.lpszClassName = kMsgWndClassName;

    if (RegisterClassExW(&wc) == 0 && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        return false;
    }

    m_msgHwnd = CreateWindowExW(
        0,
        kMsgWndClassName,
        L"",
        0,
        0,
        0,
        0,
        0,
        HWND_MESSAGE,
        nullptr,
        hInst,
        this
    );
    return m_msgHwnd != nullptr;
}

void TextService::DestroyMessageWindow() noexcept {
    if (m_msgHwnd == nullptr) {
        return;
    }

    // Drain any queued apply-result payloads so nothing leaks on window teardown.
    MSG msg{};
    while (PeekMessageW(&msg, m_msgHwnd, WM_TYPEFLOW_APPLY_RESULT, WM_TYPEFLOW_APPLY_RESULT, PM_REMOVE)) {
        auto* payload = reinterpret_cast<TransformResultPayload*>(msg.lParam);
        delete payload;
    }

    SetWindowLongPtrW(m_msgHwnd, GWLP_USERDATA, 0);
    DestroyWindow(m_msgHwnd);
    m_msgHwnd = nullptr;
}

void TextService::NotifyFocusAsync(bool active, HWND focusHwnd, HWND msgHwnd) noexcept {
    if (!PipeBridge::IsDaemonAlive()) {
        return;
    }

    const DWORD pid = GetCurrentProcessId();
    DllAddRef();
    try {
        std::thread([active, focusHwnd, msgHwnd, pid]() noexcept {
            DllRefGuard dllGuard;
            PipeBridge::NotifyFocus(active, focusHwnd, msgHwnd, pid);
        }).detach();
    } catch (...) {
        DllRelease();
    }
}

void TextService::SendFeedbackAsync(
    std::string requestId,
    std::string outcome,
    int selectedIndex,
    std::wstring original,
    std::wstring rejected,
    std::wstring accepted
) noexcept {
    if (outcome.empty() || !PipeBridge::IsDaemonAlive()) {
        return;
    }

    DllAddRef();
    try {
        std::thread([
            requestId = std::move(requestId),
            outcome = std::move(outcome),
            selectedIndex,
            original = std::move(original),
            rejected = std::move(rejected),
            accepted = std::move(accepted)
        ]() noexcept {
            DllRefGuard dllGuard;
            PipeBridge::SendFeedback(
                requestId,
                outcome,
                selectedIndex,
                original,
                rejected,
                accepted
            );
        }).detach();
    } catch (...) {
        DllRelease();
    }
}

void TextService::NotifyHudStateAsync(std::string action, int selectedIndex) noexcept {
    if (action.empty() || !PipeBridge::IsDaemonAlive()) {
        return;
    }

    DllAddRef();
    try {
        std::thread([action = std::move(action), selectedIndex]() noexcept {
            DllRefGuard dllGuard;
            PipeBridge::NotifyHudState(action, selectedIndex);
        }).detach();
    } catch (...) {
        DllRelease();
    }
}

HWND TextService::GetCurrentFocusHwnd() noexcept {
    HWND hwnd = GetFocus();
    if (hwnd == nullptr) {
        hwnd = GetForegroundWindow();
    }
    return hwnd;
}

// ---------------------------------------------------------------------------
// TSF sink helpers
// ---------------------------------------------------------------------------

bool TextService::InitThreadMgrEventSink() noexcept {
    if (m_pThreadMgr == nullptr) {
        return false;
    }

    ITfSource* pSource = nullptr;
    HRESULT hr = m_pThreadMgr->QueryInterface(IID_ITfSource, reinterpret_cast<void**>(&pSource));
    if (FAILED(hr) || pSource == nullptr) {
        return false;
    }

    hr = pSource->AdviseSink(
        IID_ITfThreadMgrEventSink,
        static_cast<ITfThreadMgrEventSink*>(this),
        &m_dwThreadMgrEventSinkCookie
    );
    pSource->Release();

    if (FAILED(hr)) {
        m_dwThreadMgrEventSinkCookie = TF_INVALID_COOKIE;
        return false;
    }
    return true;
}

void TextService::UninitThreadMgrEventSink() noexcept {
    if (m_dwThreadMgrEventSinkCookie == TF_INVALID_COOKIE || m_pThreadMgr == nullptr) {
        return;
    }

    ITfSource* pSource = nullptr;
    if (SUCCEEDED(m_pThreadMgr->QueryInterface(IID_ITfSource, reinterpret_cast<void**>(&pSource))) &&
        pSource != nullptr) {
        pSource->UnadviseSink(m_dwThreadMgrEventSinkCookie);
        pSource->Release();
    }
    m_dwThreadMgrEventSinkCookie = TF_INVALID_COOKIE;
}

bool TextService::InitKeyEventSink() noexcept {
    if (m_pThreadMgr == nullptr) {
        return false;
    }

    ITfKeystrokeMgr* pKeystrokeMgr = nullptr;
    HRESULT hr = m_pThreadMgr->QueryInterface(IID_ITfKeystrokeMgr, reinterpret_cast<void**>(&pKeystrokeMgr));
    if (FAILED(hr) || pKeystrokeMgr == nullptr) {
        return false;
    }

    hr = pKeystrokeMgr->AdviseKeyEventSink(
        m_tfClientId,
        static_cast<ITfKeyEventSink*>(this),
        TRUE
    );
    pKeystrokeMgr->Release();
    return SUCCEEDED(hr);
}

void TextService::UninitKeyEventSink() noexcept {
    if (m_pThreadMgr == nullptr || m_tfClientId == TF_CLIENTID_NULL) {
        return;
    }

    ITfKeystrokeMgr* pKeystrokeMgr = nullptr;
    if (SUCCEEDED(m_pThreadMgr->QueryInterface(IID_ITfKeystrokeMgr, reinterpret_cast<void**>(&pKeystrokeMgr))) &&
        pKeystrokeMgr != nullptr) {
        pKeystrokeMgr->UnadviseKeyEventSink(m_tfClientId);
        pKeystrokeMgr->Release();
    }
}

// ---------------------------------------------------------------------------
// Input buffer & async transform helpers
// ---------------------------------------------------------------------------

uint64_t TextService::AdvanceRequestSequence() noexcept {
    m_pendingTimingRequest.reset();
    return ++m_requestSeq;
}

void TextService::ResetState() noexcept {
    FinalizePendingCandidateSession(true);
    AdvanceRequestSequence();
    m_buffer.clear();
}

void TextService::FinalizePendingCandidateSession(bool hideHud) noexcept {
    if (m_canUndo && !m_candidates.empty()) {
        bool sentFeedback = false;
        if (!m_feedbackSent) {
            m_feedbackSent = true;
            sentFeedback = true;
            const std::string outcome = (m_selectedIndex == 0) ? "accepted_first" : "accepted_other";
            const std::wstring rejected = m_candidates[0];
            const std::wstring accepted =
                (m_selectedIndex < m_candidates.size()) ? m_candidates[m_selectedIndex] : m_candidates[0];
            SendFeedbackAsync(
                m_requestId,
                outcome,
                static_cast<int>(m_selectedIndex),
                m_lastOriginal,
                rejected,
                accepted
            );
        }
        if (hideHud && !sentFeedback) {
            NotifyHudStateAsync("hide");
        }
    }

    m_lastOriginal.clear();
    m_candidates.clear();
    m_selectedIndex = 0;
    m_requestId.clear();
    m_lastReplacedLen = 0;
    m_canUndo = false;
    m_feedbackSent = false;
}

bool TextService::IsUndoEsc(WPARAM wParam) const noexcept {
    return wParam == VK_ESCAPE &&
           m_canUndo &&
           m_lastReplacedLen > 0 &&
           !IsKeyDown(VK_CONTROL) &&
           !IsKeyDown(VK_MENU) &&
           !IsKeyDown(VK_SHIFT);
}

bool TextService::TryGetCandidateSwitchIndex(WPARAM wParam, size_t& outIndex) const noexcept {
    if (!m_canUndo || m_lastReplacedLen <= 0 || m_candidates.empty()) {
        return false;
    }

    if (IsKeyDown(VK_CONTROL) || IsKeyDown(VK_MENU) || IsKeyDown(VK_SHIFT) ||
        IsKeyDown(VK_LWIN) || IsKeyDown(VK_RWIN)) {
        return false;
    }

    if (wParam >= static_cast<WPARAM>('1') && wParam <= static_cast<WPARAM>('4')) {
        const size_t idx = static_cast<size_t>(wParam - static_cast<WPARAM>('1'));
        if (idx < m_candidates.size()) {
            outIndex = idx;
            return true;
        }
        return false;
    }

    if (m_candidates.size() > 1) {
        if (wParam == VK_DOWN) {
            outIndex = (m_selectedIndex + 1) % m_candidates.size();
            return true;
        }
        if (wParam == VK_UP) {
            outIndex = (m_selectedIndex + m_candidates.size() - 1) % m_candidates.size();
            return true;
        }
    }

    return false;
}

bool TextService::TryGetCaretRect(RECT& outRect) noexcept {
    outRect = RECT{};
    if (m_pThreadMgr == nullptr || m_tfClientId == TF_CLIENTID_NULL) {
        return false;
    }

    ITfDocumentMgr* pDocMgr = nullptr;
    HRESULT hr = m_pThreadMgr->GetFocus(&pDocMgr);
    if (FAILED(hr) || pDocMgr == nullptr) {
        return false;
    }

    ITfContext* pContext = nullptr;
    hr = pDocMgr->GetTop(&pContext);
    pDocMgr->Release();
    if (FAILED(hr) || pContext == nullptr) {
        return false;
    }

    RECT rc{};
    bool succeeded = false;
    auto* session = new (std::nothrow) GetCaretRectEditSession(pContext, &rc, &succeeded);
    if (session == nullptr) {
        pContext->Release();
        return false;
    }

    HRESULT hrSession = E_FAIL;
    hr = pContext->RequestEditSession(
        m_tfClientId,
        session,
        TF_ES_SYNC | TF_ES_READ,
        &hrSession
    );
    session->Release();
    pContext->Release();

    if (FAILED(hr) || FAILED(hrSession) || !succeeded) {
        return false;
    }

    const LONG width = rc.right - rc.left;
    const LONG height = rc.bottom - rc.top;
    if (width <= 0 && height <= 0 && rc.left == 0 && rc.top == 0) {
        return false;
    }

    outRect = rc;
    return true;
}

void TextService::TrackPassthroughKeyDown(WPARAM wParam, LPARAM lParam) {
    if (IsModifierKey(wParam)) {
        return;
    }

    if (wParam == VK_BACK) {
        FinalizePendingCandidateSession(true);
        if (!m_buffer.empty()) {
            AdvanceRequestSequence();
            const wchar_t last = m_buffer.back();
            m_buffer.pop_back();
            // Pop paired high surrogate if the removed code unit was a low surrogate.
            if (last >= 0xDC00 && last <= 0xDFFF && !m_buffer.empty()) {
                const wchar_t prev = m_buffer.back();
                if (prev >= 0xD800 && prev <= 0xDBFF) {
                    m_buffer.pop_back();
                }
            }
        }
        return;
    }

    if (IsKeyDown(VK_CONTROL) || IsKeyDown(VK_MENU) || IsBoundaryKey(wParam)) {
        ResetState();
        return;
    }

    BYTE keyState[256] = {};
    if (!GetKeyboardState(keyState)) {
        return;
    }

    const UINT scanCode = static_cast<UINT>((lParam >> 16) & 0xFF);
    wchar_t chars[8] = {};
    // Flag 0x4 (Windows 10 1607+) prevents mutating the active keyboard dead-key state.
    const int count = ToUnicodeEx(
        static_cast<UINT>(wParam),
        scanCode,
        keyState,
        chars,
        static_cast<int>(std::size(chars)),
        0x4,
        GetKeyboardLayout(0)
    );
    if (count <= 0) {
        return;
    }

    FinalizePendingCandidateSession(true);

    bool appended = false;
    for (int i = 0; i < count; ++i) {
        const wchar_t ch = chars[i];
        if (ch >= 0x20 && ch != 0x7F) {
            m_buffer.push_back(ch);
            appended = true;
        }
    }

    if (appended) {
        AdvanceRequestSequence();
    }

    if (m_buffer.size() > kMaxBufferChars) {
        m_buffer.erase(0, m_buffer.size() - kMaxBufferChars);
    }
}

void TextService::OnTriggerTransform(WPARAM actionCode, LPARAM triggerTimestamp) {
    if (m_buffer.empty() || !PipeBridge::IsDaemonAlive()) {
        return;
    }
    if (actionCode == 3) {
        if (m_buffer.size() < 6) return;
        const HWND focus = GetCurrentFocusHwnd();
        DllAddRef();
        try {
            std::thread([text = m_buffer, focus]() {
                DllRefGuard guard;
                PipeBridge::RequestTransform(text, "preview", focus, 0);
            }).detach();
        } catch (...) {
            DllRelease();
        }
        return;
    }
    StartAsyncTransform(
        ActionCodeToName(actionCode),
        triggerTimestamp > 0 ? static_cast<int64_t>(triggerTimestamp) : MonotonicTimestamp()
    );
}

void TextService::StartAsyncTransform(const std::string& action, int64_t triggerTimestamp) {
    if (m_buffer.empty() || m_msgHwnd == nullptr || !PipeBridge::IsDaemonAlive()) {
        return;
    }

    FinalizePendingCandidateSession(false);

    const uint64_t seq = AdvanceRequestSequence();
    std::wstring original = m_buffer;
    const HWND msgHwnd = m_msgHwnd;
    const HWND focusHwnd = GetCurrentFocusHwnd();
    RECT caretRect{};
    const bool hasCaretRect = TryGetCaretRect(caretRect);
    std::string actionCopy = action.empty() ? "convert" : action;

    // Never touch `this` from the worker thread; post the result back to m_msgHwnd.
    // Hold a DLL ref count so COM cannot unload the DLL while the worker is in flight.
    DllAddRef();
    try {
        std::thread([
            seq,
            msgHwnd,
            focusHwnd,
            triggerTimestamp,
            hasCaretRect,
            caretRect,
            original = std::move(original),
            actionCopy = std::move(actionCopy)
        ]() mutable noexcept {
            DllRefGuard dllGuard;
            TransformResponse resp = PipeBridge::RequestTransform(
                original,
                actionCopy,
                focusHwnd,
                triggerTimestamp,
                hasCaretRect,
                caretRect
            );
            if (!resp.ok || resp.candidates.empty()) {
                return;
            }

            std::wstring primaryText = !resp.text.empty() ? std::move(resp.text) : resp.candidates[0];
            auto* payload = new (std::nothrow) TransformResultPayload{
                seq,
                focusHwnd,
                std::move(original),
                std::move(primaryText),
                std::move(resp.candidates),
                std::move(resp.requestId),
                resp.latencyMs,
                resp.timingTracked
            };
            if (payload == nullptr) {
                return;
            }

            if (!PostMessageW(msgHwnd, WM_TYPEFLOW_APPLY_RESULT, 0, reinterpret_cast<LPARAM>(payload))) {
                delete payload;
            }
        }).detach();
    } catch (...) {
        DllRelease();
    }
}

void TextService::OnApplyTransformResult(TransformResultPayload* rawPayload) {
    std::unique_ptr<TransformResultPayload> payload(rawPayload);
    if (payload == nullptr || m_pThreadMgr == nullptr) {
        return;
    }

    if (payload->seq != m_requestSeq || payload->convertedText.empty()) {
        return;
    }

    if (m_buffer != payload->originalText) {
        NotifyHudStateAsync("hide");
        return;
    }

    if (payload->focusHwnd != nullptr) {
        const HWND currentFocus = GetCurrentFocusHwnd();
        if (currentFocus != nullptr && currentFocus != payload->focusHwnd) {
            NotifyHudStateAsync("hide");
            return;
        }
    }

    ITfDocumentMgr* pDocMgr = nullptr;
    HRESULT hr = m_pThreadMgr->GetFocus(&pDocMgr);
    if (FAILED(hr) || pDocMgr == nullptr) {
        NotifyHudStateAsync("hide");
        return;
    }

    ITfContext* pContext = nullptr;
    hr = pDocMgr->GetTop(&pContext);
    pDocMgr->Release();
    if (FAILED(hr) || pContext == nullptr) {
        NotifyHudStateAsync("hide");
        return;
    }

    const LONG charsToReplace = static_cast<LONG>(payload->originalText.size());
    if (payload->timingTracked && !payload->requestId.empty()) {
        try {
            m_pendingTimingRequest = std::make_shared<const std::string>(payload->requestId);
        } catch (...) {
            // An edit can proceed without timing.
        }
    }
    if (RequestReplaceTextAsync(pContext, charsToReplace, payload->convertedText, m_pendingTimingRequest)) {
        m_lastOriginal = std::move(payload->originalText);
        m_lastReplacedLen = static_cast<LONG>(payload->convertedText.size());
        m_candidates = std::move(payload->candidates);
        if (m_candidates.empty()) {
            m_candidates.push_back(payload->convertedText);
        }
        m_selectedIndex = 0;
        m_requestId = std::move(payload->requestId);
        m_canUndo = true;
        m_feedbackSent = false;
        m_buffer.clear();
    } else {
        m_pendingTimingRequest.reset();
        NotifyHudStateAsync("hide");
    }

    pContext->Release();
}

void TextService::SwitchCandidate(ITfContext* pic, size_t targetIndex) {
    if (pic == nullptr || !m_canUndo || m_lastReplacedLen <= 0 || targetIndex >= m_candidates.size()) {
        return;
    }

    if (targetIndex == m_selectedIndex) {
        NotifyHudStateAsync("select", static_cast<int>(m_selectedIndex));
        return;
    }

    const std::wstring& chosen = m_candidates[targetIndex];
    if (RequestReplaceTextAsync(pic, m_lastReplacedLen, chosen)) {
        m_lastReplacedLen = static_cast<LONG>(chosen.size());
        m_selectedIndex = targetIndex;
        NotifyHudStateAsync("select", static_cast<int>(m_selectedIndex));
    }
}

void TextService::PerformUndo(ITfContext* pic) {
    if (pic == nullptr || !m_canUndo || m_lastReplacedLen <= 0) {
        return;
    }

    AdvanceRequestSequence();
    const std::wstring original = m_lastOriginal;
    const LONG replacedLen = m_lastReplacedLen;
    const std::string requestId = m_requestId;
    const std::wstring rejected = !m_candidates.empty() ? m_candidates[0] : std::wstring{};
    const int selectedIndex = static_cast<int>(m_selectedIndex);
    const bool needFeedback = !m_feedbackSent;

    if (RequestReplaceTextAsync(pic, replacedLen, original)) {
        m_buffer = original;
        m_lastOriginal.clear();
        m_candidates.clear();
        m_selectedIndex = 0;
        m_requestId.clear();
        m_lastReplacedLen = 0;
        m_canUndo = false;
        m_feedbackSent = true;

        if (needFeedback) {
            SendFeedbackAsync(
                requestId,
                "reverted",
                selectedIndex,
                original,
                rejected,
                original
            );
        } else {
            NotifyHudStateAsync("hide");
        }
    }
}

bool TextService::RequestReplaceTextAsync(
    ITfContext* pic,
    LONG charsToReplace,
    const std::wstring& replacement,
    std::weak_ptr<const std::string> timingRequest
) {
    if (pic == nullptr || m_tfClientId == TF_CLIENTID_NULL) {
        return false;
    }

    auto* session = new (std::nothrow) ReplaceTextEditSession(
        pic,
        charsToReplace,
        replacement,
        std::move(timingRequest)
    );
    if (session == nullptr) {
        return false;
    }

    HRESULT hrSession = E_FAIL;
    const HRESULT hr = pic->RequestEditSession(
        m_tfClientId,
        session,
        TF_ES_ASYNCDONTCARE | TF_ES_READWRITE,
        &hrSession
    );
    session->Release();

    return SUCCEEDED(hr) && (hr == TF_S_ASYNC || SUCCEEDED(hrSession));
}

} // namespace typeflow::tsf
