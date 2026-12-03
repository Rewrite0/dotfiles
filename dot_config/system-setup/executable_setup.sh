#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
./install-packages.sh
./configure-wps.sh
./configure-lightdm.sh
