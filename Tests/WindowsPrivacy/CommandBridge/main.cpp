#include "PipeBridge.h"
#include "TextService.h"
#include <cstdio>

using namespace typeflow::tsf;
namespace typeflow::tsf {
void DllAddRef() noexcept {}
void DllRelease() noexcept {}
}

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "Command bridge failed at %d: %s\n", __LINE__, #x); return 1; } } while (false)

int wmain(int argc, wchar_t** argv) {
    CHECK(argc == 3 && std::wstring(argv[1]).starts_with(L"TypeFlow-Command-Test-"));
    const std::wstring path = L"\\\\.\\pipe\\" + std::wstring(argv[1]);
    PipeBridge::kPipeName = path.c_str();
    CHECK(std::getchar() == '1'); // the server now knows this client's PID
    const auto focus = reinterpret_cast<HWND>(0x7fffffe0);
    const bool direct = std::wstring(argv[2]) == L"window";
    const auto service = direct ? CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0,
        HWND_MESSAGE, nullptr, GetModuleHandleW(nullptr), nullptr) : reinterpret_cast<HWND>(0x7fffffe2);
    CHECK(service);
    constexpr int64_t epoch = (1LL << 37) + 7, seq = epoch + 3;
    auto key = [&](int code, int64_t revision) {
        return PipeBridge::LocalKey(focus, service, epoch, revision, code, false, {});
    };
    CHECK(PipeBridge::QueryLocalMode(focus, service));
    CHECK(key('s', seq - 2).handled);
    CHECK(key('h', seq - 1).handled);
    const auto original = key('i', seq);
    CHECK(original.handled && original.candidateUI && original.candidates.size() > 1);
    const auto page = key(kHighlightCandidate + 1, seq + 1);
    CHECK(page.commit.empty() && page.preedit == original.preedit && page.selection == 1);
    CHECK(page.handled && page.candidateUI && page.candidates.size() > 1);
    HANDLE signal = nullptr;
    if (direct) CHECK(page.signal.empty());
    else {
        CHECK(page.signal.size() == 32);
        const auto name = L"Local\\TypeFlow.Cmd." + std::wstring(page.signal.begin(), page.signal.end());
        signal = OpenEventW(SYNCHRONIZE, FALSE, name.c_str());
        CHECK(signal);
    }
    const auto revision = seq + 1;
    key(-10, revision);
    if (direct) {
        MSG msg{};
        const auto end = GetTickCount64() + 3000;
        while (!PeekMessageW(&msg, service, WM_TYPEFLOW_TAKE_COMMAND, WM_TYPEFLOW_TAKE_COMMAND, PM_REMOVE)) {
            CHECK(GetTickCount64() < end);
            Sleep(5);
        }
        CHECK(msg.wParam == 0 && msg.lParam == 0);
    } else CHECK(WaitForSingleObject(signal, 3000) == WAIT_OBJECT_0);
    CHECK(PipeBridge::TakeCommand(focus, service, epoch, revision - (1LL << 32)) == -2);
    CHECK(PipeBridge::TakeCommand(focus, service, epoch, revision) == 1);
    if (signal) {
        CHECK(WaitForSingleObject(signal, 0) == WAIT_TIMEOUT);
        CloseHandle(signal);
    }
    CHECK(PipeBridge::TakeCommand(focus, service, epoch, revision) == -2);
    const auto commit = key(kPickCandidate + 1, revision + 1);
    if (!commit.handled || commit.commit != page.candidates[1])
        std::fprintf(stderr, "Test page: handled=%d, expected U+%04x, got U+%04x, remaining=%zu\n",
            commit.handled, page.candidates[1].c_str()[0], commit.commit.c_str()[0], commit.preedit.size());
    CHECK(commit.handled && commit.commit == page.candidates[1]);
    if (direct) DestroyWindow(service);
    std::printf("Native %zu-bit TSF (%s) selected the displayed candidate exactly once.\n",
                sizeof(void*) * 8, direct ? "window" : "event");
    return 0;
}
