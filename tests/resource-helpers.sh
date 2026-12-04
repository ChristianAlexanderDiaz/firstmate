#!/usr/bin/env bash
# Test fixture isolation from an inherited host-budget lease and its command
# adapters. Source before installing test-owned resource configuration.
# The outer test run still holds its real compute lease; only the fixture
# environment changes. No host configuration or service is changed.
# Execute suites through the real test runner or another enclosing compute lease.
#
# The shared lib sources this for ordinary suites. Standalone resource and Pi
# typecheck suites source it directly. Tests that execute the real runner or
# linter also call fm_test_resource_home with a cleanup-owned temporary directory
# so neither the FM_HOME nor the HOME fallback configuration applies. Other
# suites retain HOME so opt-in live harness tests can still use their installed
# credentials.

fm_test_resource_adapter_dir() {
  local dir=${1%/} adapter
  [ "${dir##*/}" = bin ] && [ -f "$dir/../manifest.json" ] || return 1
  # A manifest alone is not enough: ordinary tool installations may have one.
  # Match the generated command adapter without executing it or reading policy.
  for adapter in "$dir"/*; do
    [ -f "$adapter" ] || continue
    if grep -Eqs '^exec .*fm_resource[.]py.* tool --name [^ ]+ --executable ' "$adapter"; then
      return 0
    fi
  done
  return 1
}

fm_test_clear_resource_environment() {
  local name entry remaining=${PATH-} cleaned='' separator='' more
  # Clear the stage-entry marker and worker cap too: retaining either can hide
  # an executing-mode assertion or cap --jobs before its refusal is tested.
  for name in "${!FM_RESOURCE_@}"; do
    [ -z "$name" ] || unset "$name"
  done
  # `prepare` puts adapters in bin beside its task-owned manifest. They retain
  # the host config in their argv even after the lease environment is cleared.
  # Preserve every other PATH entry, including empty entries and their order.
  while :; do
    case "$remaining" in
      *:*) entry=${remaining%%:*}; remaining=${remaining#*:}; more=1 ;;
      *) entry=$remaining; more=0 ;;
    esac
    if ! fm_test_resource_adapter_dir "$entry"; then
      cleaned=$cleaned$separator$entry
      separator=:
    fi
    [ "$more" -eq 1 ] || break
  done
  export PATH=$cleaned
}

fm_test_resource_home() {  # <test-owned temporary directory>
  mkdir -p "$1" || return
  export HOME="$1"
  # Clear FM_HOME instead of pointing it here. Code under test resolves its
  # active home as ${FM_HOME:-<checkout>}, as in CI, and an unset FM_HOME
  # also skips the home host-budget fallback.
  unset FM_HOME
}

fm_test_clear_resource_environment
