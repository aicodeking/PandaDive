-- Finder layout for the DMG window. make-dmg.sh substitutes __VOLUME__ and __MARKER__ and runs it as an applet.
-- Icon positions must match the arrow in dmg-background.swift.
tell application "Finder"
    tell disk "__VOLUME__"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set sidebar width of container window to 0
        set bounds of container window to {200, 120, 800, 520}
        set opts to icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 128
        set text size of opts to 13
        set background picture of opts to file ".background:background.tiff"
        set position of item "PandaDive.app" of container window to {150, 190}
        set position of item "Applications" of container window to {450, 190}
        update without registering applications
        delay 2
        close
    end tell
end tell
do shell script "touch " & quoted form of "__MARKER__"
