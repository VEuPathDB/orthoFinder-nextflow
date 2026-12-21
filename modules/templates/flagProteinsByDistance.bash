#!/usr/bin/env bash

set -euo pipefail

flagProteinsByDistance.pl --bestRepFile $newBestRepsFullTxt \\
                           --groupsFile $groupsFile \\
                           --blastFile $blastFile \\
                           --threshold $threshold \\
                           --movableProteins $movableProteins \\
                           --outputFile flaggedProteins.tsv
