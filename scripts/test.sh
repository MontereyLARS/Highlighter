#!/bin/sh
set -e

# The suite runs under both signal behaviors. Deferred signals queue the Text
# handler, while immediate signals run it inside the write that fires it,
# which is the only way label population can re-enter itself. The two places
# differ only in Workspace.SignalBehavior.
sh scripts/run-place.sh scripts/run-tests.server.luau test.project.json HighlighterTest.rbxl
sh scripts/run-place.sh scripts/run-tests.server.luau test.immediate.project.json HighlighterTestImmediate.rbxl
