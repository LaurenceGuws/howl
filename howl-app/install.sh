#!/bin/sh
# Install an already-built Howl App for the current Linux desktop user.
set -eu

usage() {
    printf '%s\n' 'Usage: ./install.sh [BUILT_BINARY]' \
        'Default binary: ./zig-out/bin/howl-app (relative to this script)' \
        'Installs ~/.local/bin/howl-app and the XDG user icons and desktop entry.' \
        'Replaces those four files only. Does not build or install dependencies.'
}
case "${1-}" in -h|--help) usage; exit 0 ;; esac
[ "$#" -le 1 ] || { usage >&2; exit 2; }
[ "$(id -u)" -ne 0 ] || { echo 'Run as your desktop user, not root.' >&2; exit 1; }
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
binary=${1:-"$root/zig-out/bin/howl-app"}
data=${XDG_DATA_HOME:-"$HOME/.local/share"}
bin="$HOME/.local/bin"
id=io.github.laurenceguws.howl
icon_large="$data/icons/hicolor/512x512/apps/$id.png"
icon_small="$data/icons/hicolor/32x32/apps/$id.png"
desktop="$data/applications/$id.desktop"

# XDG paths must be absolute; line breaks cannot be represented by this installer.
for path in "$HOME" "$data"; do
    case "$path" in *%*) echo 'Install paths cannot contain desktop field-code marker %.' >&2; exit 1 ;; esac
    case "$path" in /*) ;; *) echo 'HOME and XDG_DATA_HOME must be absolute.' >&2; exit 1 ;; esac
    case "$path" in *'
'*|*"$(printf '\r')"*) echo 'Paths cannot contain line breaks.' >&2; exit 1 ;; esac
done
[ -f "$binary" ] && [ -x "$binary" ] || { echo "Built executable not found: $binary" >&2; exit 1; }
[ -r "$root/assets/$id.desktop.in" ] && [ -r "$root/assets/howl.png" ] &&
    [ -r "$root/assets/howl-32.png" ] ||
    { echo 'Installer assets missing.' >&2; exit 1; }
for path in "$bin/howl-app" "$icon_large" "$icon_small" "$desktop"; do
    [ ! -L "$path" ] && { [ ! -e "$path" ] || [ -f "$path" ]; } ||
        { echo "Refusing non-regular destination: $path" >&2; exit 1; }
done

package_version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)".*/\1/p' "$root/build.zig.zon")
[ -n "$package_version" ] || { echo 'Package version missing.' >&2; exit 1; }
expected="Howl $package_version (Zig Wattle app)"
verify_version() {
    actual=$(timeout 5 "$1" --version 2>&1) ||
        { echo "Version probe failed: $1" >&2; exit 1; }
    [ "$actual" = "$expected" ] ||
        { printf 'Version mismatch: expected %s; got %s\n' "$expected" "$actual" >&2; exit 1; }
}

# Desktop-entry string escaping, followed by Exec's additional argument quoting.
desktop_string() { printf '%s' "$1" | sed 's/\\/\\\\/g'; }
exec_string() {
    printf '%s' "$1" | sed 's/\\/\\\\\\\\/g; s/"/\\\\"/g; s/`/\\\\`/g; s/\$/\\\\$/g; s/%/%%/g'
}
replacement() { printf '%s' "$1" | sed 's/[\\&|]/\\&/g'; }
exec_value=$(replacement "\"$(exec_string "$bin/howl-app")\"")
home_value=$(replacement "$(desktop_string "$HOME")")

mkdir -p "$bin" "$(dirname "$icon_large")" "$(dirname "$icon_small")" "$(dirname "$desktop")"
pending=
trap '[ -z "$pending" ] || rm -f -- "$pending"' 0
trap 'exit 130' INT
trap 'exit 143' HUP TERM
# Replace files by rename so an already-running Howl keeps its executable inode.
publish() {
    pending=$(mktemp "$2.new.XXXXXX")
    install -m "$3" -- "$1" "$pending"
    cmp -s -- "$1" "$pending" || { echo 'Staged copy differs.' >&2; exit 1; }
    if [ "$2" = "$bin/howl-app" ]; then verify_version "$pending"; fi
    mv -f -- "$pending" "$2"
    pending=
    cmp -s -- "$1" "$2" || { echo 'Installed copy differs.' >&2; exit 1; }
}
publish "$binary" "$bin/howl-app" 755
verify_version "$bin/howl-app"
publish "$root/assets/howl.png" "$icon_large" 644
publish "$root/assets/howl-32.png" "$icon_small" 644
pending=$(mktemp "$(dirname "$desktop")/.howl-new.XXXXXX.desktop")
sed -e "s|@EXEC@|$exec_value|g" \
    -e "s|@HOME@|$home_value|g" "$root/assets/$id.desktop.in" > "$pending"
chmod 644 "$pending"
if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$pending"
fi
mv -f -- "$pending" "$desktop"
pending=
printf 'Verified %s\n' "$expected"
printf 'Installed %s\nLauncher: %s\n' "$bin/howl-app" "$desktop"
