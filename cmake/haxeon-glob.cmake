# haxeon_glob(OUT [RECURSE] [RELATIVE <directory>] <pattern>...): file(GLOB), or file(GLOB_RECURSE), whose result stays current:
# CMake configures again when a file is added, removed or renamed.
#
# It makes the directories searched inputs of the configuration, as such a change is a change of its directory. With
# file(GLOB CONFIGURE_DEPENDS) each build would start CMake to list the files again before it could tell that nothing changed,
# and the haxeon command of a checkout runs a build every time.
function(haxeon_glob out)
  cmake_parse_arguments(PARSE_ARGV 1 arg "RECURSE" "RELATIVE" "")
  set(mode GLOB)
  if(arg_RECURSE)
    set(mode GLOB_RECURSE)
  endif()
  set(relative)
  if(arg_RELATIVE)
    set(relative RELATIVE "${arg_RELATIVE}")
  endif()
  file(${mode} files LIST_DIRECTORIES false ${relative} ${arg_UNPARSED_ARGUMENTS})

  set(directories)
  foreach(pattern IN LISTS arg_UNPARSED_ARGUMENTS)
    get_filename_component(directory "${pattern}" DIRECTORY)
    if(arg_RECURSE)
      file(GLOB_RECURSE entries LIST_DIRECTORIES true "${directory}/*")
      list(APPEND directories ${entries})
    endif()
    # A wildcard in the directory (packages/*/haxeon.toml) searches each one it matches, and is itself searched for.
    while(directory MATCHES "[*?[]")
      file(GLOB entries LIST_DIRECTORIES true "${directory}")
      list(APPEND directories ${entries})
      get_filename_component(directory "${directory}" DIRECTORY)
    endwhile()
    list(APPEND directories "${directory}")
  endforeach()
  list(REMOVE_DUPLICATES directories)
  foreach(directory IN LISTS directories)
    if(IS_DIRECTORY "${directory}")
      set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${directory}")
    endif()
  endforeach()
  set(${out} "${files}" PARENT_SCOPE)
endfunction()
