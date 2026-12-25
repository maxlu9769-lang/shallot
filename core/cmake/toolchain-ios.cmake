# Cross-compiles for arm64 iPadOS with clang and lld on Linux.
#
# The target is the simulator, but the same static libraries go into the app for real
# devices: both are arm64 with the same ABI, and only the final link marks the platform.
# IOS_SDK_ROOT is the folder with iPhoneSimulator.platform, see scripts/env.sh.
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_PROCESSOR arm64)

if(NOT IOS_SDK_ROOT)
    set(IOS_SDK_ROOT "$ENV{IOS_SDK_ROOT}")
endif()
if(NOT IOS_SDK_ROOT)
    message(FATAL_ERROR "Set IOS_SDK_ROOT")
endif()

set(CMAKE_OSX_ARCHITECTURES arm64 CACHE STRING "")
set(CMAKE_OSX_DEPLOYMENT_TARGET "18.0" CACHE STRING "")
set(CMAKE_OSX_SYSROOT "${IOS_SDK_ROOT}/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk" CACHE PATH "")

set(CMAKE_C_COMPILER clang)
set(CMAKE_CXX_COMPILER clang++)
set(CMAKE_AR llvm-ar)
set(CMAKE_RANLIB llvm-ranlib)
set(CMAKE_INSTALL_NAME_TOOL llvm-install-name-tool)

set(CMAKE_C_FLAGS_INIT "-target arm64-apple-ios18.0-simulator")
set(CMAKE_ASM_FLAGS_INIT "-target arm64-apple-ios18.0-simulator")
set(CMAKE_ASM_FLAGS "-target arm64-apple-ios18.0-simulator" CACHE STRING "" FORCE)
# Without this clang takes the C++ headers of the Linux system. They assume that every
# function exists, and the app then fails to start on iPadOS versions without it.
set(CMAKE_CXX_FLAGS_INIT "-target arm64-apple-ios18.0-simulator -nostdinc++ -isystem ${CMAKE_OSX_SYSROOT}/usr/include/c++/v1")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-fuse-ld=lld")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-fuse-ld=lld")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "-fuse-ld=lld")

set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

# Signed SDK layout: CMake's iOS platform module sets CMAKE_FIND_ROOT_PATH_MODE_*
# to ONLY, which re-roots every find_* result into the SDK and hides our
# prebuilt cross deps. Search both the SDK and the real filesystem.
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH)
