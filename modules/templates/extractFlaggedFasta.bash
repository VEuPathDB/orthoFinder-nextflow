#!/usr/bin/env bash

set -euo pipefail

cut -f1 $flaggedProteins | sort -u > flaggedIds.txt

samtools faidx $fullProteome

# On a quiet incremental run (no touched group picked up a new member needing
# a distance check), flaggedProteins.tsv -- and so flaggedIds.txt -- can be
# genuinely empty. samtools faidx -r exits non-zero on a region file with zero
# regions, which set -e would otherwise treat as a real failure; an empty
# flagged.fasta is the correct, non-error result here.
if [ -s flaggedIds.txt ]; then
  samtools faidx $fullProteome -r flaggedIds.txt > flagged.fasta
else
  touch flagged.fasta
fi
