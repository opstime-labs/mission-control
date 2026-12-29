# Safeguards .trivyignore.yaml by failing the build if libsensor_hal.so contains any
# vulnerable cJSON function whose CVE is currently ignored (MCO-81).
#
# Why this exists (mental model):
#   Ignoring a CVE in .trivyignore.yaml is only a promise on paper ("we're safe because
#   we don't use this function"). If a future change accidentally calls that function or
#   links it in, Trivy would stay silent because the CVE is still in .trivyignore.yaml.
#   This script turns that promise into a hard build check:
#     - cJSON_Compare   -> CVE-2026-67216
#     - cJSONUtils_*    -> CVE-2026-29036, CVE-2026-67215, CVE-2026-67217, CVE-2026-87933
#
# Runs after every link, before anything is stripped: CI, container image, firmware, and local builds.

# ------------------------------------------------------------------------------
# 1. Dump the unstripped symbol table from the built library
# ------------------------------------------------------------------------------
execute_process(COMMAND ${NM} ${LIB} OUTPUT_VARIABLE symbols RESULT_VARIABLE rc)

# ------------------------------------------------------------------------------
# 2. Sanity-check that nm actually worked
#    Confirms a known-used function (cJSON_PrintPreallocated) is present so the
#    check cannot silently pass on an empty or already-stripped library.
# ------------------------------------------------------------------------------
if(NOT rc EQUAL 0 OR NOT symbols MATCHES "cJSON_PrintPreallocated")
  message(FATAL_ERROR "check-symbols: cannot read the cJSON symbols of ${LIB}")
endif()

# ------------------------------------------------------------------------------
# 3. Fail the build if any ignored/vulnerable cJSON function slipped in
# ------------------------------------------------------------------------------
if(symbols MATCHES "(cJSON_Compare|cJSONUtils_[A-Za-z]+)")
  message(FATAL_ERROR "check-symbols: ${CMAKE_MATCH_1} is in ${LIB}. Its CVE is accepted in "
                      ".trivyignore.yaml only because we do not ship that function.")
endif()