# Fails the build if libsensor_hal.so contains a third-party function that has an accepted CVE (MCO-81).
#   cJSON_Compare   CVE-2026-67216
#   cJSONUtils_*    CVE-2026-29036, CVE-2026-67215, CVE-2026-67217, CVE-2026-87933
# Runs after every link, before anything is stripped: CI, container image, firmware and local builds.
execute_process(COMMAND ${NM} ${LIB} OUTPUT_VARIABLE symbols RESULT_VARIABLE rc)
# Prove the symbol table is readable first: a stripped library would pass without being checked.
if(NOT rc EQUAL 0 OR NOT symbols MATCHES "cJSON_PrintPreallocated")
  message(FATAL_ERROR "check-symbols: cannot read the cJSON symbols of ${LIB}")
endif()
if(symbols MATCHES "(cJSON_Compare|cJSONUtils_[A-Za-z]+)")
  message(FATAL_ERROR "check-symbols: ${CMAKE_MATCH_1} is in ${LIB}. Its CVE is accepted in "
                      ".trivyignore.yaml only because we do not ship that function.")
endif()
