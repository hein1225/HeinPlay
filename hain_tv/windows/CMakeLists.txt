# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(hain_tv LANGUAGES CXX)

# 允许源文件包含 UTF-8 中文注释：否则 MSVC 在中文代码页(936)下报 C4819，
# 并被 APPLY_STANDARD_SETTINGS 的 /WX 视为错误导致编译失败。
add_compile_options("/utf-8")

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "hain_tv")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd"4100")
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# 🔴 桌面 mpv 壳：官方 libmpv 内核 + 自写 C++ 壳（src/mpv_desktop/）。
#   产物 heinplay_mpv_desktop.dll 由下方安装规则放到可执行文件同级，
#   runner 的 main.cpp 再 GetProcAddress 调它的注册函数。
#
# 🔴🔴 2026-11-14：**必须放在 add_subdirectory("runner") 之后**。
#   壳的 install 规则用 `$<TARGET_FILE_DIR:hein_tv>` 指定落点，
#   而 `hain_tv` 可执行目标是在 runner/CMakeLists.txt 里创建的 ——
#   include 早于它 ⇒ generate 阶段求值该生成器表达式时报
#   「No target "hein_tv"」⇒ 整个构建失败。
#   （runner 通过 LoadLibrary 动态加载壳，不依赖壳目标，故调序安全。）
# === Installation prefix（2026-11-14 前置）===
# 🔴🔴 2026-11-14：**必须早于**下面的 include(src/mpv_desktop)。
#   src/mpv_desktop/CMakeLists.txt 是被 include()（不是 add_subdirectory）
#   引入的，其 install(FILES ... DESTINATION "${CMAKE_INSTALL_PREFIX}") 会在
#   **规则定义处**把 prefix 展开成字面量。若此刻 prefix 还是 CMake 默认值
#   `C:/Program Files/hain_tv`，则 libmpv-2.dll 与 heinplay_mpv_desktop.dll
#   被装到那里，**Release 目录里根本没有它们** ⇒ 分发包缺 mpv 内核与壳 DLL
#   ⇒ 桌面 mpv 后端完全不可用（实测 2026-11-14；同一根因也让 CI 打出的
#   Windows 包缺内核，见 2026-11-01 工作日志）。
#
#   支持文件拷到可执行文件旁边（而不是单独 bundle），这样在 Visual Studio
#   里构建完可直接运行。
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()


include(${CMAKE_CURRENT_SOURCE_DIR}/../src/mpv_desktop/CMakeLists.txt)


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)
