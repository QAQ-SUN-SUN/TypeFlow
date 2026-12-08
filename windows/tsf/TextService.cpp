#include "TextService.h"

#include "ClassFactory.h"
#include "EditSession.h"
#include "HostBridge.h"

#include <iterator>
#include <new>

namespace typeflow::tsf {
namespace {

constexpr ULONG_PTR kTypeFlowSyntheticExtraInfo = 0x54464C57; // 'TFLW'
constexpr ULONGLONG kSyntheticCapsWindowMs = 500;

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

} // namespace

TextService::TextService() noexcept
    : m_cRef(1),
      m_pThreadMgr(nullptr),
      m_tfClientId(TF_CLIENTID_NULL),
      m_dwThreadMgrEventSinkCookie(TF_INVALID_COOKIE),
      m_lastReplacedLen(0),
      m_canUndo(false),
      m_ateCapsLockDown(false),
      m_isConverting(false),
      m_syntheticCapsDownRemaining(0),
      m_syntheticCapsUpRemaining(0),
      m_syntheticCapsDeadline(0) {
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

    if (!InitThreadMgrEventSink() || !InitKeyEventSink()) {
        Deactivate();
        return E_FAIL;
    }

    return S_OK;
}

STDMETHODIMP TextService::Deactivate() {
    UninitKeyEventSink();
    UninitThreadMgrEventSink();
    ResetState();

    if (m_pThreadMgr != nullptr) {
        m_pThreadMgr->Release();
        m_pThreadMgr = nullptr;
    }
    m_tfClientId = TF_CLIENTID_NULL;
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

STDMETHODIMP TextService::OnSetFocus(ITfDocumentMgr* /*pdimFocus*/, ITfDocumentMgr* /*pdimPrevFocus*/) {
    ResetState();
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

    if (wParam == VK_CAPITAL && ConsumeSyntheticCapsLock(false)) {
        *pfEaten = FALSE;
        return S_OK;
    }

    if (m_isConverting) {
        *pfEaten = TRUE;
        return S_OK;
    }

    if (IsPlainCapsLock(wParam)) {
        *pfEaten = TRUE;
        return S_OK;
    }

    if (IsAltEnter(wParam) && !m_buffer.empty()) {
        *pfEaten = TRUE;
        return S_OK;
    }

    if (IsUndoEsc(wParam)) {
        *pfEaten = TRUE;
        return S_OK;
    }

    *pfEaten = FALSE;
    return S_OK;
}

STDMETHODIMP TextService::OnTestKeyUp(
    ITfContext* /*pic*/,
    WPARAM wParam,
    LPARAM /*lParam*/,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }

    if (wParam == VK_CAPITAL && ConsumeSyntheticCapsLock(true)) {
        *pfEaten = FALSE;
        return S_OK;
    }

    if (wParam == VK_CAPITAL && m_ateCapsLockDown) {
        *pfEaten = TRUE;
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

    if (m_isConverting) {
        *pfEaten = TRUE;
        return S_OK;
    }

    if (IsPlainCapsLock(wParam)) {
        *pfEaten = TRUE;
        const bool isRepeat = (lParam & (static_cast<LPARAM>(1) << 30)) != 0;
        if (!isRepeat) {
            m_ateCapsLockDown = true;
            if (!m_buffer.empty() && pic != nullptr) {
                PerformConvert(pic);
            }
        }
        return S_OK;
    }

    if (IsAltEnter(wParam) && !m_buffer.empty()) {
        *pfEaten = TRUE;
        if (pic != nullptr) {
            PerformConvert(pic);
        }
        return S_OK;
    }

    if (IsUndoEsc(wParam)) {
        *pfEaten = TRUE;
        if (pic != nullptr) {
            PerformUndo(pic);
        }
        return S_OK;
    }

    // Normal keys pass straight through to the host application while we track
    // the pre-caret buffer for instant conversion.
    TrackPassthroughKeyDown(wParam, lParam);
    return S_OK;
}

STDMETHODIMP TextService::OnKeyUp(
    ITfContext* /*pic*/,
    WPARAM wParam,
    LPARAM /*lParam*/,
    BOOL* pfEaten
) {
    if (pfEaten == nullptr) {
        return E_INVALIDARG;
    }

    if (wParam == VK_CAPITAL && m_ateCapsLockDown) {
        m_ateCapsLockDown = false;
        *pfEaten = TRUE;
        RestoreCapsLockToggle();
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
// Internal helpers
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

void TextService::ResetState() noexcept {
    m_buffer.clear();
    m_lastOriginal.clear();
    m_lastReplacedLen = 0;
    m_canUndo = false;
    m_ateCapsLockDown = false;
}

bool TextService::ConsumeSyntheticCapsLock(bool isKeyUp) noexcept {
    const ULONGLONG now = GetTickCount64();
    if (now > m_syntheticCapsDeadline) {
        m_syntheticCapsDownRemaining = 0;
        m_syntheticCapsUpRemaining = 0;
    }

    int& counter = isKeyUp ? m_syntheticCapsUpRemaining : m_syntheticCapsDownRemaining;
    if (counter > 0) {
        --counter;
        return true;
    }

    if (static_cast<ULONG_PTR>(GetMessageExtraInfo()) == kTypeFlowSyntheticExtraInfo) {
        return true;
    }
    return false;
}

void TextService::RestoreCapsLockToggle() noexcept {
    // TSF key sinks run after win32k has already toggled the hardware Caps Lock state.
    // Inject a synthetic VK_CAPITAL press+release (marked so we pass it through) to
    // immediately restore the original Caps Lock state and LED.
    m_syntheticCapsDownRemaining = 1;
    m_syntheticCapsUpRemaining = 1;
    m_syntheticCapsDeadline = GetTickCount64() + kSyntheticCapsWindowMs;

    INPUT inputs[2] = {};
    inputs[0].type = INPUT_KEYBOARD;
    inputs[0].ki.wVk = VK_CAPITAL;
    inputs[0].ki.dwExtraInfo = kTypeFlowSyntheticExtraInfo;

    inputs[1].type = INPUT_KEYBOARD;
    inputs[1].ki.wVk = VK_CAPITAL;
    inputs[1].ki.dwFlags = KEYEVENTF_KEYUP;
    inputs[1].ki.dwExtraInfo = kTypeFlowSyntheticExtraInfo;

    SendInput(2, inputs, sizeof(INPUT));
}

bool TextService::IsPlainCapsLock(WPARAM wParam) const noexcept {
    if (wParam != VK_CAPITAL) {
        return false;
    }
    // Shift + Caps Lock (or Ctrl/Alt + Caps Lock) passes through for normal case toggling.
    return !IsKeyDown(VK_SHIFT) && !IsKeyDown(VK_CONTROL) && !IsKeyDown(VK_MENU);
}

bool TextService::IsAltEnter(WPARAM wParam) const noexcept {
    return wParam == VK_RETURN &&
           IsKeyDown(VK_MENU) &&
           !IsKeyDown(VK_CONTROL) &&
           !IsKeyDown(VK_SHIFT);
}

bool TextService::IsUndoEsc(WPARAM wParam) const noexcept {
    return wParam == VK_ESCAPE &&
           m_canUndo &&
           m_lastReplacedLen > 0 &&
           !IsKeyDown(VK_CONTROL) &&
           !IsKeyDown(VK_MENU);
}

void TextService::TrackPassthroughKeyDown(WPARAM wParam, LPARAM lParam) {
    if (IsModifierKey(wParam)) {
        return;
    }

    if (wParam == VK_BACK) {
        m_canUndo = false;
        if (!m_buffer.empty()) {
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

    m_canUndo = false;
    for (int i = 0; i < count; ++i) {
        const wchar_t ch = chars[i];
        if (ch >= 0x20 && ch != 0x7F) {
            m_buffer.push_back(ch);
        }
    }

    if (m_buffer.size() > kMaxBufferChars) {
        m_buffer.erase(0, m_buffer.size() - kMaxBufferChars);
    }
}

void TextService::PerformConvert(ITfContext* pic) {
    if (pic == nullptr || m_buffer.empty() || m_isConverting) {
        return;
    }

    m_isConverting = true;
    const std::wstring original = m_buffer;
    std::wstring converted;
    const bool ok = HostBridge::TransformSync(original, "convert", converted);
    m_isConverting = false;

    if (!ok || converted.empty()) {
        return;
    }

    const LONG charsToReplace = static_cast<LONG>(original.size());
    if (RequestReplaceText(pic, charsToReplace, converted)) {
        m_lastOriginal = original;
        m_lastReplacedLen = static_cast<LONG>(converted.size());
        m_canUndo = true;
        m_buffer.clear();
    }
}

void TextService::PerformUndo(ITfContext* pic) {
    if (pic == nullptr || !m_canUndo || m_lastReplacedLen <= 0 || m_isConverting) {
        return;
    }

    const std::wstring original = m_lastOriginal;
    const LONG replacedLen = m_lastReplacedLen;
    if (RequestReplaceText(pic, replacedLen, original)) {
        m_buffer = original;
        m_lastOriginal.clear();
        m_lastReplacedLen = 0;
        m_canUndo = false;
    }
}

bool TextService::RequestReplaceText(
    ITfContext* pic,
    LONG charsToReplace,
    const std::wstring& replacement
) {
    if (pic == nullptr || m_tfClientId == TF_CLIENTID_NULL) {
        return false;
    }

    bool succeeded = false;
    auto* session = new (std::nothrow) ReplaceTextEditSession(
        pic,
        charsToReplace,
        replacement,
        &succeeded
    );
    if (session == nullptr) {
        return false;
    }

    HRESULT hrSession = E_FAIL;
    HRESULT hr = pic->RequestEditSession(
        m_tfClientId,
        session,
        TF_ES_SYNC | TF_ES_READWRITE,
        &hrSession
    );
    session->Release();

    if (SUCCEEDED(hr) && SUCCEEDED(hrSession) && succeeded) {
        return true;
    }

    // Fallback to async edit session if the host rejects synchronous locks.
    // Pass nullptr for pSucceeded so the async session never touches stack memory.
    if (hr == TF_E_SYNCHRONOUS) {
        auto* asyncSession = new (std::nothrow) ReplaceTextEditSession(
            pic,
            charsToReplace,
            replacement,
            nullptr
        );
        if (asyncSession == nullptr) {
            return false;
        }
        HRESULT hrAsyncSession = E_FAIL;
        hr = pic->RequestEditSession(
            m_tfClientId,
            asyncSession,
            TF_ES_ASYNCDONTCARE | TF_ES_READWRITE,
            &hrAsyncSession
        );
        asyncSession->Release();
        return SUCCEEDED(hr);
    }

    return false;
}

} // namespace typeflow::tsf
