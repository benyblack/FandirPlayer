cmake_minimum_required(VERSION 3.22)
project(FandirCore C)
if(NOT ANDROID OR NOT ANDROID_ABI STREQUAL "arm64-v8a")
    message(FATAL_ERROR "Build with the Android NDK for arm64-v8a")
endif()
set(core "${CMAKE_CURRENT_LIST_DIR}/../Sources/CFandir")
set(ff "${CMAKE_CURRENT_LIST_DIR}/../.build/vendor/android")
add_library(fandir SHARED "${core}/Reader.c" "${core}/Fields.c")
# Also guard direct CMake builds that reuse an existing FFmpeg installation.
find_program(HOST_PYTHON NAMES python3 REQUIRED NO_CMAKE_FIND_ROOT_PATH)
add_custom_target(check_ffmpeg_license
    COMMAND "${HOST_PYTHON}" "${CMAKE_CURRENT_LIST_DIR}/../Scripts/check_ffmpeg_license.py" "${ff}"
    VERBATIM)
add_dependencies(fandir check_ffmpeg_license)
target_compile_features(fandir PRIVATE c_std_17)
target_compile_options(fandir PRIVATE -Wall -Wextra -Werror)
target_include_directories(fandir PUBLIC "${core}/include" PRIVATE "${ff}/include")
target_link_options(fandir PRIVATE "-Wl,--exclude-libs,ALL" "-Wl,-z,max-page-size=16384")
target_link_libraries(fandir PRIVATE "${ff}/lib/libavfilter.a" "${ff}/lib/libavformat.a" "${ff}/lib/libavcodec.a"
    "${ff}/lib/libswresample.a" "${ff}/lib/libavutil.a" z m atomic android mediandk)
add_executable(reader-test ../Tests/reader.c)
target_compile_options(reader-test PRIVATE -UNDEBUG)
target_link_libraries(reader-test PRIVATE fandir)
