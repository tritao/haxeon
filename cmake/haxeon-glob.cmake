# haxeon_glob(OUT [RECURSE] [RELATIVE <directory>] <pattern>...): file(GLOB), or file(GLOB_RECURSE), whose result stays current:
# CMake configures again when a file is added, removed or renamed.
#
# It makes the directories searched inputs of the configuration, as such a change is a change of its directory. With
# file(GLOB CONFIGURE_DEPENDS) each build would start CMake to list the files again before it could tell that nothing changed,
# and the haxeon command of a checkout runs a build every time.
#
# The part of a pattern that names a directory there is means that directory, whatever characters its name has: a checkout in
# `src [work]` finds its files, where file(GLOB) would read the brackets as a pattern and find none.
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

  set(patterns)
  set(directories)
  foreach(pattern IN LISTS arg_UNPARSED_ARGUMENTS)
    # The longest leading directory that exists, and the rest of the pattern below it.
    get_filename_component(rest "${pattern}" NAME)
    get_filename_component(directory "${pattern}" DIRECTORY)
    while(NOT IS_DIRECTORY "${directory}")
      get_filename_component(name "${directory}" NAME)
      get_filename_component(parent "${directory}" DIRECTORY)
      if(parent STREQUAL directory)
        break()
      endif()
      set(rest "${name}/${rest}")
      set(directory "${parent}")
    endwhile()
    list(APPEND directories "${directory}")
    # Each special character becomes a class of one character, which matches only itself.
    string(REGEX REPLACE "([][*?])" "[\\1]" searched "${directory}")
    string(REGEX REPLACE "/$" "" searched "${searched}")
    list(APPEND patterns "${searched}/${rest}")
    # A wildcard in the rest's directories (packages/*/haxeon.toml) searches each one it matches, at every level.
    while(rest MATCHES "^([^/]+)/(.+)$")
      set(rest "${CMAKE_MATCH_2}")
      string(APPEND searched "/${CMAKE_MATCH_1}")
      file(GLOB entries LIST_DIRECTORIES true "${searched}")
      list(APPEND directories ${entries})
    endwhile()
    if(arg_RECURSE)
      file(GLOB_RECURSE entries LIST_DIRECTORIES true "${searched}/*")
      list(APPEND directories ${entries})
    endif()
  endforeach()
  file(${mode} files LIST_DIRECTORIES false ${relative} ${patterns})

  list(REMOVE_DUPLICATES directories)
  foreach(directory IN LISTS directories)
    if(IS_DIRECTORY "${directory}")
      set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${directory}")
    endif()
  endforeach()
  set(${out} "${files}" PARENT_SCOPE)
endfunction()
