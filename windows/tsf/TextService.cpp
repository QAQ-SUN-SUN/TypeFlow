#include "TextService.h"

#include "ClassFactory.h"
#include "EditSession.h"
#include "PipeBridge.h"
#include "SentenceStart.h"

#include <imm.h>
#include <iterator>
#include <functional>
#include <wrl/implements.h>
#include <initguid.h>
#include <inputscope.h>
#include <memory>
#include <new>
#include <thread>
#include <utility>

namespace typeflow::tsf {
namespace {

constexpr UINT_PTR kTailTimer = 0x5446;
constexpr UINT_PTR kCommandTimer = 0x5447;

bool EditNow(ITfContext* context, TfClientId id, std::function<HRESULT(TfEditCookie)> edit,
             DWORD access = TF_ES_READWRITE);

bool IsKeyDown(int vk) noexcept {
    return (GetKeyState(vk) & 0x8000) != 0;
}

bool InputDisabled(ITfContext* context) {
    if (!context) return true;
    TF_STATUS status{};
    if (SUCCEEDED(context->GetStatus(&status)) && (status.dwDynamicFlags & TS_SD_READONLY)) return true;
    Microsoft::WRL::ComPtr<ITfCompartmentMgr> compartments;
    if (FAILED(context->QueryInterface(IID_PPV_ARGS(&compartments)))) return false;
    for (const auto* guid : { &GUID_COMPARTMENT_KEYBOARD_DISABLED, &GUID_COMPARTMENT_EMPTYCONTEXT }) {
        Microsoft::WRL::ComPtr<ITfCompartment> compartment;
        VARIANT value{};
        bool disabled = SUCCEEDED(compartments->GetCompartment(*guid, &compartment)) && compartment &&
            SUCCEEDED(compartment->GetValue(&value)) && value.vt == VT_I4 && value.lVal != 0;
        VariantClear(&value);
        if (disabled) return true;
    }
    return false;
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
    } else if (IsEqualIID(riid, IID_ITfCompositionSink)) {
        *ppvObj = static_cast<ITfCompositionSink*>(this);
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

STDMETHODIMP TextService::ActivateEx(ITfThreadMgr* ptim, TfClientId tid, DWORD dwFlags) {
    if (ptim == nullptr) {
        return E_INVALIDARG;
    }

    if (m_pThreadMgr != nullptr) {
        Deactivate();
    }

    m_pThreadMgr = ptim;
    m_pThreadMgr->AddRef();
    m_tfClientId = tid;
    uiLess = (dwFlags & TF_TMAE_UIELEMENTENABLEDONLY) != 0;
    localMode = {};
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
    localMode = {};
    ResetState();
    const bool active = (pdimFocus != nullptr);
    NotifyFocusAsync(active, active ? GetCurrentFocusHwnd() : nullptr, m_msgHwnd);
    return S_OK;
}

STDMETHODIMP TextService::OnPushContext(ITfContext* pic) {
    localMode = {};
    ResetState();
    // Games can open a chat document without changing the foreground HWND.
    Microsoft::WRL::ComPtr<ITfDocumentMgr> active, pushed;
    if (pic && m_pThreadMgr && LocalFocusWindow() &&
        SUCCEEDED(m_pThreadMgr->GetFocus(&active)) && active &&
        SUCCEEDED(pic->GetDocumentMgr(&pushed)) && pushed.Get() == active.Get())
        NotifyFocusAsync(true, LocalFocusWindow(), m_msgHwnd);
    return S_OK;
}

STDMETHODIMP TextService::OnPopContext(ITfContext* /*pic*/) {
    localMode = {};
    ResetState();
    return S_OK;
}

// ---------------------------------------------------------------------------
// ITfKeyEventSink
// ---------------------------------------------------------------------------

STDMETHODIMP TextService::OnSetFocus(BOOL fForeground) {
    localMode = {};
    if (!fForeground) {
        ResetState();
    }
    NotifyFocusAsync(fForeground != FALSE, fForeground ? GetCurrentFocusHwnd() : nullptr, m_msgHwnd);
    return S_OK;
}

STDMETHODIMP TextService::OnTestKeyDown(
    ITfContext* pic,
    WPARAM wParam,
    LPARAM lParam,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }

    if ((gamePassthrough && gamePassthrough == LocalFocusWindow()) || InputDisabled(pic)) {
        if (composition || m_canUndo) ResetState();
        *pfEaten = FALSE;
        return S_OK;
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

    *pfEaten = !localBusy && pic && LocalKeyCode(wParam, lParam) != 0;
    if (!*pfEaten && !localBusy) ObservePassthrough(wParam, lParam, true);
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
    if ((gamePassthrough && gamePassthrough == LocalFocusWindow()) || !PipeBridge::IsDaemonAlive() || InputDisabled(pic)) {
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

    if (localBusy) return S_OK;
    if (int key = LocalKeyCode(wParam, lParam); pic && key && HandleLocalKey(pic, key)) {
        *pfEaten = TRUE;
        return S_OK;
    }
    ObservePassthrough(wParam, lParam, false);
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
    if (self && msg == WM_TYPEFLOW_PAGE_ACTION) {
        // A sink can pump messages inside Begin/UpdateUIElement or an edit.
        if (self->localBusy) {
            self->deferredAction = true;
            return 0;
        }
        Microsoft::WRL::ComPtr<TextService> keepAlive = self;
        const int key = self->candidateUI.TakeAction({hwnd, self->localEpoch, self->localSeq});
        if (key && self->composition && self->localContext)
            self->HandleLocalKey(self->localContext.Get(), key);
        return 0;
    }
    if (msg == WM_TYPEFLOW_APPLY_RESULT) {
        auto* payload = reinterpret_cast<TransformResultPayload*>(lParam);
        if (self != nullptr) {
            self->OnApplyTransformResult(payload);
        } else {
            delete payload;
        }
        return 0;
    }

    if (self && msg == WM_TIMER && wParam == kTailTimer) {
        self->CheckTail();
        return 0;
    }
    if (self && msg == WM_TIMER && wParam == kCommandTimer) {
        if (self->commandSignal && WaitForSingleObject(self->commandSignal, 0) == WAIT_OBJECT_0)
            self->TakeCommand();
        return 0;
    }
    if (self && msg == WM_TYPEFLOW_TAKE_COMMAND) {
        self->TakeCommand();
        return 0;
    }
    if (self && msg == WM_APP + 0x10B) {
        if (reinterpret_cast<HWND>(lParam) != self->LocalFocusWindow()) return 0;
        self->gamePassthrough = reinterpret_cast<HWND>(lParam);
        self->ResetState();
        return 0;
    }
    if (self && msg == WM_APP + 0x105) {
        if (reinterpret_cast<HWND>(lParam) != self->LocalFocusWindow()) return 0;
        self->gamePassthrough = nullptr;
        self->localMode.Notify(reinterpret_cast<HWND>(lParam), wParam != 0);
        if (!wParam && self->localEpoch) self->ResetState();
        return 0;
    }
    if (self && msg == WM_APP + 0x106) {
        // The desktop dismissed this prediction bar. Ignore a late dismissal after another commit.
        if (wParam == 0x39 && !self->composition && static_cast<LPARAM>(self->localSeq) == lParam) {
            self->predictionCount = 0;
            return 0;
        }
        if (wParam >= 0x30 && wParam < 0x39) {
            if (!self->composition && self->predictionCount > 0 && self->localSeq == lParam &&
                static_cast<int>(wParam - 0x30) < self->predictionCount &&
                self->localFocus == self->LocalFocusWindow()) {
                Microsoft::WRL::ComPtr<ITfContext> ctx = self->localContext;
                if (!ctx && self->m_pThreadMgr) {
                    Microsoft::WRL::ComPtr<ITfDocumentMgr> doc;
                    if (SUCCEEDED(self->m_pThreadMgr->GetFocus(&doc)) && doc)
                        doc->GetTop(&ctx);
                }
                if (ctx) self->HandleLocalKey(ctx.Get(), kPickPrediction + static_cast<int>(wParam - 0x30));
            }
            return 0;
        }
        if (self->composition && self->localSeq == lParam && wParam < 9 && self->localFocus == self->LocalFocusWindow())
            self->HandleLocalKey(self->localContext.Get(), 0x10000 + static_cast<int>(wParam));
        return 0;
    }
    if (self && msg == WM_APP + 0x10A) {
        // Query on the owning thread. Never export a HIMC or composition text.
        HWND focus = GetFocus();
        if (!focus || focus != reinterpret_cast<HWND>(lParam) || focus != GetForegroundWindow()) return 0;
        HIMC input = ImmGetContext(focus);
        if (!input) return 1;
        ImmReleaseContext(focus, input);
        Microsoft::WRL::ComPtr<ITfDocumentMgr> document;
        Microsoft::WRL::ComPtr<ITfContext> context;
        if (self->m_pThreadMgr && self->m_pThreadMgr->GetFocus(&document) == S_OK && document &&
            document->GetTop(&context) == S_OK && context && InputDisabled(context.Get())) return 1;
        return 2;
    }
    if (self && msg == WM_APP + 0x107) {
        int64_t stamp = lParam;
#ifndef _WIN64
        stamp = static_cast<int64_t>((static_cast<uint64_t>(wParam) << 32) | static_cast<uint32_t>(lParam));
#endif
        if (self->localSeq <= stamp) self->ResetState();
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
            // An old tray's QPC in LPARAM is truncated on 32-bit receivers.
            self->OnTriggerTransform(wParam, sizeof(LPARAM) == 8 ? lParam : 0);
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
    const auto sequence = MonotonicTimestamp();
    DllAddRef();
    try {
        std::thread([active, focusHwnd, msgHwnd, pid, sequence]() noexcept {
            DllRefGuard dllGuard;
            PipeBridge::NotifyFocus(active, focusHwnd, msgHwnd, pid, sequence);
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
    ReleaseLocal();
    predictionCount = 0;
    afterDigit = false;
    aiCaret.Reset();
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
    const bool edited = EditNow(pContext, m_tfClientId, [&](TfEditCookie ec) {
        GetCaretRectEditSession session(pContext, &rc, &succeeded);
        return session.DoEditSession(ec);
    }, TF_ES_READ);
    pContext->Release();

    if (!edited || !succeeded) {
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

namespace {
using Microsoft::WRL::ComPtr;
class CompositionEdit final : public Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>, ITfEditSession> {
public:
    CompositionEdit() { DllAddRef(); }
    ~CompositionEdit() override { DllRelease(); }
    std::function<HRESULT(TfEditCookie)> edit;
    HRESULT outcome = E_FAIL;
    STDMETHODIMP DoEditSession(TfEditCookie ec) override {
        auto once = std::exchange(edit, {});
        if (!once) return E_UNEXPECTED;
        return outcome = once(ec);
    }
};

bool EditNow(ITfContext* context, TfClientId id, std::function<HRESULT(TfEditCookie)> edit, DWORD access) {
    auto session = Microsoft::WRL::Make<CompositionEdit>();
    if (!session || !context) return false;
    session->edit = std::move(edit);
    HRESULT result = E_FAIL;
    const HRESULT request = context->RequestEditSession(id, session.Get(), TF_ES_SYNC | access, &result);
    // Never leave a retained TSF object with references into the caller's stack.
    session->edit = {};
    return request == S_OK && result == S_OK && session->outcome == S_OK;
}
}

bool TextService::CaptureAiCaret() {
    aiCaret.Reset();
    ComPtr<ITfDocumentMgr> document;
    ComPtr<ITfContext> context;
    if (!GetFocus() || !m_pThreadMgr || FAILED(m_pThreadMgr->GetFocus(&document)) || !document ||
        FAILED(document->GetTop(&context)) || !context) return false;
    return EditNow(context.Get(), m_tfClientId, [&](TfEditCookie ec) {
        TF_SELECTION sel{};
        ULONG count = 0;
        if (FAILED(context->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &sel, &count)) || !count) return E_FAIL;
        aiCaret.Attach(sel.range);
        return aiCaret->Collapse(ec, TF_ANCHOR_END);
    }, TF_ES_READ);
}

HWND TextService::LocalFocusWindow() const noexcept {
    if (HWND focused = GetFocus()) return focused;
    // A game or embedded browser can have TSF focus without a child HWND.
    HWND foreground = GetForegroundWindow();
    return foreground && GetWindowThreadProcessId(foreground, nullptr) == GetCurrentThreadId()
        ? foreground : nullptr;
}

int TextService::LocalKeyCode(WPARAM vk, LPARAM flags) {
    if (IsKeyDown(VK_MENU) || IsKeyDown(VK_LWIN) || IsKeyDown(VK_RWIN)) return 0;
    const bool shift = IsKeyDown(VK_SHIFT);
    const bool ctrl = IsKeyDown(VK_CONTROL);
    if (composition && (vk == VK_BACK || vk == VK_DELETE) && (shift != ctrl)) {
        if (!localMode.Enabled(LocalFocusWindow(), m_msgHwnd, vk, GetTickCount64(), PipeBridge::QueryLocalMode)) return 0;
        return kDeleteCandidate;
    }
    if (ctrl) return 0;
    if (!localMode.Enabled(LocalFocusWindow(), m_msgHwnd, vk, GetTickCount64(), PipeBridge::QueryLocalMode)) return 0;
    if (!composition && predictionCount > 0 && !shift) {
        if (vk == VK_ESCAPE) return 0xff1b;
        if (vk >= static_cast<WPARAM>('1') && vk <= static_cast<WPARAM>('9')) {
            const int idx = static_cast<int>(vk - static_cast<WPARAM>('1'));
            if (idx < predictionCount) return kPickPrediction + idx;
        }
    }
    if (composition) {
        switch (vk) {
            case VK_BACK: return 0xff08;
            case VK_ESCAPE: return 0xff1b;
            case VK_RETURN: return 0xff0d;
            case VK_PRIOR: return 0xff55;
            case VK_NEXT: return 0xff56;
            case VK_LEFT: return 0xff51;
            case VK_RIGHT: return 0xff53;
            case VK_UP: return 0xff52;
            case VK_DOWN: return 0xff54;
        }
    }
    BYTE state[256]{};
    wchar_t chars[4]{};
    if (!GetKeyboardState(state) || ToUnicodeEx(static_cast<UINT>(vk), (flags >> 16) & 255, state,
        chars, 4, 4, GetKeyboardLayout(0)) != 1) return 0;
    int ch = chars[0];
    if (ch < 32 || ch > 126) return 0;
    // Shift+letter can start a mixed-case composition. Keep Caps Lock passthrough.
    if (!composition && ((ch == ' ' && !englishSpace) || (ch >= '0' && ch <= '9') ||
        (ch >= 'A' && ch <= 'Z' && !(state[VK_SHIFT] & 0x80)))) return 0;
    return ch;
}

bool TextService::HasLocalFocus(ITfContext* context) const {
    ComPtr<ITfThreadMgr> thread = m_pThreadMgr;
    ComPtr<ITfDocumentMgr> document;
    ComPtr<ITfContext> top;
    return context && thread && thread->GetFocus(&document) == S_OK && document &&
           document->GetTop(&top) == S_OK && top.Get() == context &&
           localFocus && localFocus == LocalFocusWindow() && (!localContext || localContext.Get() == context);
}

TextService::LocalWrite TextService::WriteLocal(ITfContext* context, const std::wstring& commit,
                                                const std::wstring& preedit, bool watchTail, int caretBack, bool autoSpace) {
    ComPtr<ITfContext> owner = context;
    const auto epoch = localEpoch, seq = localSeq;
    const bool finish = preedit.empty();
    const std::wstring text = commit + preedit;
    const auto valid = [&] {
        return localEpoch == epoch && localSeq == seq && localFocus && LocalFocusWindow() == localFocus;
    };
    if (!owner || !valid()) return LocalWrite::Rejected;
    bool attempted = false;
    const bool success = EditNow(context, m_tfClientId, [&](TfEditCookie ec) -> HRESULT {
        if (!valid()) return E_FAIL;
        TF_SELECTION sel{};
        ULONG fetched = 0;
        if (context->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &sel, &fetched) != S_OK || !fetched || !sel.range) return E_FAIL;
        ComPtr<ITfRange> cursor, range;
        cursor.Attach(sel.range);
        auto current = composition;
        if (current) {
            LONG start = -1, end = -1;
            if (current->GetRange(&range) != S_OK || !range ||
                cursor->CompareStart(ec, range.Get(), TF_ANCHOR_END, &start) != S_OK ||
                cursor->CompareEnd(ec, range.Get(), TF_ANCHOR_END, &end) != S_OK || start || end) return E_FAIL;
        } else {
            range = cursor;
            if (!finish) {
                ComPtr<ITfContextComposition> manager;
                if (context->QueryInterface(IID_PPV_ARGS(&manager)) != S_OK || !manager || !valid() ||
                    manager->StartComposition(ec, range.Get(), this, &current) != S_OK || !current) return E_FAIL;
                if (!valid()) { current->EndComposition(ec); return E_FAIL; }
                composition = current;
                localContext = context;
                range.Reset();
                if (current->GetRange(&range) != S_OK || !range) return E_FAIL;
            }
        }
        if (!HasLocalFocus(context) || !valid() || composition.Get() != current.Get()) return E_FAIL;
        // One write also covers Rime's committed prefix + continuing preedit.
        // From this point a failed session is unsafe to replay as a raw key.
        attempted = true;
        if (range->SetText(ec, 0, text.data(), static_cast<LONG>(text.size())) != S_OK || !valid()) return E_FAIL;
        if (!finish && !commit.empty()) {
            LONG moved = 0;
            const auto prefix = static_cast<LONG>(commit.size());
            if (range->ShiftStart(ec, prefix, &moved, nullptr) != S_OK || moved != prefix ||
                current->ShiftStart(ec, range.Get()) != S_OK || !valid()) return E_FAIL;
        }
        ComPtr<ITfRange> tail;
        if (watchTail && finish && text.size() > 1 && text.size() <= 8) range->Clone(&tail);
        if (range->Collapse(ec, TF_ANCHOR_END) != S_OK || !valid()) return E_FAIL;
        if (autoSpace && finish && !text.empty() && text.back() == L' ')
            range->Clone(&englishSpace);
        if (finish && caretBack > 0 && !commit.empty()) {
            LONG moved = 0;
            if (range->ShiftStart(ec, -caretBack, &moved, nullptr) == S_OK && moved == -caretBack)
                range->Collapse(ec, TF_ANCHOR_START);
        }
        sel.range = range.Get();
        sel.style = {TF_AE_NONE, FALSE};
        if (context->SetSelection(ec, 1, &sel) != S_OK || !valid()) return E_FAIL;
        if (finish && current) {
            ending = true;
            const HRESULT hr = current->EndComposition(ec);
            ending = false;
            if (hr != S_OK || !valid()) return E_FAIL;
            composition.Reset();
            localContext.Reset();
        }
        if (tail && valid()) {
            tailRange = tail;
            tailWord = text;
            tailContext = context;
            tailDeadline = GetTickCount64() + 2200;
            if (!SetTimer(m_msgHwnd, kTailTimer, 2200, nullptr)) ClearTail();
        }
        return S_OK;
    });
    if (success && valid()) return LocalWrite::Applied;
    return attempted ? LocalWrite::Uncertain : LocalWrite::Rejected;
}

void TextService::ClearTail() {
    if (tailRange && m_msgHwnd) KillTimer(m_msgHwnd, kTailTimer);
    tailRange.Reset();
    tailContext.Reset();
    tailWord.clear();
    backspaces = 0;
}

void TextService::CheckTail() {
    if (!tailRange) return;
    const auto owner = tailContext;
    const auto range = tailRange;
    const auto word = tailWord;
    const int removed = backspaces;
    ClearTail();
    if (!removed || removed >= static_cast<int>(word.size()) || GetTickCount64() > tailDeadline ||
        !localEpoch || localFocus != LocalFocusWindow() || !AllowsLocalInput(owner.Get())) return;
    // The editor owns Backspace. Only accept an exact retained prefix of our
    // own live range, with a collapsed selection still at its end.
    bool verified = EditNow(owner.Get(), m_tfClientId, [&](TfEditCookie ec) -> HRESULT {
        TF_SELECTION sel{};
        ULONG count = 0;
        if (FAILED(owner->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &sel, &count)) || !count) return E_FAIL;
        ComPtr<ITfRange> cursor;
        cursor.Attach(sel.range);
        LONG start = -1, end = -1;
        wchar_t kept[9]{};
        if (FAILED(cursor->CompareStart(ec, range.Get(), TF_ANCHOR_END, &start)) || start ||
            FAILED(cursor->CompareEnd(ec, range.Get(), TF_ANCHOR_END, &end)) || end ||
            FAILED(range->GetText(ec, 0, kept, 9, &count)) || count != word.size() - removed ||
            word.compare(0, count, kept, count) != 0) return E_FAIL;
        return S_OK;
    }, TF_ES_READ);
    if (verified && localEpoch && localFocus == LocalFocusWindow())
        PipeBridge::LocalKey(localFocus, m_msgHwnd, localEpoch, localSeq, -2 - removed, false, {});
}

void TextService::WatchCommands(const std::string& id) {
    if (signalId == id) return;
    if (commandSignal) {
        if (m_msgHwnd) KillTimer(m_msgHwnd, kCommandTimer);
        CloseHandle(commandSignal);
        commandSignal = nullptr;
        signalId.clear();
    }
    if (!m_msgHwnd || id.size() != 32 || id.find_first_not_of("0123456789abcdef") != std::string::npos) return;
    const auto name = L"Local\\TypeFlow.Cmd." + std::wstring(id.begin(), id.end());
    commandSignal = OpenEventW(SYNCHRONIZE, FALSE, name.c_str());
    if (!commandSignal) return;
    // Only while composing in a host that rejected the tray's notification.
    // The timer checks a local handle; no idle pipe traffic or worker thread.
    if (SetTimer(m_msgHwnd, kCommandTimer, 40, nullptr)) signalId = id;
    else { CloseHandle(commandSignal); commandSignal = nullptr; }
}

void TextService::TakeCommand() {
    if (localBusy) { deferredCommand = true; return; }
    if (!composition || !localContext || !localEpoch || !localFocus || localFocus != LocalFocusWindow()) return;
    ComPtr<TextService> keepAlive = this;
    const int action = PipeBridge::TakeCommand(localFocus, m_msgHwnd, localEpoch, localSeq);
    if (action == -1) ResetState();
    else if (action >= 0 && action < 9)
        HandleLocalKey(localContext.Get(), kPickCandidate + action);
}

void TextService::ReleaseLocal() {
    WatchCommands({});
    englishSpace.Reset();
    predictionCount = 0;
    // Invalidate before calling a host that can synchronously change focus.
    const auto epoch = std::exchange(localEpoch, 0);
    localSeq = 0;
    const auto focus = std::exchange(localFocus, nullptr);
    auto current = std::move(composition);
    auto owner = std::move(localContext);
    candidateUI.End();
    ClearTail();
    if (epoch && m_msgHwnd)
        PipeBridge::LocalKey(focus, m_msgHwnd, epoch, MonotonicTimestamp(), -1, false, {});
    if (current && !ending) {
        EditNow(owner.Get(), m_tfClientId, [&](TfEditCookie ec) { return current->EndComposition(ec); });
    }
}

STDMETHODIMP TextService::OnCompositionTerminated(TfEditCookie, ITfComposition* terminated) {
    if (composition.Get() == terminated && !ending) {
        composition.Reset();
        localContext.Reset();
        ResetState();
    }
    return S_OK;
}

bool TextService::AllowsLocalInput(ITfContext* context) {
    // Input scopes can change within a single HWND, even during composition.
    return EditNow(context, m_tfClientId, [&](TfEditCookie ec) -> HRESULT {
        TF_SELECTION selection{};
        ULONG fetched = 0;
        if (FAILED(context->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &selection, &fetched)) || !fetched) return E_FAIL;
        ComPtr<ITfRange> range;
        range.Attach(selection.range);
        ComPtr<ITfReadOnlyProperty> property;
        VARIANT value{};
        bool privateField = false;
        if (SUCCEEDED(context->GetAppProperty(GUID_PROP_INPUTSCOPE, &property)) && property &&
            SUCCEEDED(property->GetValue(ec, range.Get(), &value)) && value.vt == VT_UNKNOWN && value.punkVal) {
            ComPtr<ITfInputScope> scope;
            InputScope* scopes = nullptr;
            UINT count = 0;
            if (SUCCEEDED(value.punkVal->QueryInterface(IID_PPV_ARGS(&scope))) && SUCCEEDED(scope->GetInputScopes(&scopes, &count))) {
                for (UINT i = 0; i < count; ++i) {
                    if (scopes[i] == IS_PASSWORD || scopes[i] == IS_PRIVATE || scopes[i] == IS_NUMERIC_PASSWORD || scopes[i] == IS_NUMERIC_PIN)
                        privateField = true;
                }
                CoTaskMemFree(scopes);
            }
        }
        VariantClear(&value);
        return privateField ? E_ACCESSDENIED : S_OK;
    }, TF_ES_READ);
}

bool TextService::HandleLocalKey(ITfContext* context, int key) {
    if (localBusy) return false;
    localBusy = true;
    const bool handled = ProcessLocalKey(context, key);
    localBusy = false;
    if (std::exchange(deferredAction, false) && m_msgHwnd)
        PostMessageW(m_msgHwnd, WM_TYPEFLOW_PAGE_ACTION, 0, 0);
    if (std::exchange(deferredCommand, false) && m_msgHwnd)
        PostMessageW(m_msgHwnd, WM_TYPEFLOW_TAKE_COMMAND, 0, 0);
    return handled;
}

bool TextService::ProcessLocalKey(ITfContext* context, int key) {
    ComPtr<ITfContext> owner = context;
    const bool isPredictionKey = (key >= kPickPrediction && key < kPickPrediction + 9) ||
                                 (key == 0xff1b && !composition && predictionCount > 0);
    const bool candidate = (key >= kPickCandidate && key < kPickPrediction) || (key == 0xff1b && composition);
    if (!owner || (localEpoch && (localFocus != LocalFocusWindow() || (localContext && context != localContext.Get())))) {
        ResetState();
        if (candidate || isPredictionKey) return false;
    }
    const auto focus = LocalFocusWindow();
    const auto previousEpoch = localEpoch, previousSeq = localSeq;
    if (!owner || !focus) return false;
    if ((candidate && (!composition || InputDisabled(context) || !HasLocalFocus(context))) ||
        (isPredictionKey && (predictionCount <= 0 || InputDisabled(context) || (localEpoch && localFocus != focus))) ||
        !AllowsLocalInput(context)) { ResetState(); return false; }
    if (tailContext.Get() == context) CheckTail();
    else ClearTail();
    FinalizePendingCandidateSession(true);
    if (focus != LocalFocusWindow() || previousEpoch != localEpoch || previousSeq != localSeq) return false;
    localFocus = focus;
    if (!localEpoch) localEpoch = MonotonicTimestamp();
    const auto epoch = localEpoch;
    RECT caret{};
    TryGetCaretRect(caret);
    // Only replace a space inserted by our immediately preceding choice.
    // Recheck the exact collapsed selection and character under the write lock.
    auto space = std::move(englishSpace);
    if (space && !composition && key >= 32 && key < 128 &&
        std::wstring_view(L" .,!?;:").find(static_cast<wchar_t>(key)) != std::wstring_view::npos) {
        bool written = false;
        EditNow(context, m_tfClientId, [&](TfEditCookie ec) -> HRESULT {
            TF_SELECTION sel{};
            ULONG count = 0;
            if (context->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &sel, &count) != S_OK ||
                !count || !sel.range) return E_FAIL;
            ComPtr<ITfRange> cursor;
            cursor.Attach(sel.range);
            LONG start = -1, end = -1, moved = 0;
            wchar_t preceding = 0;
            if (cursor->CompareStart(ec, space.Get(), TF_ANCHOR_END, &start) != S_OK ||
                cursor->CompareEnd(ec, space.Get(), TF_ANCHOR_END, &end) != S_OK || start || end ||
                cursor->ShiftStart(ec, -1, &moved, nullptr) != S_OK || moved != -1 ||
                cursor->GetText(ec, 0, &preceding, 1, &count) != S_OK || count != 1 || preceding != L' ' ||
                !HasLocalFocus(context) || epoch != localEpoch || previousSeq != localSeq) return E_FAIL;
            const wchar_t replacement = static_cast<wchar_t>(key);
            if (key != ' ' && cursor->SetText(ec, 0, &replacement, 1) != S_OK) return E_FAIL;
            written = true;
            if (cursor->Collapse(ec, TF_ANCHOR_END) != S_OK) return E_FAIL;
            return context->SetSelection(ec, 1, &sel);
        });
        return written;
    }
    wchar_t prevChar = 0;
    bool sentenceStart = false;
    if (!composition) {
        afterDigit = false;
        EditNow(context, m_tfClientId, [&](TfEditCookie ec) {
            TF_SELECTION sel{};
            ULONG count = 0;
            if (FAILED(context->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &sel, &count)) || !count) return E_FAIL;
            ComPtr<ITfRange> range;
            range.Attach(sel.range);
            LONG shifted = 0;
            wchar_t preceding[32]{};
            constexpr LONG limit = static_cast<LONG>(std::size(preceding));
            if (range && SUCCEEDED(range->Collapse(ec, TF_ANCHOR_START)) &&
                SUCCEEDED(range->ShiftStart(ec, -limit, &shifted, nullptr)) &&
                SUCCEEDED(range->GetText(ec, 0, preceding, limit, &count)) && count <= std::size(preceding) &&
                static_cast<LONG>(count) == -shifted) {
                sentenceStart = SentenceStart({preceding, count}, shifted > -limit);
                if (count) prevChar = preceding[count - 1];
                afterDigit = prevChar >= L'0' && prevChar <= L'9';
            }
            return S_OK;
        }, TF_ES_READ);
    }
    if (candidate && (!composition || !HasLocalFocus(context))) { ResetState(); return false; }
    if (epoch != localEpoch || focus != LocalFocusWindow() || previousSeq != localSeq) return false;
    predictionCount = 0;
    const auto seq = localSeq = MonotonicTimestamp();
    auto reply = PipeBridge::LocalKey(localFocus, m_msgHwnd, localEpoch, localSeq, key, afterDigit, caret, static_cast<int>(prevChar), sentenceStart);
    if (epoch != localEpoch || seq != localSeq || focus != LocalFocusWindow()) return false;
    if (!reply.handled) { localMode = {}; ResetState(); return false; }
    if (key >= kHighlightCandidate && key < kDeleteCandidate) {
        if (!reply.candidateUI || !reply.commit.empty() || reply.preedit != m_buffer ||
            reply.selection != key - kHighlightCandidate) { ResetState(); return false; }
    } else if (key == kDeleteCandidate) {
        if (!reply.commit.empty() || reply.preedit != m_buffer) {
            const auto write = WriteLocal(context, reply.commit, reply.preedit, reply.watchTail);
            if (write != LocalWrite::Applied) {
                ResetState();
                return write == LocalWrite::Uncertain;
            }
        }
    } else if (isPredictionKey && key == 0xff1b && reply.commit.empty() && reply.preedit.empty()) {
        // Dismissing next-word prediction via Escape does not modify document text.
    } else {
        const auto write = WriteLocal(context, reply.commit, reply.preedit, reply.watchTail, reply.caretBack, reply.autoSpace);
        if (write != LocalWrite::Applied) {
            ResetState();
            return write == LocalWrite::Uncertain;
        }
    }
    if (!HasLocalFocus(context) || epoch != localEpoch || seq != localSeq) {
        ResetState();
        return true;
    }
    AdvanceRequestSequence();
    m_buffer = reply.preedit;
    predictionCount = (composition || reply.predictionCount <= 0) ? 0 : reply.predictionCount;
    WatchCommands(composition ? reply.signal : std::string{});
    afterDigit = !reply.commit.empty() && reply.commit.back() >= L'0' && reply.commit.back() <= L'9';
    if (!reply.commit.empty())
        PipeBridge::LocalKey(localFocus, m_msgHwnd, localEpoch, localSeq, -2, false, {});
    if (reply.candidateUI && !reply.preedit.empty() && composition && localContext.Get() == context) {
        ComPtr<ITfUIElementMgr> manager;
        ComPtr<ITfDocumentMgr> document;
        if (SUCCEEDED(context->GetDocumentMgr(&document)) && document && m_pThreadMgr)
            m_pThreadMgr->QueryInterface(IID_PPV_ARGS(&manager));
        if (epoch != localEpoch || seq != localSeq || focus != LocalFocusWindow()) return true;
        candidateUI.Update(manager.Get(), document.Get(), std::move(reply.candidates), reply.selection, !uiLess,
            [focus = localFocus, service = m_msgHwnd, epoch = localEpoch, seq = localSeq](bool show) {
                PipeBridge::LocalKey(focus, service, epoch, seq, show ? -10 : -11, false, {});
            }, {m_msgHwnd, epoch, seq});
    } else {
        candidateUI.End();
    }
    return true;
}

void TextService::ObservePassthrough(WPARAM vk, LPARAM flags, bool testing) {
    // A negative test normally bypasses OnKeyDown. Some TSF hosts deliver both.
    const LONG time = GetMessageTime();
    if (observedTime == time && observedKey == vk && observedFlags == flags) {
        if (!testing) observedTime = -1;
        return;
    }
    observedTime = testing ? time : -1;
    observedKey = vk;
    observedFlags = flags;
    if (!IsModifierKey(vk)) englishSpace.Reset();
    if (tailRange && !IsModifierKey(vk)) {
        if (vk == VK_BACK && !IsKeyDown(VK_CONTROL) && !IsKeyDown(VK_MENU) && !IsKeyDown(VK_SHIFT) &&
            localFocus == LocalFocusWindow() && GetTickCount64() < tailDeadline) {
            ++backspaces;
            if (!SetTimer(m_msgHwnd, kTailTimer, 250, nullptr)) ClearTail();
        } else ClearTail();
    }
    if (!composition && predictionCount > 0 && !IsModifierKey(vk)) {
        predictionCount = 0;
        if (localEpoch && m_msgHwnd && localFocus == LocalFocusWindow())
            PipeBridge::LocalKey(localFocus, m_msgHwnd, localEpoch, localSeq, -12, false, {});
    }
    if (composition && !IsModifierKey(vk)) ResetState();
    TrackPassthroughKeyDown(vk, flags);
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
    if (localBusy) return;
    if (composition) {
        if (actionCode == 3) return;
        localBusy = true;
        const bool applied = WriteLocal(localContext.Get(), m_buffer, {}) == LocalWrite::Applied;
        if (applied) ReleaseLocal();
        else ResetState();
        deferredAction = localBusy = false;
        if (!applied) return;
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

    if (!CaptureAiCaret()) return;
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
        if (currentFocus != payload->focusHwnd || GetFocus() == nullptr) {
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

    if (!aiCaret) return false;
    const auto& expected = m_canUndo ? m_candidates[m_selectedIndex] : m_buffer;
    if (expected.size() != static_cast<size_t>(charsToReplace)) return false;
    ReplaceTextEditSession session(
        pic,
        aiCaret.Get(), expected,
        replacement,
        std::move(timingRequest)
    );
    if (!EditNow(pic, m_tfClientId, [&](TfEditCookie ec) { return session.DoEditSession(ec); })) return false;
    CaptureAiCaret();
    return true;
}

} // namespace typeflow::tsf
