#!/bin/sh
# Build a drag-to-Applications DMG: make-dmg.sh <PandaDive.app> <out.dmg>. Built-in tools only.
# The Finder layout is best effort: without Automation permission the DMG still works, just unstyled.
set -eu
app=$1
dmg=$2
here=$(cd "$(dirname "$0")" && pwd)
[ -d "$app" ] || { echo "No app at $app" >&2; exit 1; }
[ ! -e "$dmg" ] || { echo "$dmg already exists" >&2; exit 1; }
work=$(mktemp -d)
dev=
detach() {
    for _ in 1 2 3; do
        perl -e 'alarm 30; exec @ARGV' hdiutil detach "$1" -quiet && return 0
        sleep 2
    done
    perl -e 'alarm 30; exec @ARGV' hdiutil detach "$1" -force -quiet
}
cleanup() {
    [ -z "$dev" ] || detach "$dev" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

# Background: 1x + 2x PNG combined into one HiDPI TIFF.
swift "$here/packaging/dmg-background.swift" "$work/bg.png" "$work/bg@2x.png"
mkdir "$work/src" "$work/src/.background"
tiffutil -cathidpicheck "$work/bg.png" "$work/bg@2x.png" -out "$work/src/.background/background.tiff" >/dev/null
ditto --noextattr --norsrc "$app" "$work/src/PandaDive.app"
ln -s /Applications "$work/src/Applications"

hdiutil create -quiet -volname PandaDive -srcfolder "$work/src" -fs HFS+ -format UDRW -ov "$work/rw.dmg"
# Supply a previous PandaDive volume’s .DS_Store to package without opening Finder.
browse=
if [ -n "${PANDADIVE_DMG_LAYOUT:-}" ]; then
    browse=-nobrowse
fi
attached=$(hdiutil attach $browse -readwrite -noverify -noautoopen "$work/rw.dmg")
dev=$(printf '%s\n' "$attached" | awk '/\/Volumes\// { print $1; exit }')
vol=$(printf '%s\n' "$attached" | awk -F '\t' '/\/Volumes\// { print $NF; exit }')
[ -n "$vol" ] || { echo "Could not mount $work/rw.dmg" >&2; exit 1; }
if [ -n "${PANDADIVE_DMG_LAYOUT:-}" ]; then
    cp "$PANDADIVE_DMG_LAYOUT" "$vol/.DS_Store"
else
    # Run the layout as an applet: it has its own Automation (TCC) identity, so it works when this shell
    # (e.g. a CI or agent process) may not send Apple events to Finder. No GUI session: open fails, layout skipped.
    sed -e "s|__VOLUME__|$(basename "$vol")|" -e "s|__MARKER__|$work/layout.ok|" "$here/packaging/dmg-layout.applescript" > "$work/layout.applescript"
    osacompile -o "$work/layout.app" "$work/layout.applescript"
    perl -e 'alarm 90; exec @ARGV' open -W -n "$work/layout.app" || true
    if [ -f "$work/layout.ok" ]; then
        sync
    else
        echo "WARNING: Finder layout failed (Automation permission for Finder?); DMG will open without the arrow layout." >&2
    fi
fi
# Volume icon after the layout: Finder deletes .VolumeIcon.icns while it lays out the window.
icns="$app/Contents/Resources/PandaDive.icns"
if [ -f "$icns" ]; then
    cp "$icns" "$vol/.VolumeIcon.icns"
    SetFile -a C "$vol" || echo "WARNING: could not set the volume icon" >&2
fi
rm -rf "$vol/.fseventsd"
detach "$dev"
dev=

hdiutil convert -quiet "$work/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$dmg"
echo "Built $dmg"
