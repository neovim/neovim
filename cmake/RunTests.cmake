set(ENV{NVIM_TEST} "1")
# Test runner should use the runtime from the build, not the system install (if any).
set(ENV{VIMRUNTIME} ${ROOT_DIR}/runtime)
set(TEST_XDG_PREFIX ${BUILD_DIR}/Xtest_xdg)

# Tests run in ${TEST_XDG_PREFIX}, which test/runner.lua prepares.
file(MAKE_DIRECTORY ${TEST_XDG_PREFIX})

if(NVIM_PRG)
  set(ENV{NVIM_PRG} "${NVIM_PRG}")
endif()

if(DEFINED ENV{TEST_FILE})
  set(TEST_PATH "$ENV{TEST_FILE}")
  # Force $TEST_PATH to workdir-relative path ("test/…").
  if(IS_ABSOLUTE ${TEST_PATH})
    file(RELATIVE_PATH TEST_PATH "${ROOT_DIR}" "${TEST_PATH}")
  endif()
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

execute_process(
  COMMAND ${NVIM_PRG} -l ${ROOT_DIR}/test/runner.lua -P${BUILD_DIR} -X${TEST_XDG_PREFIX} -v
    --helper=${TEST_DIR}/${TEST_TYPE}/preload.lua
    --lpath=${BUILD_DIR}/?.lua
    --default-path=test/${TEST_TYPE}
    ${TEST_ARGS}
    ${TEST_PATH}
  WORKING_DIRECTORY ${TEST_XDG_PREFIX}
  RESULT_VARIABLE res
  ${EXTRA_ARGS})

if(res)
  message(FATAL_ERROR "${TEST_TYPE} tests failed with error: ${res}")
endif()
