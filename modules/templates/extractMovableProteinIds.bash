#!/usr/bin/env bash

set -euo pipefail

cat $peripheralFasta $residualFasta | grep '^>' | sed 's/^>//' | awk '{print \$1}' | sort -u > movableProteins.txt
