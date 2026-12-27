cmake_minimum_required(VERSION 3.24)
# The product version, shared by every platform.
file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION" DISKIT_VERSION LIMIT_COUNT 1)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION")
project(DiskitKDEApp VERSION ${DISKIT_VERSION} LANGUAGES CXX)
include(GNUInstallDirs)
include("${CMAKE_CURRENT_SOURCE_DIR}/../tools/linux-icons.cmake")
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
find_package(Qt6 6.8 REQUIRED COMPONENTS Core DBus Gui Widgets Qml Quick QuickControls2)
find_package(KF6Kirigami REQUIRED)
find_package(KF6KIO REQUIRED)
find_package(PkgConfig REQUIRED)
pkg_check_modules(LINUX_MOUNTS REQUIRED IMPORTED_TARGET gio-unix-2.0)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
find_program(DISKIT_LRELEASE NAMES lrelease6 lrelease HINTS /usr/lib/qt6/bin REQUIRED)
qt_standard_project_setup(REQUIRES 6.8)
include("${CMAKE_CURRENT_SOURCE_DIR}/../tools/linux-swift-bridge.cmake")
add_compile_options(-Wall -Wextra -Wpedantic -Werror)
set(ROOT "${CMAKE_CURRENT_SOURCE_DIR}/..")
# Configure-time generation enumerates languages; catalog edits trigger reconfiguration.
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${ROOT}/localization/Localizable.xcstrings" "${ROOT}/localization/plural-rules.json"
    "${ROOT}/tools/localization.py" "${ROOT}/tools/localization-qt.py"
    "${CMAKE_CURRENT_SOURCE_DIR}/data/diskit-kde.desktop.in")
execute_process(COMMAND "${Python3_EXECUTABLE}" "${ROOT}/tools/localization-qt.py"
    --output "${CMAKE_CURRENT_BINARY_DIR}/translations" COMMAND_ERROR_IS_FATAL ANY)
file(GLOB TS_FILES "${CMAKE_CURRENT_BINARY_DIR}/translations/*.ts")
set(QM_FILES)
foreach(TS IN LISTS TS_FILES)
    string(REGEX REPLACE "\\.ts$" ".qm" QM "${TS}")
    add_custom_command(OUTPUT "${QM}" COMMAND "${DISKIT_LRELEASE}" "${TS}" -qm "${QM}" DEPENDS "${TS}" VERBATIM)
    list(APPEND QM_FILES "${QM}")
endforeach()
add_library(diskit-kde-binding STATIC src/Session.cpp src/Session.h src/FolderDialog.cpp src/FolderDialog.h src/TreeWorkspace.cpp src/TreeWorkspace.h src/TreeRows.cpp src/TreeRows.h src/Strings.cpp src/Strings.h src/SnapshotJSON.cpp src/SnapshotJSON.h)
# Use the current production ABI, never the historical Qt prototype header.
target_include_directories(diskit-kde-binding PUBLIC src "${ROOT}/DiskitGTKApp/include"
    "${ROOT}/Packages/DiskitKit/Sources/CDiskitProduct/include")
target_link_libraries(diskit-kde-binding PUBLIC Qt6::Core Qt6::Gui Qt6::DBus Qt6::Quick Qt6::Widgets KF6::KIOFileWidgets PkgConfig::LINUX_MOUNTS diskit-bridge)
qt_add_resources(diskit-kde-binding translations PREFIX /diskit/translations
    BASE "${CMAKE_CURRENT_BINARY_DIR}/translations" FILES ${QM_FILES})
qt_add_executable(diskit-kde src/main.cpp)
qt_add_resources(diskit-kde application-icons PREFIX /diskit/icons
    BASE "${DISKIT_ICON_ROOT}" FILES ${DISKIT_ICON_FILES})
add_library(diskit-kde-chart STATIC src/Chart.cpp src/Chart.h)
target_include_directories(diskit-kde-chart PUBLIC src "${ROOT}/Packages/DiskitKit/Sources/CDiskitProduct/include")
target_link_libraries(diskit-kde-chart PUBLIC Qt6::Quick diskit-bridge)
add_library(diskit-kde-native-actions STATIC src/NativeActions.cpp src/NativeActions.h)
target_link_libraries(diskit-kde-native-actions PUBLIC diskit-kde-binding KF6::KIOGui)
target_link_libraries(diskit-kde PRIVATE diskit-kde-binding diskit-kde-chart diskit-kde-native-actions Qt6::Widgets Qt6::QuickControls2)
diskit_link_swift(diskit-kde)
# Qt 6.12 writes a qt.conf beside the app in the build tree (shared by every
# binary there) naming the build directory as the QML import path, where KDE's
# platform theme looks for org.kde.desktop: it finds none and the app gets
# Fusion. The module loads from its resources (qrc:/qt/qml), as
# the installed app's does, so it needs no qt.conf; before 6.12 Qt wrote none.
set(DISKIT_QML_MODULE_OPTIONS)
if(Qt6_VERSION VERSION_GREATER_EQUAL 6.12)
    set(DISKIT_QML_MODULE_OPTIONS NO_GENERATE_QTCONF)
endif()
qt_add_qml_module(diskit-kde URI Diskit.KDE VERSION 1.0 ${DISKIT_QML_MODULE_OPTIONS} RESOURCES qml/icons/sunburst.svg qml/icons/treemap.svg QML_FILES qml/Main.qml qml/EmptyResult.qml qml/ResultsPane.qml qml/TreePane.qml qml/TreemapWorkspace.qml qml/WorkspaceSplitHandle.qml qml/FileTypesPane.qml qml/CapacityBar.qml qml/GatheredPane.qml qml/Overview.qml qml/ScanSummary.qml qml/ScanStatus.qml qml/PlainToolTip.qml qml/WorkspaceToolTip.qml qml/PlainInlineMessage.qml)
# The app relocates within its prefix; Qt and KDE remain system dependencies.
foreach(DIR CMAKE_INSTALL_BINDIR CMAKE_INSTALL_DATADIR)
    if(IS_ABSOLUTE "${${DIR}}" OR "${${DIR}}" MATCHES "(^|/)\\.\\.(/|$)")
        message(FATAL_ERROR "${DIR} must stay within the prefix for relocatable KDE installation")
    endif()
endforeach()
# Nothing of its own to find; Qt's default would leave blank search paths.
set_target_properties(diskit-kde PROPERTIES INSTALL_RPATH "")
install(TARGETS diskit-kde RUNTIME DESTINATION "${CMAKE_INSTALL_BINDIR}" COMPONENT diskit-kde)
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/translations/diskit-kde.desktop"
    DESTINATION "${CMAKE_INSTALL_DATADIR}/applications" COMPONENT diskit-kde)
diskit_install_icons(diskit-kde diskit-kde)
