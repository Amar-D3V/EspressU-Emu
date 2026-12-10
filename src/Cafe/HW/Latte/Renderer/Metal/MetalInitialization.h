// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

#pragma once

#include <functional>

// Runs a Metal setup step. If it throws a C++ or Objective-C exception, the exception and the last
// reported stage are written to the log before it is passed on.
void RunMetalInitialization(const char* name, const std::function<void()>& initialize);

// Remembers and logs which setup stage is running, so a crash or failure can be located from the log
void LogMetalInitializationStage(const char* stage);
