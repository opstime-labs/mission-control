# Stops the build if the third-party source is not exactly what third_party/dependencies.cdx.json lists (MCO-86).
# That file holds the approved SHA-256 of each file and goes into the release SBOM. The audit stage checks it too
# (ci/scripts/lib/native_deps.py). This is the same check in the build that compiles the code, so it also covers
# the container image, the firmware and local builds.
# Hashes are compared, never generated: a hash made from the files on disk would match a changed file as well.
set(root "${CMAKE_CURRENT_SOURCE_DIR}/third_party")
set(manifest "${root}/dependencies.cdx.json")
file(READ "${manifest}" json)
set(listed "${manifest}")

string(JSON components LENGTH "${json}" components)
if(components GREATER 0)
  math(EXPR last_component "${components} - 1")
  foreach(c RANGE ${last_component})
    # Pass 1: the folder. Pass 2: the files in it.
    string(JSON properties LENGTH "${json}" components ${c} properties)
    math(EXPR last_property "${properties} - 1")
    set(folder "")
    foreach(p RANGE ${last_property})
      string(JSON name GET "${json}" components ${c} properties ${p} name)
      if(name STREQUAL "mission-control:source")
        string(JSON source GET "${json}" components ${c} properties ${p} value)
        get_filename_component(folder "${source}" NAME)
      endif()
    endforeach()
    foreach(p RANGE ${last_property})
      string(JSON name GET "${json}" components ${c} properties ${p} name)
      if(name MATCHES "^mission-control:sha256:(.+)$")
        set(file "${root}/${folder}/${CMAKE_MATCH_1}")
        string(JSON approved GET "${json}" components ${c} properties ${p} value)
        if(NOT EXISTS "${file}")
          message(FATAL_ERROR "check-third-party: ${file} is approved but missing")
        endif()
        file(SHA256 "${file}" actual)
        if(NOT actual STREQUAL approved)
          message(FATAL_ERROR "check-third-party: ${file} is not the approved file\n"
                              "  approved ${approved}\n  actual   ${actual}")
        endif()
        list(APPEND listed "${file}")
      endif()
    endforeach()
  endforeach()
endif()

# CONFIGURE_DEPENDS: a plain rebuild looks for new files too, and the property below makes it check changed ones.
file(GLOB_RECURSE present CONFIGURE_DEPENDS "${root}/*")
foreach(file IN LISTS present)
  if(NOT file IN_LIST listed)
    message(FATAL_ERROR "check-third-party: ${file} is not in ${manifest}")
  endif()
endforeach()
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${listed})
