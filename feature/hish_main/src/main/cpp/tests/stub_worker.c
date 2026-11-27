/* SPDX-License-Identifier: MIT
 * Stand-in for libuml_shell_worker.so in the host checks. The runner builds
 * three flavors by defining STUB_ENTRY, STUB_LAUNCH and STUB_IMPORTS. */
#include <stddef.h>

#if STUB_ENTRY
__attribute__((visibility("default"))) void UmlWorkerRun(const void *request)
{
    (void)request;
}
#endif

__attribute__((visibility("default"))) const char UmlWorkerLaunchContract[] =
    "UML_LAUNCH_SHA256=" STUB_LAUNCH;
__attribute__((visibility("default"))) const char UmlWorkerImports[] =
    "UML_KERNEL_IMPORTS_SHA256=" STUB_IMPORTS;
