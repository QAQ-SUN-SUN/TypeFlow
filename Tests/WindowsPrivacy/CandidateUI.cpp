#include "CandidateUI.h"
#include "LocalMode.h"
#include "SentenceStart.h"
#include <cstdio>
#include <cstdlib>
#include <thread>

using namespace Microsoft::WRL;
using namespace typeflow::tsf;

namespace typeflow::tsf {
static int dllRefs = 0;
void DllAddRef() noexcept { ++dllRefs; }
void DllRelease() noexcept { --dllRefs; }
}

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "TSF check failed at line %d: %s\n", __LINE__, #x); exit(1); } } while (false)

// A TSF host that renders the candidates itself, as a full-screen game can do.
class Host final : public RuntimeClass<RuntimeClassFlags<ClassicCom>, ITfUIElementSink> {
public:
    ITfUIElementMgr* manager = nullptr;
    ComPtr<ITfCandidateListUIElement> list;
    std::function<void()> onUpdate;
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
        if (onUpdate) onUpdate();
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
    mode.Notify(first, false, 1900);
    CHECK(!mode.Enabled(first, service, 'A', 2000, probe));
    CHECK(mode.Enabled(first, service, 'A', 2400, probe));
    mode.Notify(first, true);
    CHECK(mode.Enabled(first, service, 'A', 2401, probe));
    CHECK(calls == 5);
}

int main() {
    TestLocalMode();
    CHECK(SentenceStart(L"", true));
    CHECK(SentenceStart(L"Done!  ", false));
    CHECK(SentenceStart(L"你好。", false));
    CHECK(SentenceStart(L"first\n ", false));
    CHECK(!SentenceStart(L"Hello ", true));
    CHECK(!SentenceStart(L"www.", true));
    CHECK(SentenceStart(L"Done. ", false));
    CHECK(!SentenceStart(L"   ", false));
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
        HWND window = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                                      nullptr, GetModuleHandleW(nullptr), nullptr);
        CHECK(window);
        CandidateTarget target{window, 100, 0x100000001LL};
        auto wake = [&] {
            MSG msg{};
            return PeekMessageW(&msg, window, WM_TYPEFLOW_PAGE_ACTION, WM_TYPEFLOW_PAGE_ACTION, PM_REMOVE);
        };
        bool shown = true;
        auto display = [&](bool visible) { shown = visible; };
        auto publish = [&](UINT selection) {
            ++target.seq;
            ui.Update(manager.Get(), doc.Get(), {L"甲", L"乙"}, selection, false, display, target);
        };
        publish(1);
        CHECK(!shown && host->begins == 1 && host->updates == 1 && host->list);
        auto list = host->list;
        ComPtr<ITfDocumentMgr> pageDocument;
        CHECK(SUCCEEDED(list->GetDocumentMgr(&pageDocument)) && pageDocument.Get() == doc.Get());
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
        ComPtr<ITfCandidateListUIElementBehavior> behavior;
        CHECK(list.As(&behavior) == S_OK && dllRefs == 1);
        CHECK(behavior->SetSelection(2) == E_INVALIDARG && !wake());
        CHECK(behavior->SetSelection(1) == S_OK && !wake());
        std::thread wrongThread([&] {
            CHECK(behavior->SetSelection(0) == RPC_E_WRONG_THREAD);
            CHECK(behavior->Finalize() == RPC_E_WRONG_THREAD);
            CHECK(behavior->Abort() == RPC_E_WRONG_THREAD);
        });
        wrongThread.join();
        CHECK(!wake() && list->GetSelection(&selected) == S_OK && selected == 1);
        CHECK(behavior->SetSelection(0) == S_OK && wake() && !wake());
        CHECK(list->GetCurrentPage(&page) == S_OK && page == 0);
        CHECK(ui.TakeAction(target) == kHighlightCandidate && !ui.TakeAction(target));

        // The host acts synchronously while TSF is publishing the page.
        host->onUpdate = [&] {
            CHECK(behavior->SetSelection(1) == S_OK);
            CHECK(list->GetSelection(&selected) == S_OK && selected == 1);
            CHECK(behavior->Finalize() == S_OK);
            CHECK(FAILED(behavior->Finalize()) && FAILED(behavior->Abort()));
        };
        publish(0);
        host->onUpdate = {};
        CHECK(wake() && !wake() && ui.TakeAction(target) == kPickCandidate + 1);
        CHECK(!ui.TakeAction(target) && FAILED(behavior->SetSelection(0)));
        publish(0);
        CHECK(behavior->SetSelection(1) == S_OK && behavior->Abort() == S_OK);
        CHECK(FAILED(behavior->Finalize()) && wake() && !wake());
        CHECK(ui.TakeAction(target) == 0xff1b);

        publish(1);
        CHECK(behavior->Finalize() == S_OK && wake());
        CHECK(!ui.TakeAction({window, target.epoch + 1, target.seq}));
        publish(1);
        CHECK(behavior->Finalize() == S_OK && wake());
        CHECK(!ui.TakeAction({window, target.epoch, target.seq + (1LL << 32)}));
        publish(0);
        CHECK(behavior->Finalize() == S_OK);
        ++target.seq;
        ui.Update(manager.Get(), doc.Get(), {L"下一页"}, 0, false, display, target);
        CHECK(wake() && !ui.TakeAction(target));
        CHECK(host->begins == 1 && list->GetCurrentPage(&page) == S_OK && page == 0);
        CHECK(list->Show(TRUE) == S_OK && shown);
        const auto updates = host->updates;
        publish(1);
        CHECK(shown && host->updates == updates);
        CHECK(list->Show(FALSE) == S_OK && !shown);
        CHECK(behavior->Abort() == S_OK);
        ui.End();
        ui.End();
        CHECK(wake() && !ui.TakeAction(target));
        CHECK(FAILED(behavior->SetSelection(0)) && FAILED(behavior->Finalize()) && FAILED(behavior->Abort()) && !wake());
        CHECK(host->ends == 1 && list->GetCount(&count) == S_OK && count == 0);
        list->Show(TRUE);
        CHECK(!shown);
        publish(0);
        CHECK(FAILED(behavior->Abort()) && !wake() && dllRefs == 2);
        host->onUpdate = [&] { ui.End(); };
        publish(0);
        host->onUpdate = {};
        CHECK(host->ends == 2 && !ui.TakeAction(target));
        ui.Update(nullptr, doc.Get(), {L"词"}, 0, true, display, target);
        CHECK(shown);
        ui.Update(nullptr, doc.Get(), {L"词"}, 0, false, display, target);
        CHECK(!shown);
        DestroyWindow(window);
        source->UnadviseSink(cookie);
        thread->Deactivate();
    }
    CoUninitialize();
    CHECK(dllRefs == 0);
    puts("Windows TSF UI-less host integration passed.");
}
