#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc -DXGHOSTTY -DJMS_SMOKE \
    Sources/Features/XGhostty/{SessionSearch,JumpServer,JumpServerOAuth,JumpServerKeychain,JumpServerSession,WorkspaceStore,LayoutStore,SFTPReadyWatcher}.swift \
    Tests/Features/XGhostty/{JumpServerSmoke,JumpOAuthFixture}.swift -o "$work/test"
"$work/test"
