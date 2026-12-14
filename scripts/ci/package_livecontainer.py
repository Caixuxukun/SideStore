"""Adapt the pinned LC packager to use only the verified local IPA."""
from pathlib import Path

script = Path(".github/build_github.sh").read_text()
changes = {
    "wget https://github.com/LiveContainer/dylibify/releases/download/1.0/dylibify":
        'cp "$GITHUB_WORKSPACE/dylibify-src/dylibify" dylibify',
    "wget https://github.com/LiveContainer/SideStore/releases/download/nightly/SideStore.ipa":
        'cp "$GITHUB_WORKSPACE/SideStore.ipa" SideStore.ipa',
    "brew install ldid": "command -v ldid",
    # The upstream script runs without errexit and references two absent paths.
    "rm -r .zsign_cache": "rm -rf .zsign_cache",
    "find payloadlc/Payload ": "find Payload ",
}
for original, replacement in changes.items():
    if script.count(original) != 1:
        raise SystemExit(f"Review changed LiveContainer packaging step: {original}")
    script = script.replace(original, replacement)
print(script)
