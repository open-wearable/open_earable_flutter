cmake_minimum_required(VERSION 3.14)
project(open_earable_flutter LANGUAGES CXX)

add_library(open_earable_faros_native SHARED faros_com.cpp)
target_compile_features(open_earable_faros_native PRIVATE cxx_std_17)
target_compile_definitions(open_earable_faros_native PRIVATE WIN32_LEAN_AND_MEAN NOMINMAX)

# Flutter bundles the DLL beside the runner for Windows builds.
if(NOT CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  set(open_earable_flutter_bundled_libraries
    "$<TARGET_FILE:open_earable_faros_native>"
    PARENT_SCOPE)
endif()

option(FAROS_NATIVE_TESTS "Build hardware-independent Win32 regression tests" OFF)
if(FAROS_NATIVE_TESTS)
  enable_testing()
  add_executable(faros_native_test faros_com_test.cpp)
  target_compile_features(faros_native_test PRIVATE cxx_std_17)
  target_link_libraries(faros_native_test PRIVATE open_earable_faros_native)
  add_test(NAME faros_native_test COMMAND faros_native_test)
  set_tests_properties(faros_native_test PROPERTIES TIMEOUT 20)
endif()
