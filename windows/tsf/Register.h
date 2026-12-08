#pragma once

#include <windows.h>

namespace typeflow::tsf {

HRESULT RegisterServer() noexcept;
HRESULT UnregisterServer() noexcept;

} // namespace typeflow::tsf
