#include "CandidateUI.h"
#include "LocalMode.h"
#include <cstdio>
#include <cstdlib>

using namespace Microsoft::WRL;
using namespace typeflow::tsf;

namespace typeflow::tsf {
void DllAddRef() noexcept {}
void DllRelease() noexcept {}
}

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "TSF check failed at line %d: %s\n", __LINE__, #x); exit(1); } } while (false)

// A TSF host that renders the candidates itself, as a full-screen game can do.
class Host final : public RuntimeClass<RuntimeClassFlags<ClassicCom>, ITfUIElementSink> {
public:
    ITfUIElementMgr* manager = nullptr;
    ComPtr<ITfCandidateListUIElement> list;
    UINT begins = 0, updates = 0, ends = 0;
    STDMETHODIMP BeginUIElement(DWORD, BOOL* show) override {
        *show = FALSE;
        ++begins;
        return S_OK;
    }
    STDMETHODIMP UpdateUIElement(DWORD id) override {
        ComPtr<ITfUIElement> element;
        CHECK(SUCCEEDED(manager->GetUIElement(id, &element)) && element);
        CHECK(SUCCEEDED(element.As(&list)));
        ++updates;
        return S_OK;
    }
    STDMETHODIMP EndUIElement(DWORD) override { ++ends; return S_OK; }
};

static void TestLocalMode() {
    LocalMode mode;
    HWND first = reinterpret_cast<HWND>(1), second = reinterpret_cast<HWND>(2);
    HWND service = reinterpret_cast<HWND>(3);
    int calls = 0;
    auto probe = [&](HWND focus, HWND target) {
        CHECK(target == service);
        ++calls;
        return focus == first;
    };
    // A normal lobby window can miss the same notification as a UI-less game.
    CHECK(!mode.Enabled(nullptr, service, 'S', 1, probe));
    CHECK(!mode.Enabled(first, service, VK_RETURN, 1, probe));
    CHECK(!mode.Enabled(first, service, '1', 1, probe));
    CHECK(calls == 0);
    CHECK(mode.Enabled(first, service, 'S', 2, probe));
    CHECK(mode.Enabled(first, service, 'S', 3, probe));
    CHECK(mode.Enabled(first, service, VK_SPACE, 4, probe));
    CHECK(calls == 1);
    CHECK(!mode.Enabled(second, service, 'H', 5, probe));
    CHECK(!mode.Enabled(second, service, 'I', 6, probe));
    CHECK(calls == 2);
    CHECK(!mode.Enabled(second, service, 'A', 505, probe));
    CHECK(calls == 3);
    // A new focus must not inherit the previous window's retry delay.
    CHECK(mode.Enabled(first, service, 'A', 506, probe));
    mode.Notify(first, false);
    CHECK(!mode.Enabled(first, service, 'A', 2000, probe));
    mode.Notify(first, true);
    CHECK(mode.Enabled(first, service, 'A', 2001, probe));
    CHECK(calls == 4);
}

int main() {
    TestLocalMode();
    CHECK(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)));
    {
        ComPtr<ITfThreadMgrEx> thread;
        CHECK(SUCCEEDED(CoCreateInstance(CLSID_TF_ThreadMgr, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&thread))));
        TfClientId client;
        CHECK(SUCCEEDED(thread->ActivateEx(&client, TF_TMAE_UIELEMENTENABLEDONLY)));
        ComPtr<ITfUIElementMgr> manager;
        ComPtr<ITfSource> source;
        ComPtr<ITfDocumentMgr> doc;
        CHECK(SUCCEEDED(thread.As(&manager)) && SUCCEEDED(thread.As(&source)));
        CHECK(SUCCEEDED(thread->CreateDocumentMgr(&doc)));
        auto host = Make<Host>();
        host->manager = manager.Get();
        DWORD cookie;
        CHECK(SUCCEEDED(source->AdviseSink(IID_ITfUIElementSink, host.Get(), &cookie)));
        CandidateUI ui;
        bool shown = true;
        auto display = [&](bool visible) { shown = visible; };
        ui.Update(manager.Get(), doc.Get(), {L"甲", L"乙"}, 1, false, display);
        CHECK(!shown && host->begins == 1 && host->updates == 1 && host->list);
        auto list = host->list;
        ComPtr<ITfDocumentMgr> target;
        CHECK(SUCCEEDED(list->GetDocumentMgr(&target)) && target.Get() == doc.Get());
        UINT count, selected, page;
        CHECK(list->GetCount(&count) == S_OK && count == 2);
        CHECK(list->GetSelection(&selected) == S_OK && selected == 1);
        UINT starts[] = {0, 1};
        CHECK(list->SetPageIndex(starts, 2) == S_OK);
        CHECK(list->GetCurrentPage(&page) == S_OK && page == 1);
        BSTR item = nullptr;
        CHECK(list->GetString(1, &item) == S_OK && std::wstring(item) == L"乙");
        SysFreeString(item);
        CHECK(list->GetString(2, &item) == E_INVALIDARG && !item);
        ui.Update(manager.Get(), doc.Get(), {L"下一页"}, 0, false, display);
        CHECK(host->begins == 1 && host->updates == 2 && list->GetCurrentPage(&page) == S_OK && page == 0);
        CHECK(list->Show(TRUE) == S_OK && shown);
        CHECK(list->Show(FALSE) == S_OK && !shown);
        ui.End();
        ui.End();
        CHECK(host->ends == 1 && list->GetCount(&count) == S_OK && count == 0);
        list->Show(TRUE);
        CHECK(!shown);
        ui.Update(nullptr, doc.Get(), {L"词"}, 0, true, display);
        CHECK(shown);
        ui.Update(nullptr, doc.Get(), {L"词"}, 0, false, display);
        CHECK(!shown);
        source->UnadviseSink(cookie);
        thread->Deactivate();
    }
    CoUninitialize();
    puts("Windows TSF UI-less host integration passed.");
}
