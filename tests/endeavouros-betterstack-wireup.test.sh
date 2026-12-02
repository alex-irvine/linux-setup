#!/usr/bin/env bash
set -euo pipefail

FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/endeavouros-setup.sh"
CONTENT="$(cat "$FILE")"

[[ "$CONTENT" == *'curl -fsSL https://betterstack.sh -o "$betterstack_installer"'* ]] || {
  echo "FAIL: Better Stack CLI installer download missing"
  exit 1
}

# Without this the installer appends a PATH line to the stowed ~/.zshrc,
# which is a symlink into ~/dotfiles.
[[ "$CONTENT" == *'BETTERSTACK_NO_MODIFY_PATH=1 sh "$betterstack_installer"'* ]] || {
  echo "FAIL: Better Stack installer must run with BETTERSTACK_NO_MODIFY_PATH=1"
  exit 1
}

[[ "$CONTENT" == *'"$HOME/.local/bin/betterstack" whoami --non-interactive'* ]] || {
  echo "FAIL: Better Stack sign-in must be skipped when already signed in"
  exit 1
}

install_line="$(grep -n 'BETTERSTACK_NO_MODIFY_PATH=1 sh' "$FILE" | cut -d: -f1)"
signin_line="$(grep -n 'betterstack" signin' "$FILE" | cut -d: -f1)"
[[ -n "$signin_line" ]] || {
  echo "FAIL: Better Stack sign-in command missing"
  exit 1
}
(( install_line < signin_line )) || {
  echo "FAIL: Better Stack sign-in must run after the CLI is installed"
  exit 1
}

echo "PASS: endeavouros Better Stack CLI wireup present"
