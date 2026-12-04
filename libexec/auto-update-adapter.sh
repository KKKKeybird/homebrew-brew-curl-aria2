#!/bin/bash
# Executed only after the manager has validated the upstream script.
# Ask the actual upstream implementation for its decision, without updating or
# re-executing an installation. Only fixed, non-secret decision fields leave it.
source "${BASH_SOURCE[0]%/*}/reviewed-auto-update.sh" || exit 1
needed=0
brew() {
  [ "$#" = 2 ] && [ "$1" = update ] && [ "$2" = --auto-update ] && [ "$needed" = 0 ] || exit 1
  needed=1
  update_tap="${HOMEBREW_AUTO_UPDATE_TAP:-}"
  update_skip="${HOMEBREW_AUTO_UPDATE_SKIP_OUTDATED:-}"
  update_core="${HOMEBREW_AUTO_UPDATE_CORE_TAP:-}"
  update_cask="${HOMEBREW_AUTO_UPDATE_CASK_TAP:-}"
}
exec() { :; }
setup-auto-update
auto-update "$@"
printf '%s\0' "${HOMEBREW_AUTO_UPDATE_CHECKED:-}" "$needed" \
  "${update_tap:-}" "${update_skip:-}" "${update_core:-}" "${update_cask:-}"
