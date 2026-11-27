# SPDX-License-Identifier: MIT
# Prints the launch contract digest of a uml-ohos workspace.
#
# Usage:
#   cmake -S deps/uml/launch-contract -B <build-dir> -DLAUNCH_SESSION=<uml-ohos>/runtime/session
# Output: one status line "-- UML_LAUNCH_SHA256=<64 hex digits>".
#
# The digest is whatever uml-ohos's own runtime/session/launch_contract.cmake
# computes for a worker built against that workspace, so the header list is
# never duplicated here. deps/uml/stage-artifacts.sh compares it with the
# string the staged worker exports. The project exists only to give that
# function a compilable target to work on: it is configured, never built, and
# needs nothing more than a C compiler for CMake's probe.
cmake_minimum_required(VERSION 3.16)
project(hish_launch_contract LANGUAGES C)

if(NOT LAUNCH_SESSION)
    message(FATAL_ERROR "LAUNCH_SESSION must point to the uml-ohos runtime/session directory")
endif()
include("${LAUNCH_SESSION}/launch_contract.cmake")
add_library(hish_launch_contract OBJECT launch_contract.c)
uml_launch_contract(hish_launch_contract "${LAUNCH_SESSION}")
get_target_property(definitions hish_launch_contract COMPILE_DEFINITIONS)
foreach(definition IN LISTS definitions)
    if(definition MATCHES "^UML_LAUNCH_CONTRACT=\"([0-9a-f]+)\"$")
        message(STATUS "UML_LAUNCH_SHA256=${CMAKE_MATCH_1}")
    endif()
endforeach()
