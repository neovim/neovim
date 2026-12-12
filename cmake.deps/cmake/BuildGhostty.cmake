get_externalproject_options(ghostty ${DEPS_IGNORE_SHA})

set(GHOSTTY_CMAKE_ARGS ${DEPS_CMAKE_ARGS})

# Ghostty's Debug mode makes terminal tests slow enough for check_term_rep() in
# test/functional/terminal/buffer_spec.lua to hit a 30-second timeout on some CI
# runners, so we always build in release mode.
list(APPEND GHOSTTY_CMAKE_ARGS -D CMAKE_BUILD_TYPE=RelWithDebInfo)

# Zig targets the build machine's CPU by default, so the library may crash with SIGILL on other
# machines, e.g. CI runners restoring a cached .deps.
set(GHOSTTY_ZIG_BUILD_FLAGS -Dcpu=baseline)
if(APPLE)
  list(APPEND GHOSTTY_ZIG_BUILD_FLAGS -Demit-xcframework=false)
endif()
string(REPLACE ";" "|" GHOSTTY_ZIG_BUILD_FLAGS "${GHOSTTY_ZIG_BUILD_FLAGS}")
list(APPEND GHOSTTY_CMAKE_ARGS -DGHOSTTY_ZIG_BUILD_FLAGS=${GHOSTTY_ZIG_BUILD_FLAGS})

ExternalProject_Add(ghostty
  DOWNLOAD_DIR ${DEPS_DOWNLOAD_DIR}/ghostty
  LIST_SEPARATOR |
  CMAKE_ARGS ${GHOSTTY_CMAKE_ARGS}
  ${EXTERNALPROJECT_OPTIONS})
