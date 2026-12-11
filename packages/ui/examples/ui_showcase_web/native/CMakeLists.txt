# The showcase's own native code on the web: the diagnostics its page reads when the program fails
# (../ui_showcase/bindings/nativekit-ui-showcase.hxi). Built into the app's web host with every other native package.
cmake_minimum_required(VERSION 3.24)
project(nkui_showcase_web LANGUAGES CXX)

add_library(nkui_showcase_web STATIC showcase_host.cpp)
target_link_libraries(nkui_showcase_web PRIVATE NativeKit::nativekit)
