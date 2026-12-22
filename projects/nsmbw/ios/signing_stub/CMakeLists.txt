# An empty app with the game's bundle ID. Building it lets Xcode create or refresh the provisioning
# profile; build_nsmbw_ios.sh then signs the real app with that profile.
cmake_minimum_required(VERSION 3.25)
project(NsmbwSigning C)
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/main.c" "int main(void) { return 0; }\n")
add_executable(stub MACOSX_BUNDLE "${CMAKE_CURRENT_BINARY_DIR}/main.c")
set_target_properties(stub PROPERTIES
    MACOSX_BUNDLE_GUI_IDENTIFIER "${BUNDLE_ID}"
    XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${BUNDLE_ID}"
    XCODE_ATTRIBUTE_CODE_SIGN_STYLE Automatic
    XCODE_ATTRIBUTE_DEVELOPMENT_TEAM "${TEAM}"
    XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2")
