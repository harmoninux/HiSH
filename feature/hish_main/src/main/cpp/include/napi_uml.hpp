// HiSH UML launcher N-API surface. Implementations live in napi_uml.cpp.
#pragma once

#include "napi/native_api.h"

#include <string>
#include <vector>

bool IsUmlAvailable();
bool StartUmlVm(const std::string &serial_unix_socket, int memory, int cpu, const std::string &init,
    const std::string &image_path, const std::string &disk_name, const std::string &seed_name,
    const std::string &shared_folder, bool shared_readonly, bool usershare,
    const std::vector<std::string> &host_forwards, const std::string &files_dir,
    const std::string &cache_dir);
bool StopUmlVm();
int UmlResize(int rows, int cols);

napi_value UmlStartVmWrap(napi_env env, napi_callback_info info);
napi_value UmlStopVmWrap(napi_env env, napi_callback_info info);
napi_value UmlResizeWrap(napi_env env, napi_callback_info info);
napi_value UmlAvailableWrap(napi_env env, napi_callback_info info);
napi_value UmlCapabilitiesWrap(napi_env env, napi_callback_info info);
