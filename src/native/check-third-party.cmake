# Stops the build if the third-party source is not exactly what third_party/dependencies.cdx.json lists (MCO-86).
# That file holds the approved SHA-256 of each file and goes into the release SBOM. The audit stage checks it too
# (ci/scripts/lib/native_deps.py). This is the same check in the build that compiles the code, so it also covers
# the container image, the firmware and local builds.
# Hashes are compared, never generated: a hash made from the files on disk would match a changed file as well.

# ------------------------------------------------------------------------------
# 1. Load the approved dependency manifest (CycloneDX JSON)
# ------------------------------------------------------------------------------
set(root "${CMAKE_CURRENT_SOURCE_DIR}/third_party")
set(manifest "${root}/dependencies.cdx.json")
file(READ "${manifest}" json)
set(listed "${manifest}")

# ------------------------------------------------------------------------------
# 2. Verify every approved component file exists and matches its SHA-256 hash
# ------------------------------------------------------------------------------
string(JSON components LENGTH "${json}" components)
if(components GREATER 0)
  math(EXPR last_component "${components} - 1")
  foreach(c RANGE ${last_component})
    # Pass 1: find the component's subfolder name inside third_party/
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

    # Pass 2: verify each file listed under mission-control:sha256:<filename>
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
                              "  approved ${approved}\n"
                              "  actual   ${actual}")
        endif()
        list(APPEND listed "${file}")
      endif()
    endforeach()
  endforeach()
endif()

# ------------------------------------------------------------------------------
# 3. Fail if any unlisted/unapproved file is present in third_party/
#    CONFIGURE_DEPENDS makes plain rebuilds detect newly added files.
# ------------------------------------------------------------------------------
file(GLOB_RECURSE present CONFIGURE_DEPENDS "${root}/*")
foreach(file IN LISTS present)
  if(NOT file IN_LIST listed)
    message(FATAL_ERROR "check-third-party: ${file} is not in ${manifest}")
  endif()
endforeach()

# Ensure CMake re-runs this check on rebuilds whenever an approved file changes
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${listed})