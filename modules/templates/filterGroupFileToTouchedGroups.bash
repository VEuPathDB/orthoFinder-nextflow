#!/usr/bin/env bash

set -euo pipefail

awk -F': ' 'NR==FNR{touched[\$1]=1; next} (\$1 in touched)' $touchedGroups $groupFile > touchedGroupFile.txt
