#pragma once

#include <windows.h>

namespace typeflow::tsf {

// The tray may not be able to post to an elevated client (UIPI), or the host
// may not pump the message window. Ask the tray about the focus, never the key.
class LocalMode {
public:
    void Notify(HWND focus, bool enabled, ULONGLONG now = GetTickCount64()) noexcept {
        window = focus;
        // A later readiness notification can be lost. Probe again after a
        // short grace period, still asking only for mode, never sending a key.
        retryAfter = enabled ? 0 : now + 500;
        active = enabled;
    }

    template<class Query>
    bool Enabled(HWND focus, HWND service, WPARAM vk, ULONGLONG now, Query query) {
        if (!focus || !service) return false;
        if (focus != window) {
            *this = {};
            window = focus;
        }
        if (active) return true;
        if (vk < 'A' || vk > 'Z' || now < retryAfter) return false;
        retryAfter = now + 500;
        active = query(focus, service);
        return active;
    }

private:
    HWND window = nullptr;
    bool active = false;
    ULONGLONG retryAfter = 0;
};

} // namespace typeflow::tsf
