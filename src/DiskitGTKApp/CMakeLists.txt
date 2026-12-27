cmake_minimum_required(VERSION 3.24)
# The product version, shared by every platform.
file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION" DISKIT_VERSION LIMIT_COUNT 1)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION")
project(DiskitGTKApp VERSION ${DISKIT_VERSION} LANGUAGES C CXX)

include(GNUInstallDirs)
include("${CMAKE_CURRENT_SOURCE_DIR}/../tools/linux-icons.cmake")
find_package(PkgConfig REQUIRED)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

pkg_check_modules(GTK_DEPS REQUIRED IMPORTED_TARGET
    gtk4>=4.12
    gio-unix-2.0
)
find_program(GLIB_COMPILE_RESOURCES glib-compile-resources REQUIRED)
find_package(Python3 REQUIRED COMPONENTS Interpreter)

set(DISKIT_CATALOG "${CMAKE_CURRENT_SOURCE_DIR}/../localization/Localizable.xcstrings")
set(DISKIT_LOCALIZATION_GENERATOR "${CMAKE_CURRENT_SOURCE_DIR}/../tools/localization.py")
set(DISKIT_PLURAL_RULES "${CMAKE_CURRENT_SOURCE_DIR}/../localization/plural-rules.json")
set(DISKIT_TRANSLATIONS "${CMAKE_CURRENT_BINARY_DIR}/translations")
file(GLOB DISKIT_LOCALIZED_SOURCES CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/src/*.cpp")
add_custom_command(
    OUTPUT "${DISKIT_TRANSLATIONS}/ProductStringsData.h"
        "${DISKIT_TRANSLATIONS}/io.github.funk8bit.Diskit.desktop"
    COMMAND "${Python3_EXECUTABLE}" "${DISKIT_LOCALIZATION_GENERATOR}"
        --catalog "${DISKIT_CATALOG}" --rules "${DISKIT_PLURAL_RULES}"
        --output "${DISKIT_TRANSLATIONS}"
    DEPENDS "${DISKIT_CATALOG}" "${DISKIT_LOCALIZATION_GENERATOR}"
        "${DISKIT_PLURAL_RULES}" ${DISKIT_LOCALIZED_SOURCES}
        "${CMAKE_CURRENT_SOURCE_DIR}/data/io.github.funk8bit.Diskit.desktop.in"
    VERBATIM)
add_library(diskit-product-strings STATIC src/ProductStrings.cpp src/ProductJson.cpp
    "${DISKIT_TRANSLATIONS}/ProductStringsData.h")
target_include_directories(diskit-product-strings PUBLIC src PRIVATE "${DISKIT_TRANSLATIONS}")
target_link_libraries(diskit-product-strings PUBLIC PkgConfig::GTK_DEPS)
file(RELATIVE_PATH DISKIT_LOCALE_FROM_BINDIR "${CMAKE_INSTALL_FULL_BINDIR}" "${CMAKE_INSTALL_FULL_LOCALEDIR}")
target_compile_definitions(diskit-product-strings PRIVATE
    DISKIT_BUILD_LOCALE_DIRECTORY="${DISKIT_TRANSLATIONS}/locale"
    DISKIT_INSTALL_LOCALE_RELATIVE="${DISKIT_LOCALE_FROM_BINDIR}")
target_compile_options(diskit-product-strings PRIVATE -Wall -Wextra -Wpedantic -Werror)
install(DIRECTORY "${DISKIT_TRANSLATIONS}/locale/"
    DESTINATION "${CMAKE_INSTALL_LOCALEDIR}" OPTIONAL)

include("${CMAKE_CURRENT_SOURCE_DIR}/../tools/linux-swift-bridge.cmake")

add_library(diskit-product-lifecycle STATIC
    src/ProductLifecycle.cpp
    src/ProductLifecycle.h
)

add_library(diskit-product-tree STATIC src/ProductItemDetails.cpp src/ProductTreeWorkspace.cpp src/ProductTreePane.cpp src/ProductTreemapPane.cpp
    src/ProductVolumeCapacity.cpp src/ProductNeedBin.cpp)
target_include_directories(diskit-product-tree PUBLIC src include
    "${CMAKE_CURRENT_SOURCE_DIR}/../Packages/DiskitKit/Sources/CDiskitProduct/include")
target_link_libraries(diskit-product-tree PUBLIC PkgConfig::GTK_DEPS diskit-product-strings diskit-bridge)
target_compile_options(diskit-product-tree PRIVATE -Wall -Wextra -Wpedantic -Werror)

add_library(diskit-product-chart STATIC
    src/ProductHierarchyChart.cpp
    src/ProductHierarchyChart.h
)
target_include_directories(diskit-product-chart PUBLIC src
    "${CMAKE_CURRENT_SOURCE_DIR}/../Packages/DiskitKit/Sources/CDiskitProduct/include")
target_link_libraries(diskit-product-chart PUBLIC
    PkgConfig::GTK_DEPS
    diskit-product-strings
    diskit-bridge
)
target_compile_options(diskit-product-chart PRIVATE
    -Wall -Wextra -Wpedantic -Werror
)
target_include_directories(diskit-product-lifecycle PUBLIC src)
target_link_libraries(diskit-product-lifecycle PUBLIC PkgConfig::GTK_DEPS diskit-product-strings)
target_compile_options(diskit-product-lifecycle PRIVATE
    -Wall -Wextra -Wpedantic -Werror
)

set(DISKIT_ICON_RESOURCES "")
foreach(size IN LISTS DISKIT_ICON_SIZES)
    string(APPEND DISKIT_ICON_RESOURCES "    <file alias=\"icons/${size}x${size}/apps/io.github.funk8bit.Diskit.png\">${size}.png</file>\n")
    if(size LESS 512)
        math(EXPR pixels "${size} * 2")
        string(APPEND DISKIT_ICON_RESOURCES "    <file alias=\"icons/${size}x${size}@2/apps/io.github.funk8bit.Diskit.png\">${pixels}.png</file>\n")
    endif()
endforeach()
set(DISKIT_RESOURCE_XML "${CMAKE_CURRENT_BINARY_DIR}/diskit.gresource.xml")
configure_file(resources/diskit.gresource.xml "${DISKIT_RESOURCE_XML}" @ONLY)
set(DISKIT_RESOURCE_SOURCE "${CMAKE_CURRENT_BINARY_DIR}/diskit-resources.c")
# GLib embeds PNGs in one C string. GCC/Clang support it; the pedantic warning
# concerns ISO C's minimum required limit, not these compilers' actual limits.
set_source_files_properties("${DISKIT_RESOURCE_SOURCE}" PROPERTIES
    COMPILE_OPTIONS "-Wno-overlength-strings")
set(DISKIT_RESOURCE_INPUTS
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/style.css"
    ${DISKIT_ICON_FILES}
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/icons/sunburst-view.svg"
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/icons/treemap-view.svg"
)

add_custom_command(
    OUTPUT "${DISKIT_RESOURCE_SOURCE}"
    COMMAND "${GLIB_COMPILE_RESOURCES}"
        --generate-source
        --c-name diskit
        --sourcedir "${CMAKE_CURRENT_SOURCE_DIR}/resources"
        --sourcedir "${DISKIT_ICON_ROOT}"
        --target "${DISKIT_RESOURCE_SOURCE}"
        "${DISKIT_RESOURCE_XML}"
    DEPENDS "${DISKIT_RESOURCE_XML}" ${DISKIT_RESOURCE_INPUTS}
    VERBATIM
)

add_executable(diskit
    src/main.cpp
    src/ProductApplication.cpp
    src/ProductApplication.h
    "${DISKIT_RESOURCE_SOURCE}"
)
target_include_directories(diskit PRIVATE src)
target_include_directories(diskit PRIVATE include)
target_link_libraries(diskit PRIVATE
    PkgConfig::GTK_DEPS
    diskit-product-lifecycle
    diskit-product-chart
    diskit-product-tree
    diskit-bridge
)
diskit_link_swift(diskit)
target_compile_options(diskit PRIVATE
    $<$<COMPILE_LANGUAGE:CXX>:-Wall;-Wextra;-Wpedantic;-Werror>
    $<$<COMPILE_LANGUAGE:C>:-Wall;-Wextra;-Wpedantic;-Werror>
)
# The app relocates within its prefix; GTK remains a system dependency.
foreach(DIR CMAKE_INSTALL_BINDIR CMAKE_INSTALL_DATADIR CMAKE_INSTALL_LOCALEDIR)
    if(IS_ABSOLUTE "${${DIR}}" OR "${${DIR}}" MATCHES "(^|/)\\.\\.(/|$)")
        message(FATAL_ERROR "${DIR} must stay within the prefix for relocatable GTK installation")
    endif()
endforeach()

install(TARGETS diskit RUNTIME DESTINATION "${CMAKE_INSTALL_BINDIR}")
install(FILES "${DISKIT_TRANSLATIONS}/io.github.funk8bit.Diskit.desktop"
    DESTINATION "${CMAKE_INSTALL_DATADIR}/applications")
diskit_install_icons(io.github.funk8bit.Diskit Unspecified)
