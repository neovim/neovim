if(DEFINED TEST_PARALLEL_GROUP)
  if(DEFINED ENV{TEST_FILE})
    message(FATAL_ERROR "$TEST_FILE should not be used with parallel tests")
  endif()
  set(ENV{TEST_PARALLEL_GROUP} ${TEST_PARALLEL_GROUP})
  set(TEST_SUFFIX "_${TEST_PARALLEL_GROUP}")
  string(REGEX REPLACE "[^A-Za-z0-9_]" "_" TEST_SUFFIX ${TEST_SUFFIX})
else()
  set(TEST_SUFFIX "")
endif()

set(ENV{NVIM_TEST} "1")
# Test runner should use the runtime from the build, not the system install (if any).
set(ENV{VIMRUNTIME} ${ROOT_DIR}/runtime)
set(TEST_XDG_PREFIX ${BUILD_DIR}/Xtest_xdg${TEST_SUFFIX})

# Tests run in ${TEST_XDG_PREFIX}, which test/runner.lua prepares.
file(MAKE_DIRECTORY ${TEST_XDG_PREFIX})

if(NVIM_PRG)
  set(ENV{NVIM_PRG} "${NVIM_PRG}")
endif()

if(DEFINED ENV{TEST_FILE})
  set(TEST_PATH "$ENV{TEST_FILE}")
elseif(DEFINED TEST_PARALLEL_GROUP)
  set(TEST_PATH "${TEST_DIR}/${TEST_TYPE}/${TEST_PARALLEL_GROUP}")
else()
  set(TEST_PATH "${TEST_DIR}/${TEST_TYPE}")
endif()

if(NOT DEFINED TEST_SUMMARY_FILE)
  set(TEST_SUMMARY_FILE "-")
endif()

# Force $TEST_PATH to workdir-relative path ("test/…").
if(IS_ABSOLUTE ${TEST_PATH})
  file(RELATIVE_PATH TEST_PATH "${ROOT_DIR}" "${TEST_PATH}")
endif()

separate_arguments(TEST_ARGS NATIVE_COMMAND $ENV{TEST_ARGS})

if(DEFINED ENV{TEST_TAG} AND NOT "$ENV{TEST_TAG}" STREQUAL "")
  list(APPEND TEST_ARGS --tags $ENV{TEST_TAG})
endif()

if(DEFINED ENV{TEST_FILTER} AND NOT "$ENV{TEST_FILTER}" STREQUAL "")
  list(APPEND TEST_ARGS --filter $ENV{TEST_FILTER})
endif()

if(DEFINED ENV{TEST_FILTER_OUT} AND NOT "$ENV{TEST_FILTER_OUT}" STREQUAL "")
  list(APPEND TEST_ARGS --filter-out $ENV{TEST_FILTER_OUT})
endif()

if(NOT DEFINED ENV{TEST_TIMEOUT} OR "$ENV{TEST_TIMEOUT}" STREQUAL "")
  set(ENV{TEST_TIMEOUT} 1200)
endif()

execute_process(
  COMMAND ${NVIM_PRG} -l ${ROOT_DIR}/test/runner.lua -P${BUILD_DIR} -X${TEST_XDG_PREFIX} -v
    --summary-file=${TEST_SUMMARY_FILE}
    --helper=${TEST_DIR}/${TEST_TYPE}/preload.lua
    --lpath=${BUILD_DIR}/?.lua
    ${TEST_ARGS}
    ${TEST_PATH}
  TIMEOUT $ENV{TEST_TIMEOUT}
  WORKING_DIRECTORY ${TEST_XDG_PREFIX}
  RESULT_VARIABLE res
  ${EXTRA_ARGS})

if(res)
  message(FATAL_ERROR "${TEST_TYPE} tests failed with error: ${res}")
endif()
