#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
clang -std=gnu17 -O2 -Wall -Wextra -Werror -fobjc-arc -mmacosx-version-min=15.0 -DSM_OFFLINE_TESTS -DSM_OFFLINE_MAIN -framework CoreAudio -framework Foundation -framework AudioToolbox steady/AudioBridge.m -o qa/offline
qa/offline
clang -std=gnu17 -O1 -Wall -Wextra -Werror -Wno-unused-parameter -fobjc-arc -mmacosx-version-min=15.0 -framework Foundation qa/MockLifecycle.m -o qa/lifecycle
qa/lifecycle
clang -std=gnu17 -Wall -Wextra -Werror -O2 -fobjc-arc -mmacosx-version-min=15.0 -c steady/AudioBridge.m -o qa/bridge.o
swiftc -swift-version 6 -warnings-as-errors -parse-as-library -import-objc-header steady/AudioBridge.h steady/Policy.swift qa/PolicyCheck.swift qa/bridge.o -framework CoreAudio -framework Foundation -framework AudioToolbox -o qa/policyTest
qa/policyTest
python3 qa/CheckCancellation.py
