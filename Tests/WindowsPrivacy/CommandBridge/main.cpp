#include "PipeBridge.h"
#include <cstdio>

using namespace typeflow::tsf;
namespace typeflow::tsf {
void DllAddRef() noexcept {}
void DllRelease() noexcept {}
}

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "Command bridge failed at %d: %s\n", __LINE__, #x); return 1; } } while (false)

int wmain(int argc, wchar_t** argv) {
    CHECK(argc == 2 && std::wstring(argv[1]).starts_with(L"TypeFlow-Command-Test-"));
    const std::wstring path = L"\\\\.\\pipe\\" + std::wstring(argv[1]);
    PipeBridge::kPipeName = path.c_str();
    CHECK(std::getchar() == '1'); // the server now knows this client's PID
    const auto focus = reinterpret_cast<HWND>(0x7fffffe0);
    const auto service = reinterpret_cast<HWND>(0x7fffffe2);
    constexpr int64_t epoch = (1LL << 37) + 7, seq = epoch + 3;
    auto key = [&](int code, int64_t revision) {
        return PipeBridge::LocalKey(focus, service, epoch, revision, code, false, {});
    };
    CHECK(PipeBridge::QueryLocalMode(focus, service));
    CHECK(key('s', seq - 2).handled);
    CHECK(key('h', seq - 1).handled);
    const auto page = key('i', seq);
    CHECK(page.handled && page.candidateUI && page.candidates.size() > 1 && page.signal.size() == 32);
    const auto name = L"Local\\TypeFlow.Cmd." + std::wstring(page.signal.begin(), page.signal.end());
    HANDLE signal = OpenEventW(SYNCHRONIZE, FALSE, name.c_str());
    CHECK(signal);
    key(-10, seq);
    CHECK(WaitForSingleObject(signal, 3000) == WAIT_OBJECT_0);
    CHECK(PipeBridge::TakeCommand(focus, service, epoch, seq - (1LL << 32)) == -2);
    CHECK(PipeBridge::TakeCommand(focus, service, epoch, seq) == 1);
    CHECK(WaitForSingleObject(signal, 0) == WAIT_TIMEOUT);
    CloseHandle(signal);
    CHECK(PipeBridge::TakeCommand(focus, service, epoch, seq) == -2);
    const auto commit = key(0x10001, seq + 1);
    CHECK(commit.handled && commit.commit == page.candidates[1]);
    std::printf("Native %zu-bit TSF pipe client selected the displayed candidate exactly once.\n", sizeof(void*) * 8);
    return 0;
}
