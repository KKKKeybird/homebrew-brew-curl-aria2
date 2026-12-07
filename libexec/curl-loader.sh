  # BEGIN brew-curl-aria2 selection v2
  local aria2_shim="${HOMEBREW_BREW_CURL_ARIA2_SHIM:-}"
  if [[ -z "${HOMEBREW_FORCE_BREWED_CURL:-}" && "${aria2_shim}" == /* &&
        "${HOMEBREW_CURL_PATH:-}" == "${aria2_shim}" && -x "${aria2_shim}" &&
        -r "${aria2_shim%/*}/curl-selection.sh" ]]
  then
    source "${aria2_shim%/*}/curl-selection.sh"
  fi
  # END brew-curl-aria2 selection v2
