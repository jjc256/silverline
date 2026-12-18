#!/bin/zsh
set -euo pipefail
if [[ $# != 1 ]]; then
    print -u2 'Usage: Tools/calibrate/build.sh /path/to/calibration-binary'
    exit 2
fi
destination=${1:a}
cd ${0:a:h:h:h}
xcrun --sdk macosx swiftc -swift-version 6 -O -o "$destination" \
    FilmCamera/FilmCore/Model.swift Tools/calibrate/Measure.swift
