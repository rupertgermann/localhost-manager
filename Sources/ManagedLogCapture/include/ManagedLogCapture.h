#pragma once

#define MANAGED_STDOUT_LOG "stdout.log"
#define MANAGED_STDERR_LOG "stderr.log"
#define MANAGED_CAPTURE_MARKER "de.lokalhost-manager.capture-v1"

int capture_managed_command(const char *capacity, const char *command, const char *run_folder);
