#!/usr/bin/env nextflow
nextflow.enable.dsl=2

include { computeGroupCentroids as computeTouchedGroupCentroids } from './reassignmentCentroid.nf'
include { mergeByGroupId as mergeTouchedCoreBestReps } from './shared.nf'
include { mergeByGroupId as mergeTouchedResidualBestReps } from './shared.nf'
include { splitTouchedBestRepsByType } from './incrementalTouchedGroups.nf'

/**
* Unique old/new group IDs touched by any reassignment, extracted in plain shell
* rather than Nextflow's splitCsv/flatMap/unique/collectFile combinator chain --
* same reasoning as sortMergeFlaggedHits/sortNewDistances elsewhere in this repo:
* a chain built entirely from a file that can have zero data rows (a quiet
* incremental run with nothing reassigned) doesn't reliably propagate a result
* through those combinators, silently stalling every process downstream instead
* of producing the correct empty result.
*/
process extractTouchedGroupsFromReassignments {
  container 'rdemko2332/orthofinder:latest'

  input:
    path reassignments

  output:
    path 'touchedGroups.txt'

  script:
    """
    cat <(cut -f2 $reassignments) <(cut -f3 $reassignments) | sort -u > touchedGroups.txt
    """
}

process extractFlaggedFasta {
  container 'rdemko2332/orthofinder:latest'

  input:
    path flaggedProteins
    path fullProteome

  output:
    path 'flagged.fasta'

  script:
    template 'extractFlaggedFasta.bash'
}

/**
* Every flagged protein, batched, queried against the WHOLE new centroid db
* (core+peripheral+residual). -k 1 is sufficient here (unlike entry 2's own-
* centroid search) -- the single best hit across every group's centroid is
* automatically at least as good as the hit to the protein's own centroid,
* so there's no need to separately guarantee the own-group row survives a
* target-count cutoff.
*/
process globalFlaggedSearchDiamond {
  container 'veupathdb/diamondsimilarity:1.0.0'

  input:
    path flaggedSubset
    path newBestRepsFull
    val globalSearchEvalue
    val diamondOutputFields

  output:
    path 'flaggedHits.tsv'

  script:
    template 'globalFlaggedSearchDiamond.bash'
}

/**
* Same file-level sort/merge as reassignmentDistance.nf's sortNewDistances,
* and for the same reason: splitText()+toSortedList()+flatMap over the many
* globalFlaggedSearchDiamond batches stalls the pipeline for hours with zero
* task submissions once all upstream batches have already completed. Merge
* + sort at the shell level instead.
*/
process sortMergeFlaggedHits {
  container 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: 'copy'

  input:
    // Every globalFlaggedSearchDiamond batch emits an identically-named
    // flaggedHits.tsv, so collect()-ing them all into this one task needs
    // stageAs to give each a unique staged name.
    path batchFiles, stageAs: 'batch_*.tsv'

  output:
    path 'flaggedHits.tsv'

  script:
    template 'sortMergeFlaggedHits.bash'
}

process compareExponentsAndDecideReassignment {
  container 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: 'copy'

  input:
    path flaggedProteins
    path flaggedHits
    val exponentImprovement

  output:
    path 'reassignments.tsv'

  script:
    template 'compareExponentsAndDecideReassignment.bash'
}

process applyReassignments {
  container 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: 'copy'

  input:
    path groupFile
    path reassignments

  output:
    path 'newGroupFile.txt', emit: groupFile
    path 'dissolvedSingletons.tsv', emit: dissolvedSingletons

  script:
    template 'applyReassignments.bash'
}

process splitReassignmentGroupFastas {
  container 'rdemko2332/orthofinder:latest'

  input:
    path groupFile
    path touchedGroups
    path fullProteome

  output:
    path 'touchedGroupFastas/*.fasta', optional: true

  script:
    template 'splitReassignmentGroupFastas.bash'
}

process buildCentroidComparisonReport {
  container 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: 'copy'

  input:
    path oldBestReps
    path newBestReps
    path oldStats
    path newStats
    path centroidsTsv
    path groupsFile

  output:
    path 'centroidComparison.tsv'

  script:
    template 'buildCentroidComparisonReport.bash'
}

workflow reassignmentApplyWorkflow {
  take:
    flaggedProteins       // entry 2 output
    newBestRepsFullFasta  // entry 2 output (core+peripheral NEW + residual unchanged)
    newCoreBestReps       // entry 1 output, group_id\tcentroid_id for every core/peripheral group (no residual)
    centroidsTsv          // entry 1 output (touched core/peripheral groups only)
    oldStats              // entry 2 output
    newStats              // entry 2 output

  main:
    flagged = extractFlaggedFasta(flaggedProteins, file(params.fullProteome))

    // Same collectFile-merge-order concern as reassignmentCentroid.nf/
    // reassignmentDistance.nf: sort actual line content before merging so
    // this stays a stable cache input for compareExponentsAndDecideReassignment.
    // Done via sortMergeFlaggedHits (shell-level sort), not Nextflow's
    // splitText()/toSortedList() dataflow operators -- see that process's
    // comment for why.
    // On a quiet incremental run (no touched group picked up a new member
    // needing a distance check), flaggedProteins.tsv -- and so flagged.fasta
    // -- can be genuinely empty. splitFasta on an empty fasta channel emits
    // zero elements, which means globalFlaggedSearchDiamond is never invoked
    // at all and its own output channel never opens, so collect() downstream
    // of it never fires either -- the whole chain silently stalls with
    // nothing ever reaching applyReassignments, instead of producing the
    // (correct) empty result. Branch in a flatMap instead of relying on
    // ifEmpty with a channel fallback (ifEmpty only accepts a plain value,
    // not another channel): splitFasta called directly on the Path (not a
    // channel) returns a plain list, which flatMap flattens back into the
    // channel either way -- so this always emits at least one item, the
    // (possibly empty) file itself when there was nothing to split.
    flaggedBatches = flagged.flatMap { f -> f.size() > 0 ? f.splitFasta(by: 1000, file: true) : [f] }

    flaggedHits = sortMergeFlaggedHits(
        globalFlaggedSearchDiamond(
            flaggedBatches,
            newBestRepsFullFasta.collect(),
            params.globalSearchEvalue,
            params.distanceDiamondOutputFields)
            .collect())

    reassignments = compareExponentsAndDecideReassignment(
        flaggedProteins, flaggedHits, params.exponentImprovement)

    (newGroupFile, dissolvedSingletons) = applyReassignments(file(params.fullGroupFile), reassignments)

    touchedGroups = extractTouchedGroupsFromReassignments(reassignments)

    touchedFastas = splitReassignmentGroupFastas(newGroupFile, touchedGroups, file(params.fullProteome))

    // Same determinism concern as reassignmentCentroid.nf's batching -- sort
    // by filename before collating so a later -resume doesn't reshuffle
    // batch composition and turn cache hits into misses.
    sortedTouchedFastas = touchedFastas.flatten().toSortedList { a, b -> a.name <=> b.name }.flatMap { it }

    // Same empty-chain concern as flaggedBatches above: on a quiet run with zero
    // touched groups, collate() on a channel that never emitted anything just stays
    // empty too, so computeTouchedGroupCentroids would never run and everything after
    // it would stall. ifEmpty([]) (a plain empty list value, not another channel --
    // see flaggedBatches' own comment for why that distinction matters) forces exactly
    // one invocation with zero fastas staged; computeGroupCentroids.bash's own
    // `for f in OG*.fasta` loop already handles that by simply iterating zero times.
    touchedResults = computeTouchedGroupCentroids(
        sortedTouchedFastas.collate(50).ifEmpty([]),
        file("${projectDir}/bin/approx_centroid.py"),
        params.exactCentroidLimit, params.centroidDiamondArgs)

    // ifEmpty('') before each collectFile: on a quiet run (zero touched groups),
    // the upstream chain here closes having emitted nothing at all rather than one
    // empty list, and collectFile doesn't reliably produce its (empty) output file
    // from zero incoming items -- same class of stall as flaggedBatches/
    // computeTouchedGroupCentroids above, just one level further down the chain.
    touchedCentroidsTsv = touchedResults.tsv
        .splitText()
        .toSortedList()
        .flatMap { it }
        .ifEmpty('')
        .collectFile(name: 'touchedCentroids.tsv', storeDir: params.outputDir)

    // newLine:true would add a bogus blank line for the ifEmpty('') fallback itself
    // (collectFile(newLine:true) appends a newline after *every* item, including an
    // empty-string placeholder) -- confirmed via a live run: that stray blank line
    // survived all the way into finalCoreBestReps.txt as a malformed extra row. Add
    // the newline explicitly per real row instead, so the empty-fallback case stays
    // genuinely empty (0 bytes), not one blank line.
    touchedBestReps = touchedCentroidsTsv
        .splitCsv(sep: '\t')
        .map { row -> "${row[0]}\t${row[3]}\n" }
        .ifEmpty('')
        .collectFile(name: 'touchedBestReps.txt')

    touchedByType = splitTouchedBestRepsByType(touchedBestReps)

    // Groups that didn't gain/lose a member from any reassignment never show
    // up in touchedGroups.txt at all, so splitTouchedBestRepsByType's output
    // can legitimately be empty for one or both types -- mergeByGroupId
    // handles a missing/empty "fresh" file fine (nothing to drop or add).
    //
    // Base is entry 1's core-only newCoreBestReps, not entry 2's merged
    // core+residual newBestRepsFullTxt -- using the merged file here would
    // let every untouched residual row pass through unchanged into a file
    // that's supposed to be a drop-in replacement for the core-only
    // coreBestReps.txt cache.
    finalCoreBestReps = mergeTouchedCoreBestReps(
        newCoreBestReps, touchedGroups, touchedByType.core)
        .collectFile(name: 'finalCoreBestReps.txt', storeDir: params.outputDir)

    finalResidualBestReps = mergeTouchedResidualBestReps(
        file(params.residualBestReps), touchedGroups, touchedByType.residual)
        .collectFile(name: 'finalResidualBestReps.txt', storeDir: params.outputDir)

    finalBestReps = finalCoreBestReps.concat(finalResidualBestReps)
        .collectFile(name: 'finalBestRepsFull.txt', storeDir: params.outputDir)

    oldBestReps = Channel.fromPath(params.coreBestReps)
        .concat(Channel.fromPath(params.residualBestReps))
        .collectFile(name: 'oldBestRepsFull.txt', storeDir: params.outputDir)

    buildCentroidComparisonReport(
        oldBestReps, finalBestReps, oldStats, newStats, centroidsTsv, newGroupFile)

  emit:
    newGroupFile
    dissolvedSingletons
    reassignments
    finalCoreBestReps
    finalResidualBestReps
}
