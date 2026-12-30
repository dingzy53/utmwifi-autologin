#!/bin/bash
# Build the release archives.
#
# Usage: scripts/package.sh v1.0.0
#   dist/utmwifi-autologin-<version>-linux.tar.gz
#   dist/utmwifi-autologin-<version>-macos.tar.gz
#   dist/utmwifi-autologin-<version>-windows.zip
#   dist/SHA256SUMS.txt
#   build/release-notes.md   (release page text; not uploaded as an asset)
set -euo pipefail

VER="${1:?usage: scripts/package.sh <version, e.g. v1.0.0>}"
# The version appears in both archive paths and commands in the release notes.
if [[ ! $VER =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]]; then
    echo 'Invalid release version (expected a name like v1.0.0)' >&2
    exit 1
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
if [[ -L dist || -L build ]]; then
    echo 'Refusing to package into linked build or dist directories' >&2
    exit 1
fi
mkdir -p dist build
STAGE=$(mktemp -d "$ROOT/build/.release.XXXXXXXX")
trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/dist"

stage() {  # stage <platform> <files...>
    local dir="$STAGE/utmwifi-autologin-$VER-$1"; shift
    mkdir -p "$dir"
    cp "$@" "$dir/"
}
stage linux   utmwifi-login.sh install-linux.sh README.md LICENSE
stage macos   utmwifi-login.sh install-macos.sh README.md LICENSE
stage windows windows/utmwifi-login.ps1 windows/install-windows.ps1 README.md LICENSE
chmod 755 "$STAGE"/*/*.sh

(
    cd "$STAGE"
    for p in linux macos; do
        tar --owner=0 --group=0 -czf "dist/utmwifi-autologin-$VER-$p.tar.gz" "utmwifi-autologin-$VER-$p"
    done
    zip -qr "dist/utmwifi-autologin-$VER-windows.zip" "utmwifi-autologin-$VER-windows"
)
(cd "$STAGE/dist" && sha256sum -- * > SHA256SUMS.txt)

cat > "$STAGE/release-notes.md" <<EOF
## Download

| Platform | File | Runs as |
|---|---|---|
| Linux (systemd ≥ 256) | \`utmwifi-autologin-$VER-linux.tar.gz\` | systemd user service |
| macOS | \`utmwifi-autologin-$VER-macos.tar.gz\` | launchd agent |
| Windows 11 | \`utmwifi-autologin-$VER-windows.zip\` | per-user scheduled task |

Check a download with \`sha256sum -c SHA256SUMS.txt --ignore-missing\`
(macOS: \`shasum -a 256 -c SHA256SUMS.txt --ignore-missing\`).

## Install

**Linux**
\`\`\`bash
tar -xzf utmwifi-autologin-$VER-linux.tar.gz && cd utmwifi-autologin-$VER-linux
./install-linux.sh
\`\`\`

**macOS** (asks for sudo once, to turn off macOS captive-portal detection; see README)
\`\`\`bash
tar -xzf utmwifi-autologin-$VER-macos.tar.gz && cd utmwifi-autologin-$VER-macos
./install-macos.sh
\`\`\`

**Windows 11** (PowerShell, no admin needed)
\`\`\`powershell
Expand-Archive utmwifi-autologin-$VER-windows.zip -DestinationPath .; cd utmwifi-autologin-$VER-windows
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1
\`\`\`

Every package contains the full README (how it works, troubleshooting, uninstalling).
EOF

# Replace only the files we built, after all archive and checksum commands passed.
for file in "$STAGE/dist/"*; do
    if [[ -d dist/${file##*/} ]]; then
        echo "Output is a directory: dist/${file##*/}" >&2
        exit 1
    fi
done
if [[ -d build/release-notes.md ]]; then
    echo 'Output is a directory: build/release-notes.md' >&2
    exit 1
fi
mv -f "$STAGE/dist/"* dist/
mv -f "$STAGE/release-notes.md" build/
ls -l dist/"utmwifi-autologin-$VER-"* dist/SHA256SUMS.txt
