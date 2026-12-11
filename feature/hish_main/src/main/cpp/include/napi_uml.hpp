// HiSH UML launcher N-API surface. Implementations live in napi_uml.cpp.
#pragma once

#include "napi/native_api.h"

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

bool IsUmlAvailable();
bool StartUmlVm(const std::string &serial_unix_socket, int memory, int cpu, const std::string &init,
    const std::string &image_path, const std::string &disk_name, const std::string &seed_name,
    const std::string &shared_folder, bool shared_readonly, bool usershare,
    const std::vector<std::string> &host_forwards, const std::string &files_dir,
    const std::string &cache_dir, const std::string &timezone, const std::string &timezone_posix,
    int tab_slots);
bool StopUmlVm();
int UmlResize(int rows, int cols);
int UmlOpenTab();
bool UmlCloseTab(int slot);
int UmlTabInput(int slot, const uint8_t *data, size_t length);
int UmlTabResize(int slot, int rows, int cols);

napi_value UmlStartVmWrap(napi_env env, napi_callback_info info);
napi_value UmlStopVmWrap(napi_env env, napi_callback_info info);
napi_value UmlResizeWrap(napi_env env, napi_callback_info info);
napi_value UmlAvailableWrap(napi_env env, napi_callback_info info);
napi_value UmlCapabilitiesWrap(napi_env env, napi_callback_info info);
napi_value UmlOpenTabWrap(napi_env env, napi_callback_info info);
napi_value UmlCloseTabWrap(napi_env env, napi_callback_info info);
napi_value UmlTabInputWrap(napi_env env, napi_callback_info info);
napi_value UmlTabResizeWrap(napi_env env, napi_callback_info info);
napi_value UmlOnTabDataWrap(napi_env env, napi_callback_info info);
napi_value UmlOnTabsReadyWrap(napi_env env, napi_callback_info info);
napi_value UmlOnTabExitWrap(napi_env env, napi_callback_info info);
napi_value UmlTabsWrap(napi_env env, napi_callback_info info);
