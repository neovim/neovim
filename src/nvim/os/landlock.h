#pragma once

#include <stdbool.h>
#ifdef __linux__
# include <sys/ioctl.h>
# include <termios.h>
#else
struct termios;
struct winsize;
#endif

#include "nvim/api/private/defs.h"  // IWYU pragma: keep
#include "nvim/memory_defs.h"  // IWYU pragma: keep

typedef enum {
  kLandlockOff = 0,      ///< turned off by the user
  kLandlockActive,       ///< applied
  kLandlockUnavailable,  ///< the kernel has no Landlock
  kLandlockFailed,       ///< a Landlock system call failed
} LandlockStatus;

#include "os/landlock.h.generated.h"
