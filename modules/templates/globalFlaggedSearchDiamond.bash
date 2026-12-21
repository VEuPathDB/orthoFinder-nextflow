#!/usr/bin/env bash

set -euo pipefail

diamond makedb --in $newBestRepsFull --db newdb

# On a quiet incremental run with nothing flagged, reassignmentApplyWorkflow still
# submits this process exactly once with the (empty) flagged fasta itself, rather than
# stalling the whole pipeline waiting for a batch that will never arrive -- diamond
# itself refuses a blank/empty query file, so short-circuit to an empty result here.
if [ -s $flaggedSubset ]; then
  diamond blastp -d newdb.dmnd -q $flaggedSubset -o flaggedHits.tsv \\
    -e $globalSearchEvalue -k 1 -f 6 $diamondOutputFields \\
    --comp-based-stats 0 --no-self-hits --very-sensitive --ignore-warnings
else
  touch flaggedHits.tsv
fi
