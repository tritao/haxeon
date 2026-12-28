# Copies of files in the SDK's directory, each made by a command of its own whose output is the copy: a build copies what
# changed or is missing, and has nothing to do otherwise.
#
#   haxeon_stage(<list> <directory> <file>...)             copies each file into <directory>
#   haxeon_stage_library(<list> <directory> <target> <name>)   copies the static library <target> builds, as the platform
#                                                          names a library <name>
#
# Both append the copies to <list>, for a target to depend on. A copy is as new as the moment it was made, whatever the time of
# the file it was made from, so it is never older than that.

function(haxeon_stage_command from depends to)
  get_filename_component(_directory "${to}" DIRECTORY)
  file(RELATIVE_PATH _shown "${HAXEON_SDK_DIR}" "${to}")
  add_custom_command(OUTPUT "${to}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${_directory}"
    COMMAND "${CMAKE_COMMAND}" -E copy "${from}" "${to}"
    COMMAND "${CMAKE_COMMAND}" -E touch "${to}"
    DEPENDS ${depends}
    COMMENT "Staging the SDK's ${_shown}"
    VERBATIM)
endfunction()

function(haxeon_stage list directory)
  foreach(_file IN LISTS ARGN)
    get_filename_component(_name "${_file}" NAME)
    haxeon_stage_command("${_file}" "${_file}" "${directory}/${_name}")
    list(APPEND ${list} "${directory}/${_name}")
  endforeach()
  set(${list} "${${list}}" PARENT_SCOPE)
endfunction()

function(haxeon_stage_library list directory target name)
  set(_library "${directory}/${CMAKE_STATIC_LIBRARY_PREFIX}${name}${CMAKE_STATIC_LIBRARY_SUFFIX}")
  # The file too: an imported target is no dependency that a build could find out of date.
  haxeon_stage_command("$<TARGET_FILE:${target}>" "${target};$<TARGET_FILE:${target}>" "${_library}")
  set(${list} ${${list}} "${_library}" PARENT_SCOPE)
endfunction()
