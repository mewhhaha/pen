#!/usr/bin/env bash
# The hosted runner also configures third-party feeds. All CI packages
# come from Ubuntu, so an unavailable external repository need not block us.
set -euo pipefail

ubuntu=()
if [[ -f /etc/apt/sources.list.d/ubuntu.sources ]]; then
  ubuntu=(-o Dir::Etc::sourceparts=- -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources)
fi
sudo apt-get "${ubuntu[@]}" update
sudo apt-get "${ubuntu[@]}" install -y --no-install-recommends "$@"
