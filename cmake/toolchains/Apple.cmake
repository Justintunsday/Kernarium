# SPDX-License-Identifier: GPL-2.0-or-later
# Configure with -DUML_APPLE_PLATFORM=macos|ios|ios-simulator.

set(UML_APPLE_PLATFORM "macos" CACHE STRING "Apple target platform")
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES
    UML_APPLE_PLATFORM UML_MACOS_UNIT_ON_SEQUOIA)
set(CMAKE_OSX_ARCHITECTURES arm64 CACHE STRING "Apple architectures" FORCE)

# Each platform's SDK, CMake system name and deployment floor, which its
# dependency prefixes record as well. macOS builds at 27.0; iOS and the iOS
# Simulator build at 26.0 and guard the newer APIs they use.
if(UML_APPLE_PLATFORM STREQUAL "macos")
    set(_uml_apple_platform macosx Darwin)
    set(_uml_apple_deployment_target 27.0)
    if(UML_MACOS_UNIT_ON_SEQUOIA)
        set(_uml_apple_deployment_target 15.0)
    endif()
elseif(UML_APPLE_PLATFORM STREQUAL "ios")
    set(_uml_apple_platform iphoneos iOS)
    set(_uml_apple_deployment_target 26.0)
elseif(UML_APPLE_PLATFORM STREQUAL "ios-simulator")
    set(_uml_apple_platform iphonesimulator iOS)
    set(_uml_apple_deployment_target 26.0)
else()
    message(FATAL_ERROR "Unknown UML_APPLE_PLATFORM=${UML_APPLE_PLATFORM}")
endif()
list(POP_FRONT _uml_apple_platform _uml_apple_sdk CMAKE_SYSTEM_NAME)
execute_process(
    COMMAND xcrun --sdk ${_uml_apple_sdk} --show-sdk-path
    OUTPUT_VARIABLE _uml_apple_sdk_path
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY)
set(CMAKE_OSX_SYSROOT "${_uml_apple_sdk_path}" CACHE PATH "Apple SDK" FORCE)
# The platform's floor is its only target. A tree configured at another floor
# keeps that target in its cache, and a preset does not reset it, so any other
# value is refused instead of building at it. An unset or empty target takes
# the floor.
if(DEFINED CMAKE_OSX_DEPLOYMENT_TARGET AND
        NOT "${CMAKE_OSX_DEPLOYMENT_TARGET}" STREQUAL "" AND
        NOT "${CMAKE_OSX_DEPLOYMENT_TARGET}" STREQUAL
            "${_uml_apple_deployment_target}")
    message(FATAL_ERROR
        "CMAKE_OSX_DEPLOYMENT_TARGET=${CMAKE_OSX_DEPLOYMENT_TARGET} is cached "
        "or was passed, but UML_APPLE_PLATFORM=${UML_APPLE_PLATFORM} builds at "
        "the deployment floor ${_uml_apple_deployment_target}. Do not pass "
        "-DCMAKE_OSX_DEPLOYMENT_TARGET. Configure with --fresh, or in a new "
        "binary directory, to drop the cached value.")
endif()
set(CMAKE_OSX_DEPLOYMENT_TARGET ${_uml_apple_deployment_target}
    CACHE STRING "Deployment target" FORCE)

# The macOS arm64 default target enables the optional mnemonics used by the
# existing assembly bodies. iOS defaults to a more conservative baseline, so
# expose the required option to the CPU implementation and apply it globally
# only to standalone assembly sources. Ordinary C and C++ targets retain the
# platform baseline. Runtime feature selection remains the sole authority for
# executing optional host operations.
if(NOT UML_APPLE_PLATFORM STREQUAL "macos")
    set(UML_APPLE_CPU_INLINE_ASM_COMPILE_OPTION
        "-march=armv8.2-a+fp16+dotprod+crypto+fcma")
    add_compile_options(
        $<$<COMPILE_LANGUAGE:ASM>:${UML_APPLE_CPU_INLINE_ASM_COMPILE_OPTION}>)
endif()
