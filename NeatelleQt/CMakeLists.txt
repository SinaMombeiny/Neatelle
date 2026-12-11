cmake_minimum_required(VERSION 3.21)
project(NeatelleQt VERSION 1.0.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_AUTOMOC ON)

if(APPLE)
    enable_language(OBJCXX)
    foreach(_qt_prefix "/opt/homebrew/opt/qt" "/opt/homebrew/opt/qt@6" "/usr/local/opt/qt")
        if(EXISTS "${_qt_prefix}")
            list(APPEND CMAKE_PREFIX_PATH "${_qt_prefix}")
        endif()
    endforeach()
endif()

find_package(Qt6 6.5 REQUIRED COMPONENTS Quick QuickControls2)
qt_standard_project_setup(REQUIRES 6.5)

set(NEATELLE_CORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/NeatelleCore")

set(NEATELLE_CORE_SOURCES
    "${NEATELLE_CORE_DIR}/NeatelleCore.cpp"
    "${NEATELLE_CORE_DIR}/Markdown.cpp"
    "${NEATELLE_CORE_DIR}/Ed25519.cpp"
)

if(APPLE)
    list(APPEND NEATELLE_CORE_SOURCES "${NEATELLE_CORE_DIR}/NeatelleUpdater.cpp")
else()
    list(APPEND NEATELLE_CORE_SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/src/UpdaterStub.cpp")
endif()

add_library(NeatelleCore STATIC ${NEATELLE_CORE_SOURCES})
target_include_directories(NeatelleCore PUBLIC "${NEATELLE_CORE_DIR}/include")
target_compile_features(NeatelleCore PUBLIC cxx_std_23)

if(APPLE)
    find_library(COREFOUNDATION_FRAMEWORK CoreFoundation REQUIRED)
    target_link_libraries(NeatelleCore PUBLIC "${COREFOUNDATION_FRAMEWORK}")
endif()

set(NEATELLE_QT_SOURCES
    src/main.cpp
    src/NeatelleBackend.hpp
    src/NeatelleBackend.cpp
    src/MacWindowHelper.hpp
)

if(APPLE)
    list(APPEND NEATELLE_QT_SOURCES src/MacWindowHelper.mm)
endif()

qt_add_executable(NeatelleQt ${NEATELLE_QT_SOURCES})

qt_add_qml_module(NeatelleQt
    URI Neatelle
    VERSION 1.0
    QML_FILES
        qml/Main.qml
        qml/NotesPanel.qml
        qml/PreferencesDialog.qml
        qml/LinkDialog.qml
)

set_target_properties(NeatelleQt PROPERTIES
    MACOSX_BUNDLE TRUE
    MACOSX_BUNDLE_BUNDLE_NAME "Neatelle"
    MACOSX_BUNDLE_GUI_IDENTIFIER "com.sinamombeiny.neatelle.qt"
    WIN32_EXECUTABLE TRUE
)

target_link_libraries(NeatelleQt PRIVATE
    Qt6::Quick
    Qt6::QuickControls2
    NeatelleCore
)

if(APPLE)
    find_library(APPKIT_FRAMEWORK AppKit REQUIRED)
    target_link_libraries(NeatelleQt PRIVATE "${APPKIT_FRAMEWORK}")
endif()

target_compile_features(NeatelleQt PRIVATE cxx_std_23)
