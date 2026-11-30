#!/bin/sh
set -e

# Builds a test place and runs the given server script inside it. This is
# the bootstrap the test and benchmark entry points share. The project file
# and place path default to the deferred signal test place.
PROJECT="${2:-test.project.json}"
PLACE="${3:-HighlighterTest.rbxl}"

# If DevPackages aren't installed, install them.
if [ ! -d "DevPackages" ]; then
    wally install
fi
rojo build "$PROJECT" --output "$PLACE"
run-in-roblox --place "$PLACE" --script "$1"
