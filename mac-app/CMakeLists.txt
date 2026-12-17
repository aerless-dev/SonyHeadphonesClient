# Headphone Control app targets (enable with -DMDR_BUILD_HEADPHONE_APP=ON). iPhone build only; the Mac app uses build.sh.
if (IOS)
    add_executable(HeadphoneControlIOS MACOSX_BUNDLE ios_main.mm engine.hpp ui.html)
    set_source_files_properties(ui.html PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
    target_compile_options(HeadphoneControlIOS PRIVATE -fobjc-arc)
    target_compile_features(HeadphoneControlIOS PRIVATE cxx_std_20)
    target_include_directories(HeadphoneControlIOS PRIVATE ${CMAKE_SOURCE_DIR}/libmdr/include ${CMAKE_SOURCE_DIR}/libmdr-bt/include)
    target_link_libraries(HeadphoneControlIOS PRIVATE mdr mdr-bt
        "-framework UIKit" "-framework WebKit" "-framework MediaPlayer" "-framework ExternalAccessory" "-framework Foundation")
    set_target_properties(HeadphoneControlIOS PROPERTIES
        MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/Info-iOS.plist
        XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "ai.aerless.headphonecontrol"
        XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
        OUTPUT_NAME "HeadphoneControl")
endif ()
