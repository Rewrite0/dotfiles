#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
./install-packages.sh
./configure-wps.sh
./configure-greetd.sh
./configure-locale.sh
./configure-hibernate.sh
