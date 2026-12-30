#!/usr/bin/env bash
# Overlay playportdev's Increased Memory Limit change on the pinned LC SideSign.
set -euo pipefail
cd "$(dirname "$0")/../../Dependencies/SideSign"
base=6b68651697f99791ef85404b7aea1891a26a285d
memory=9d89dac1d391c934e5c69be1fadbb090d9a7f944
if [[ ! -e .git ]]; then
    echo 'Initialize the SideSign submodule before building.' >&2
    exit 1
fi
if ! git cat-file -e "$memory^" 2>/dev/null; then
    git fetch --no-tags --depth=2 https://github.com/playportdev/SideSign.git "$memory"
fi
if [[ $(git rev-parse "$memory^") != "$base" ]]; then
    echo 'Unexpected parent for the memory capability commit.' >&2
    exit 1
fi

patch=$(mktemp)
trap 'rm -f "$patch"' EXIT
git diff --no-ext-diff --no-textconv --binary "$base" "$memory" -- \
    Sources/DeveloperPortal/AppIDs.swift Sources/DeveloperPortal/DeveloperPortalAPI.swift \
    Sources/Models/Feature.swift Tests/SideSignTests/CapabilityTests.swift > "$patch"
if git apply --reverse --check "$patch" 2>/dev/null; then
    echo "SideSign already includes playportdev $memory"
else
    git apply --check "$patch"
    git apply "$patch"
    echo "Applied playportdev $memory to SideSign $(git rev-parse HEAD)"
fi
