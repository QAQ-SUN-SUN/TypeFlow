cmake_minimum_required(VERSION 3.20)

project(TypeFlowTSF VERSION 0.1.0 LANGUAGES CXX RC)

if(NOT WIN32)
    message(FATAL_ERROR "TypeFlowTSF can only be built on Windows.")
endif()

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

add_library(TypeFlowTSF SHARED
    DllMain.cpp
    ClassFactory.h
    ClassFactory.cpp
    CandidateUI.cpp
    Register.h
    Register.cpp
    Guids.h
    TextService.h
    TextService.cpp
    EditSession.h
    EditSession.cpp
    PipeBridge.h
    PipeBridge.cpp
    TypeFlowTSF.def
    TypeFlowTSF.rc
)

target_compile_definitions(TypeFlowTSF PRIVATE
    UNICODE
    _UNICODE
    NOMINMAX
    WINVER=0x0A00
    _WIN32_WINNT=0x0A00
)

if(MSVC)
    target_compile_options(TypeFlowTSF PRIVATE
        /W4
        /utf-8
        /EHsc
        /permissive-
        /experimental:deterministic
    )
    target_link_options(TypeFlowTSF PRIVATE
        /BREPRO
        $<$<CONFIG:Release>:/PDBALTPATH:%_PDB%>
    )
    # Use static CRT (/MT) so TypeFlowTSF.dll can be loaded into any process
    # (including UWP/Edge/Notepad) without requiring VC++ Redistributable DLLs.
    set_property(TARGET TypeFlowTSF PROPERTY
        MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>"
    )
endif()

target_link_libraries(TypeFlowTSF PRIVATE
    ole32.lib
    oleaut32.lib
    advapi32.lib
    imm32.lib
    user32.lib
    uuid.lib
)

set_target_properties(TypeFlowTSF PROPERTIES
    OUTPUT_NAME "TypeFlowTSF"
    PREFIX ""
)

add_executable(TypeFlowCandidateTest EXCLUDE_FROM_ALL
    ../../Tests/WindowsPrivacy/CandidateUI.cpp CandidateUI.cpp)
target_include_directories(TypeFlowCandidateTest PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_compile_definitions(TypeFlowCandidateTest PRIVATE UNICODE _UNICODE NOMINMAX)
target_compile_options(TypeFlowCandidateTest PRIVATE $<$<CXX_COMPILER_ID:MSVC>:/utf-8>)
target_link_libraries(TypeFlowCandidateTest PRIVATE ole32.lib oleaut32.lib uuid.lib user32.lib)
