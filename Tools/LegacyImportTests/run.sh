#!/bin/zsh
# Runs the app's import of PictureTrack 1.0.1 data over a folder of old databases (see main.swift).
#   ./run.sh <fixtures folder> [fixture name ...]
set -e
HERE=${0:A:h}; APP="${HERE:h:h}/Image Progress Tracker"; B=$HERE/.build; mkdir -p $B/tmp
xcrun swiftc -swift-version 5 -O "$APP/Utility/CollectionArchiveFormat.swift" "$APP/Utility/RealmFileReader.swift" "$APP/Utility/LegacyImport.swift" \
  "$APP/Models/TrackerGroup.swift" "$APP/Models/TrackerItem.swift" $HERE/main.swift -o $B/tests
code=0; $B/tests "$1" $B/tmp ${@:2} 2>/dev/null || code=$?
rm -rf $B/tmp; exit $code
