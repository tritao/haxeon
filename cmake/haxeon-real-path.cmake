# Prints the real path of -DP=<path>: junctions and symbolic links followed, forward slashes. Used by
# build/native/NativeCache to name shared CMake trees the same way from every route to a directory.
# With -DPATHS=<path>;<path>;... instead, prints the real path of each, in order, separated by `|`.
if(DEFINED PATHS)
  set(reals "")
  foreach(path IN LISTS PATHS)
    file(REAL_PATH "${path}" real)
    list(APPEND reals "${real}")
  endforeach()
  list(JOIN reals "|" real)
else()
  file(REAL_PATH "${P}" real)
endif()
execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${real}")
