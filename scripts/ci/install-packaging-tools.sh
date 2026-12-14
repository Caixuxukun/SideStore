#!/usr/bin/env bash
set -euo pipefail

# Some hosted runners still link openssl@1.1 at the prefix used by openssl@3.
prefix="$(brew --prefix)"
link="$prefix/bin/openssl"
if [[ -L "$link" ]]; then
    # brew unlink can report zero removals for links created by the runner image.
    case "$(readlink "$link")" in
        "$prefix/opt/openssl@1.1/bin/openssl"|../opt/openssl@1.1/bin/openssl)
            unlink "$link" ;;
    esac
fi
brew install ldid "$@"
command -v ldid
