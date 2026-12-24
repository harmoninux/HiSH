# minimum version of CMake.
cmake_minimum_required(VERSION 3.5.0)
project(hish)
set(PROJECT_LANGUAGE C)
if(DEFINED CMAKE_CXX_COMPILER)
  set(CMAKE_CXX_STANDARD 17)
  list(APPEND PROJECT_LANGUAGES CXX)
endif(DEFINED CMAKE_CXX_COMPILER)

project(HiSH VERSION 1.0.0 LANGUAGES ${PROJECT_LANGUAGES})

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

# zlib unpacks the UML seed container on first launch.
find_package(ZLIB)
if(ZLIB_FOUND)
    message(STATUS "zlib found: ${ZLIB_LIBRARIES}")
else()
    message(FATAL_ERROR "zlib is required for the UML seed container")
endif()

# Include directories
include_directories(
    ${NATIVERENDER_ROOT_PATH}
    ${NATIVERENDER_ROOT_PATH}/include
    ${ZLIB_INCLUDE_DIRS}
    # HiSH's own declaration of the uml-ohos launch interface and the contract
    # identities of the staged worker (deps/uml/stage-artifacts.sh)
    ${NATIVERENDER_ROOT_PATH}/../../../../../deps/uml/abi
)

# HiSH sources
add_library(hish_main SHARED
    napi_init.cpp
    napi_uml.cpp
    uml_disk.cpp
)

target_link_libraries(hish_main PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    ${ZLIB_LIBRARIES}
)
