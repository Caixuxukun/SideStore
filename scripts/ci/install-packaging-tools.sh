#!/usr/bin/env bash
set -euo pipefail

# Some hosted runners still link openssl@1.1 at the prefix used by openssl@3.
prefix="$(brew --prefix)"
if [[ -L "$prefix/bin/openssl" && "$prefix/bin/openssl" -ef "$prefix/opt/openssl@1.1/bin/openssl" ]]; then
    brew unlink openssl@1.1
fi
brew install ldid "$@"
command -v ldid
