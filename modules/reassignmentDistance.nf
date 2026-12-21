#!/usr/bin/env nextflow
nextflow.enable.dsl=2

include { calculateCentroidDistanceStats as calculateOldCentroidDistanceStats } from './shared.nf'
include { calculateCentroidDistanceStats as calculateNewCentroidDistanceStats } from './shared.nf'

/**
* Combine entry 1's output (new core/peripheral centroids, already merged
* with untouched groups) with the unchanged residual centroids into one
* global group->rep map and one group-ID-headered fasta covering every
* group (core+peripheral+residual).
*/
process mergeCoreAndResidualCentroids {
  container 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: 'copy'

  input:
    path newCoreBestReps
    path residualBestReps
    path fullProteome

  output:
    path 'newBestRepsFull.txt', emit: txt
    path 'newBestRepsFull.fasta', emit: fasta

  script:
    template 'mergeCoreAndResidualCentroids.bash'
}

process makeSeqToGroupMap {
  container 'rdemko2332/orthofinder:latest'

  input:
    path groupFile

  output:
    path 'seqToGroup.tsv'

  script:
    template 'makeSeqToGroupMap.bash'
}

/**
* For a batch of groups (core+peripheral+residual mixed), build a small
* per-batch diamond db from just that batch's centroids and blastp that
* batch's pooled member fastas against it -- one diamond call per batch
* rather than one per group.
*/
process distanceToOwnCentroidDiamond {
  container 'rdemko2332/orthofinder:latest'

  input:
    path fastas
    path newBestRepsFull
    val distanceEvalue
    val diamondOutputFields

  output:
    path 'batchHits.tsv'

  script:
    template 'distanceToOwnCentroidDiamond.bash'
}

process filterDistanceToOwnCentroidHits {
  container 'rdemko2332/orthofinder:latest'

  input:
    path batchHits
    path seqToGroup
    path newBestRepsFullTxt

  output:
    path 'batchDistances.tsv'

  script:
    template 'filterDistanceToOwnCentroidHits.bash'
}

/**
* Merge+sort the batchDistances.tsv files (one row per protein -- millions of
* rows at production scale) at the file level via the shell `sort`, not
* through Nextflow's dataflow channels. splitText()+toSortedList()+flatMap,
* as used for the much smaller per-group merges elsewhere in this repo,
* routes one dataflow message per line; at this row count that stalls the
* pipeline for hours with no error (confirmed on a cluster run of the source
* experiment stuck for 5+ hours with zero task submissions after all
* upstream batches had already completed).
*/
process sortNewDistances {
  container 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: 'copy'

  input:
    // Every filterDistanceToOwnCentroidHits batch emits an identically-named
    // batchDistances.tsv, so collect()-ing all of them into this one task
    // needs stageAs to give each a unique staged name -- otherwise Nextflow
    // aborts with an input file name collision. The staged names don't
    // matter to sortMergeDistances.bash, which just sorts whatever it's given.
    path batchFiles, stageAs: 'batch_*.tsv'

  output:
    path 'newDistances.tsv'

  script:
    template 'sortMergeDistances.bash'
}

/**
* Protein IDs eligible to move at all: every peripheral-origin sequence,
* whether it currently sits in a core/peripheral group (peripherals.fasta)
* or already landed in a residual group (residuals.fasta). Core-origin
* reference-organism sequences are never in either file and are therefore
* never eligible, regardless of which group they're currently in.
*/
process extractMovableProteinIds {
  container 'rdemko2332/orthofinder:latest'

  input:
    path peripheralFasta
    path residualFasta

  output:
    path 'movableProteins.txt'

  script:
    template 'extractMovableProteinIds.bash'
}

process flagProteinsByDistance {
  container 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: 'copy'

  input:
    path newBestRepsFullTxt
    path groupsFile
    path blastFile
    val threshold
    path movableProteins

  output:
    path 'flaggedProteins.tsv'

  script:
    template 'flagProteinsByDistance.bash'
}

/**
* Restrict a group file down to just the touched groups. On the incremental path,
* reassignmentDistanceWorkflow only ever diamond-searches touched-group members for
* distance to their own centroid -- without this, flagProteinsByDistance would see every
* *untouched* group's members as having zero rows in newDistances.tsv (never searched
* this run) and incorrectly flag every one of them as no_hit, which both defeats the
* point of scoping the diamond search to touched groups and explodes the set of
* proteins the next stage has to globally search.
*/
process filterGroupFileToTouchedGroups {
  container 'rdemko2332/orthofinder:latest'

  input:
    path groupFile
    path touchedGroups

  output:
    path 'touchedGroupFile.txt'

  script:
    template 'filterGroupFileToTouchedGroups.bash'
}

workflow reassignmentDistanceWorkflow {
  take:
    newCoreBestReps       // entry 1 output: group_id\tcentroid_id, all core/peripheral groups
    coreGroupFastas       // channel of core+peripheral per-group fasta paths
    residualGroupFastas   // channel of residual per-group fasta paths
    flagGroupsFile         // group file passed to flagProteinsByDistance -- full group
                           // file on the full-rebuild path, touched-groups-only subset
                           // on the incremental path (see filterGroupFileToTouchedGroups
                           // above). Every other consumer of the group file in this
                           // workflow still reads params.fullGroupFile directly -- a
                           // diamond hit can land on any group's centroid, touched or
                           // not, so those need the true full group universe regardless.

  main:
    distanceBatchSize = params.distanceBatchSize as Integer

    merged = mergeCoreAndResidualCentroids(
        newCoreBestReps, file(params.residualBestReps), file(params.fullProteome))

    seqToGroup = makeSeqToGroupMap(file(params.fullGroupFile))

    allGroupFastas = coreGroupFastas.mix(residualGroupFastas)

    batchHits = distanceToOwnCentroidDiamond(
        allGroupFastas.collate(distanceBatchSize),
        merged.fasta.collect(),
        params.distanceEvalue,
        params.distanceDiamondOutputFields)

    batchDistances = filterDistanceToOwnCentroidHits(
        batchHits, seqToGroup.collect(), merged.txt.collect())

    // Determinism concern is the same as reassignmentCentroid.nf's, but at
    // production row counts (one row per protein, not one per group) the
    // line-level splitText()/toSortedList() merge that works there stalls
    // the pipeline for hours -- see sortNewDistances above. Sort at the
    // file level instead.
    newDistances = sortNewDistances(batchDistances.collect())

    // Old distance-to-(then-current)-centroid data already exists -- it's
    // exactly what intraGroupBlastFile.tsv/intraResidualGroupBlastFile.tsv
    // are, by construction (filterSimilaritiesByBestRepresentative.pl only
    // ever keeps rows whose subject is the group's mapped rep). No new
    // diamond work needed for the "old" side.
    oldDistances = Channel.fromPath(params.intraGroupBlastFile)
        .concat(Channel.fromPath(params.intraResidualGroupBlastFile))
        .collectFile(name: 'oldDistances.tsv', storeDir: params.outputDir)

    oldStats = calculateOldCentroidDistanceStats(oldDistances, file(params.fullGroupFile))
        .collectFile(name: 'oldDistanceStats.txt', storeDir: params.outputDir)

    newStats = calculateNewCentroidDistanceStats(newDistances, file(params.fullGroupFile))
        .collectFile(name: 'newDistanceStats.txt', storeDir: params.outputDir)

    movableProteins = extractMovableProteinIds(
        file(params.peripheralFasta), file(params.residualFasta))

    flagged = flagProteinsByDistance(
        merged.txt, flagGroupsFile, newDistances, params.distanceThreshold, movableProteins)

  emit:
    newBestRepsFullTxt = merged.txt
    newBestRepsFullFasta = merged.fasta
    seqToGroup
    newDistances
    oldStats
    newStats
    flagged
}
