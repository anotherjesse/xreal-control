#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

app="$HOME/Applications/XREAL Control.app"
cli="$HOME/.local/bin/xreal"

# A different XREAL project may already provide a command named xreal.
can_install_cli() {
  [[ ! -L "$cli" ]] || return 1
  [[ ! -e "$cli" ]] || codesign -dv "$cli" 2>&1 | grep -Fx 'Identifier=local.xreal.control.cli' >/dev/null
}
can_install_app() {
  [[ ! -L "$app" ]] || return 1
  [[ ! -e "$app" ]] || [[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null)" == local.xreal.control ]]
}

if ! can_install_cli; then
  echo "Another file already exists at $cli. Use Scripts/package.sh and run dist/xreal directly." >&2
  exit 1
fi
if ! can_install_app; then
  echo "Another app already exists at $app. Use Scripts/package.sh to build without installing." >&2
  exit 1
fi
if pgrep -x XrealControl >/dev/null; then
  echo "Quit XREAL Control before installing the new version." >&2
  exit 1
fi

Scripts/package.sh
mkdir -p "$HOME/Applications" "$HOME/.local/bin"
ditto "dist/XREAL Control.app" "$app"
install -m 755 dist/xreal "$cli"
codesign --verify --strict "$app"
codesign --verify --strict "$cli"
echo "Installed $app and $cli"
if [[ ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
  echo 'Add this line to your shell profile to use xreal by name.'
  echo 'export PATH="$HOME/.local/bin:$PATH"'
fi
