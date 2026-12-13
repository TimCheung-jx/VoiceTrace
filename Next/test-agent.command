#!/bin/zsh
set -eu
cd "${0:A:h}/.."
stage=$(mktemp -d /private/tmp/voicetrace-agent-test.XXXXXX)
swiftc -swift-version 5 -parse-as-library -module-cache-path /private/tmp/voicetrace-module-cache Next/Sources/Core/*.swift Next/Sources/App/AgentHTTP.swift Next/Tests/AgentChecks.swift -lsqlite3 -o "$stage/check"
"$stage/check" "$@"
