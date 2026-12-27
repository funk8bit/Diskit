# The Swift bridge both Linux clients link, with the Swift libraries it uses,
# statically: the program then needs neither beside it (docs/build.md). Include
# after project(); link diskit-bridge, and call diskit_link_swift on the program.
if(NOT EXISTS "${DISKIT_BRIDGE_LIBRARY}")
    message(FATAL_ERROR "Set DISKIT_BRIDGE_LIBRARY to the built libDiskitFrontendBridge.a")
endif()
find_program(DISKIT_SWIFT swift REQUIRED)
execute_process(COMMAND "${DISKIT_SWIFT}" -static-stdlib -print-target-info
    OUTPUT_VARIABLE DISKIT_SWIFT_TARGET COMMAND_ERROR_IS_FATAL ANY)
string(JSON DISKIT_SWIFT_LIBRARIES GET "${DISKIT_SWIFT_TARGET}" paths runtimeLibraryPaths 0)
string(JSON DISKIT_SWIFT_ARCH GET "${DISKIT_SWIFT_TARGET}" target arch)
# Registers the program's Swift types with the Swift runtime.
set(DISKIT_SWIFT_START "${DISKIT_SWIFT_LIBRARIES}/${DISKIT_SWIFT_ARCH}/swiftrt.o")
if(NOT EXISTS "${DISKIT_SWIFT_START}")
    message(FATAL_ERROR "This Swift toolchain has no static libraries: ${DISKIT_SWIFT_START} is missing")
endif()

# The libraries `swift-autolink-extract` lists for the bridge.
set(DISKIT_SWIFT_ARCHIVES)
foreach(NAME swiftCore swiftObservation swift_Concurrency swift_StringProcessing
        swift_RegexParser swiftSynchronization swiftGlibc BlocksRuntime dispatch
        swiftDispatch _FoundationICU CoreFoundation Foundation FoundationEssentials
        FoundationInternationalization _FoundationCShims _FoundationCollections)
    list(APPEND DISKIT_SWIFT_ARCHIVES "${DISKIT_SWIFT_LIBRARIES}/lib${NAME}.a")
endforeach()

# linux-icu-data.cpp takes the place of ICU's data under the name this toolchain
# gives it, which carries ICU's version.
execute_process(COMMAND "${CMAKE_NM}" "${DISKIT_SWIFT_LIBRARIES}/lib_FoundationICU.a"
    OUTPUT_VARIABLE DISKIT_ICU_SYMBOLS ERROR_QUIET COMMAND_ERROR_IS_FATAL ANY)
string(REGEX MATCH "icudt[0-9]+_dat" DISKIT_ICU_DATA "${DISKIT_ICU_SYMBOLS}")
unset(DISKIT_ICU_SYMBOLS)
if(NOT DISKIT_ICU_DATA)
    message(FATAL_ERROR "This Swift toolchain's lib_FoundationICU.a names its data in a new way; update linux-swift-bridge.cmake")
endif()

# Without that data these parts of Foundation fail or give wrong results.
# simplified: a list of names, so a use through another part of Foundation is
# not seen; add the name here if one turns up.
execute_process(COMMAND "${CMAKE_NM}" --undefined-only "${DISKIT_BRIDGE_LIBRARY}"
    OUTPUT_VARIABLE DISKIT_BRIDGE_CALLS ERROR_QUIET COMMAND_ERROR_IS_FATAL ANY)
string(CONCAT DISKIT_ICU_PARTS
    "30FoundationInternationalization|20InternationalizationE|15StringTransformV|17regularExpression|"
    "10Foundation[0-9]+([A-Za-z]*Formatter|NSRegularExpression|NSLocale|NSCalendar|NSTimeZone|NSDateComponents)C|"
    "20FoundationEssentials(6Locale|8Calendar|8TimeZone)V|"
    "(10FoundationE|8NSStringC)[0-9]+(localized|folding|applyingTransform|enumerateSubstrings|enumerateLinguistic)")
string(REGEX MATCHALL "[$]s[A-Za-z0-9_]*(${DISKIT_ICU_PARTS})[A-Za-z0-9_]*"
    DISKIT_ICU_CALLS "${DISKIT_BRIDGE_CALLS}")
unset(DISKIT_BRIDGE_CALLS)
if(DISKIT_ICU_CALLS)
    list(REMOVE_DUPLICATES DISKIT_ICU_CALLS)
    execute_process(COMMAND "${DISKIT_SWIFT}" demangle --compact ${DISKIT_ICU_CALLS}
        OUTPUT_VARIABLE DISKIT_ICU_CALLS)
    message(FATAL_ERROR "The Linux programs leave out ICU's data (docs/build.md), which the bridge now calls for. "
        "Do this without Foundation's formatting, locales, calendars, regular expressions or localized comparison:\n${DISKIT_ICU_CALLS}")
endif()

add_library(diskit-bridge INTERFACE)
# The whole bridge, since Swift finds some of its types only at run time.
target_link_libraries(diskit-bridge INTERFACE
    "$<LINK_LIBRARY:WHOLE_ARCHIVE,${DISKIT_BRIDGE_LIBRARY}>"
    "$<LINK_GROUP:RESCAN,${DISKIT_SWIFT_ARCHIVES}>"
    stdc++ m pthread util dl)

function(diskit_link_swift PROGRAM)
    target_sources(${PROGRAM} PRIVATE "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/linux-glibc-math.cpp"
        "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/linux-icu-data.cpp")
    set_property(SOURCE "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/linux-icu-data.cpp"
        PROPERTY COMPILE_DEFINITIONS "DISKIT_ICU_DATA=${DISKIT_ICU_DATA}")
    target_link_libraries(${PROGRAM} PRIVATE "${DISKIT_SWIFT_START}")
    # Keep these copies from standing in for a system library's own.
    target_link_options(${PROGRAM} PRIVATE LINKER:--exclude-libs,ALL)
    # A Release program's symbols and debug information go to <program>.debug,
    # where a debugger beside both finds them.
    if(CMAKE_BUILD_TYPE STREQUAL "Release")
        add_custom_command(TARGET ${PROGRAM} POST_BUILD
            COMMAND "${CMAKE_OBJCOPY}" --only-keep-debug "$<TARGET_FILE:${PROGRAM}>" "$<TARGET_FILE:${PROGRAM}>.debug"
            COMMAND "${CMAKE_STRIP}" "$<TARGET_FILE:${PROGRAM}>"
            COMMAND "${CMAKE_OBJCOPY}" "--add-gnu-debuglink=$<TARGET_FILE:${PROGRAM}>.debug" "$<TARGET_FILE:${PROGRAM}>"
            VERBATIM)
    endif()
endfunction()
