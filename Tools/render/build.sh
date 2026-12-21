#!/bin/zsh
set -euo pipefail
if [[ $# != 1 ]]; then
    print -u2 'Usage: Tools/render/build.sh /path/to/render-binary'
    exit 2
fi
destination=${1:a}
cd ${0:a:h:h:h}
xcrun --sdk macosx swiftc -swift-version 6 -O -o "$destination" \
    FilmCamera/FilmCore/Model.swift FilmCamera/FilmCore/Developer.swift \
    FilmCamera/DNG/SceneDecoder.swift FilmCamera/Video/BayerVideo.swift FilmCamera/LightTable/Library.swift Tools/render/Render.swift
