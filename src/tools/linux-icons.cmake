# Shared artwork only: either Linux frontend can build and install independently.
set(DISKIT_ICON_ROOT "${CMAKE_CURRENT_LIST_DIR}/../../resources/artwork/linux")
set(DISKIT_ICON_SIZES 16 24 32 48 64 128 256 512)
set(DISKIT_ICON_FILES)
# 96 pixels supplies the 48-pixel icon at 2x.
list(APPEND DISKIT_ICON_FILES "${DISKIT_ICON_ROOT}/96.png")
foreach(size IN LISTS DISKIT_ICON_SIZES)
    list(APPEND DISKIT_ICON_FILES "${DISKIT_ICON_ROOT}/${size}.png")
endforeach()

function(diskit_install_icons name component)
    foreach(size IN LISTS DISKIT_ICON_SIZES)
        install(FILES "${DISKIT_ICON_ROOT}/${size}.png"
            DESTINATION "${CMAKE_INSTALL_DATADIR}/icons/hicolor/${size}x${size}/apps"
            RENAME "${name}.png" COMPONENT "${component}")
        if(size LESS 512)
            math(EXPR pixels "${size} * 2")
            install(FILES "${DISKIT_ICON_ROOT}/${pixels}.png"
                DESTINATION "${CMAKE_INSTALL_DATADIR}/icons/hicolor/${size}x${size}@2/apps"
                RENAME "${name}.png" COMPONENT "${component}")
        endif()
    endforeach()
endfunction()
