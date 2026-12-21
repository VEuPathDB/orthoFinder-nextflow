#!/usr/bin/env nextflow
nextflow.enable.dsl=2

include { calculateGroupStats as calculatePeripheralStatsForTouched;
          makeEmptyFile as makeEmptyFileForPeripheralStats;
          makeEmptyFile as makeEmptyFileForIntraGroupBlast;
          makeEmptyFile as makeEmptyFileForIntraResidualGroupBlast;
          mergeByGroupId as mergePeripheralStatsByGroupId;
          mergeByGroupId as mergeIntraGroupBlastByGroupId;
          mergeByGroupId as mergeResidualStatsByGroupId;
          mergeByGroupId as mergeIntraResidualGroupBlastByGroupId;
        } from './shared.nf'
include { makeCoreBestRepresentativesFasta; createIntraGroupBlastFile
        } from './peripheral.nf'
include { makeResidualBestRepresentativesFasta;
          calculateResidualGroupStats as calculateResidualStatsForTouched;
          createIntraResidualGroupBlastFile as createIntraResidualGroupBlastFileForTouched;
        } from './postResidual.nf'


/**
 * A group is "touched" -- and needs its best representative recomputed --
 * if it lost a member (filterStableGroups, upstream in incrementalAssignEntry)
 * or gained one (newAssignments). Untouched groups keep their cached best
 * representative unchanged.
 *
 * updatedStableGroups (this run's comprehensive, current group-membership
 * file) is passed so identifyTouchedGroups.bash can filter droppedMemberGroups
 * against it before unioning with gainedGroups -- a dropped-member group is
 * only genuinely "touched" if it still appears there under its own ID; one
 * that dissolved entirely (dropped below 2 members) has no fresh best rep to
 * compute and must never land in touchedGroups.txt (confirmed via a live
 * run: 634 of 959 droppedMemberGroups.txt entries were dissolved,
 * zero-footprint groups that would otherwise get a dangling group-ID-rename
 * entry downstream in ApiCommonWorkflow).
 */
process identifyTouchedGroups {
  // Published so ApiCommonWorkflow's late group-ID rename pass (after this whole
  // nextflow run completes) can compute which groups' IDs need their subVersion bumped.
  publishDir "$params.outputDir", mode: "copy"

  input:
    path droppedMemberGroups
    path newAssignments
    path updatedStableGroups

  output:
    path 'touchedGroups.txt'

  script:
    template 'identifyTouchedGroups.bash'
}


/**
 * Write one small fasta per touched group containing just its current
 * members, pulled from either this run's changed/new proteomes or the
 * previous run's cached full proteome (for members that didn't change).
 */
process splitTouchedGroupFastas {
  container = 'rdemko2332/orthofinder:latest'

  // Published so reassignmentCentroidEntry/reassignmentDistanceEntry can be pointed at
  // this directory directly on the incremental path -- it already mixes OG and OGR
  // touched groups together, which is exactly the shape those entries need.
  publishDir "$params.outputDir", mode: "copy"

  input:
    path groupFile
    path touchedGroups
    path currentProteome
    path previousFullProteome

  output:
    path 'touchedGroupFastas/*.fasta'

  script:
    template 'splitTouchedGroupFastas.bash'
}


/**
 * Self-diamond touched groups' (small) member sets to get fresh intra-group
 * pairwise similarity -- far cheaper than recomputing this for every group,
 * since only touched groups need it. Runs a batch of groups (one diamond
 * makedb+blastp per group, looped) in a single task rather than submitting
 * one cluster job per group -- with thousands of touched groups on an
 * incremental run, one-task-per-group badly oversubscribes the scheduler
 * relative to how many nodes are actually available.
 */
process selfDiamondGroup {
  container 'veupathdb/diamondsimilarity:1.0.0'

  input:
    path groupFastas
    val outputList

  output:
    path '*.sim'

  script:
    template 'selfDiamondGroup.bash'
}


/**
 * Pick a best representative per touched group from the fresh self-diamond
 * results, falling back to the sole member for any touched group that ended
 * up a singleton (no pairwise data at all).
 */
process findBestRepresentativesForTouchedGroups {
  container = 'rdemko2332/orthofinder:latest'

  input:
    path simFiles
    path touchedGroups
    path groupFile

  output:
    path 'touchedBestReps.txt', emit: bestReps
    path 'missingTouchedGroups.txt', emit: missingGroups

  script:
    template 'findBestRepresentativesForTouchedGroups.bash'
}


/**
 * Merge freshly-recomputed touched-group representatives into the previous
 * run's cached best-representative mapping, split back into core/residual.
 *
 * touchedGroups (the full touched-groups list, not just touchedBestReps'
 * own content) is passed so a touched group that lost every member this run
 * (filterStableGroups.pl drops a group entirely once it has zero stable
 * members left) gets its stale cached row dropped with nothing put back,
 * rather than sailing through the merge unchanged just because it was never
 * successfully recomputed into touchedBestReps.txt. Confirmed via a live
 * run's QA: mergedResidualBestReps.txt had 3025 entries against only 2391
 * actual OGR groups in updatedStableGroups.txt before this fix.
 *
 * Both outputs are published, mapping-format ("groupId\tseqId") equivalents
 * of the persistent cache's coreBestReps.txt/residualBestReps.txt -- nothing
 * else in this run produces that shape (coreBestReps.fasta/bestReps.fasta
 * are derived fastas, not the mappings themselves). Like residual_stats.txt/
 * intraResidualGroupBlastFile.tsv, mergedResidualBestReps.txt only covers
 * touched *pre-existing* residual groups, not the brand-new ones from this
 * run's leftover clustering (those only exist in postResidualEntryResults/
 * residualBestReps.txt) -- combining the two is the persistent-cache-update
 * step's job, same as the existing concatenateIncrementalResidualStats/
 * concatenateIncrementalIntraResidualGroupBlastFile pattern.
 */
process mergeBestReps {
  publishDir "$params.outputDir/", mode: "copy", pattern: "merged{Core,Residual}BestReps.txt"

  input:
    path cachedCoreBestReps
    path cachedResidualBestReps
    path touchedBestReps
    path touchedGroups

  output:
    path 'mergedCoreBestReps.txt', emit: core
    path 'mergedResidualBestReps.txt', emit: residual

  script:
    template 'mergeBestReps.bash'
}


/**
 * Split the touched groups' freshly-computed best-representative rows by
 * group type -- core/peripheral (OG) stats/blast-value computation must never
 * see residual (OGR) rows and vice versa, since each type has its own
 * separate cached file and its own separate DB loader.
 */
process splitTouchedBestRepsByType {
  input:
    path touchedBestReps

  output:
    path 'touchedCoreBestReps.txt', emit: core
    path 'touchedResidualBestReps.txt', emit: residual

  script:
    template 'splitTouchedBestRepsByType.bash'
}


/**
 * Recompute best representatives and group stats/intra-group blast values
 * for every group that gained or lost a member in incrementalAssignEntry --
 * independent of residual clustering (never reads anything the leftover
 * OrthoFinder run produces), so this can run in parallel with residualEntry
 * rather than waiting on it.
 */
workflow incrementalTouchedGroupsWorkflow {
  take:
    updatedStableGroups        // incrementalAssignEntry output
    droppedMemberGroups        // incrementalAssignEntry output
    groupAssignments           // incrementalAssignEntry output (newAssignments.txt)
    changedOrNewProteomesFasta // incrementalAssignEntry output
    fullProteome                // incrementalAssignEntry output (merged previous+current proteome)
    previousFullProteome       // same cached param incrementalAssignEntry took, unmodified by it
    cachedCoreBestReps         // cached best representative per core+peripheral group
    cachedResidualBestReps     // cached best representative per residual group
    cachedCoreStats            // cached core-only group stats, carried through unchanged (see below)
    cachedPeripheralStats      // cached core+peripheral group stats
    cachedIntraGroupBlastFile  // cached intra-group (core+peripheral) blast values
    cachedResidualStats        // cached residual group stats
    cachedIntraResidualGroupBlastFile // cached intra-residual-group blast values

  main:
    // Recompute best representatives only for groups whose membership actually
    // changed (lost or gained a member); every other group keeps its cached
    // representative unchanged -- avoids recomputing intra-group similarity
    // for the whole core+peripheral+residual group set every run.
    touchedGroups = identifyTouchedGroups(droppedMemberGroups, groupAssignments, updatedStableGroups)

    touchedGroupFastas = splitTouchedGroupFastas(updatedStableGroups,
                                                 touchedGroups,
                                                 changedOrNewProteomesFasta,
                                                 previousFullProteome)

    touchedGroupSimsList = selfDiamondGroup(touchedGroupFastas.flatten().collate(100), params.orthoFinderDiamondOutputFields).flatten()
    touchedGroupSims = touchedGroupSimsList.collect()

    touchedBestRepsResults = findBestRepresentativesForTouchedGroups(touchedGroupSims,
                                                                     touchedGroups,
                                                                     updatedStableGroups)

    mergedBestReps = mergeBestReps(cachedCoreBestReps, cachedResidualBestReps, touchedBestRepsResults.bestReps, touchedGroups)

    makeCoreBestRepresentativesFasta(mergedBestReps.core, fullProteome)
    makeResidualBestRepresentativesFasta(mergedBestReps.residual, fullProteome)

    // A touched group can be core/peripheral (OG) or residual (OGR) -- core
    // and residual stats/blast-value files are separate caches with separate
    // DB loaders, so every "touched-only recompute" below must be scoped to
    // the right type or it either contaminates the wrong file or silently
    // never updates the right one.
    touchedRepsByType = splitTouchedBestRepsByType(touchedBestRepsResults.bestReps)

    // Group stats and intra-group blast values, recomputed for touched groups
    // only (using the same fresh self-diamond data just computed above for
    // best-rep selection) and merged with the cached values for every other
    // group -- same "touched-only recompute, merge with cache" pattern as
    // best-rep selection, so this never requires recomputing similarity for
    // the whole core+peripheral group set.
    touchedPeripheralStats = calculatePeripheralStatsForTouched(touchedRepsByType.core,
                                                                 touchedGroupSims,
                                                                 updatedStableGroups,
                                                                 makeEmptyFileForPeripheralStats(),
                                                                 touchedBestRepsResults.missingGroups,
                                                                 true)

    mergedPeripheralStats = mergePeripheralStatsByGroupId(cachedPeripheralStats, touchedGroups, touchedPeripheralStats)
    mergedPeripheralStats.collectFile(name: 'peripheral_stats.txt', storeDir: params.outputDir + '/groupStats')

    // core_stats.txt is core-organism-only (proteinSubset=C), and core organisms
    // can never appear in outdated.txt on this path -- that's the precondition
    // for the incremental path running at all (checkOrthoFinderRebuildMode only
    // allows it when core is unchanged). filterStableGroups.pl's member-dropping
    // is driven entirely by outdated.txt, so no group's core membership can ever
    // change here, and every OG-prefixed group has >=1 core member by
    // construction (it originated from the core-only OrthoFinder run) -- so it
    // always has a cached core_stats.txt row that never needs adding or
    // removing either. The cached file is therefore already correct for every
    // group, touched or not; just carry it through unchanged rather than
    // recomputing something that's provably invariant on this path.
    cachedCoreStats.collectFile(name: 'core_stats.txt', storeDir: params.outputDir + '/groupStats')

    touchedIntraGroupBlastFile = createIntraGroupBlastFile(touchedGroupSims, makeEmptyFileForIntraGroupBlast(), touchedRepsByType.core)
    mergedIntraGroupBlastFile = mergeIntraGroupBlastByGroupId(cachedIntraGroupBlastFile, touchedGroups, touchedIntraGroupBlastFile)
    mergedIntraGroupBlastFile.collectFile(name: 'intraGroupBlastFile.tsv', storeDir: params.outputDir)

    // Same "touched-only recompute, merge with cache" treatment for the
    // residual side -- covers pre-existing residual groups that gained a
    // member this run (brand-new residual groups formed from the leftover
    // unassigned (X) sequences get their own stats from the chained
    // postResidualEntry run downstream, and are combined with this file's
    // output downstream in the ApiCommonWorkflow XML).
    touchedResidualStats = calculateResidualStatsForTouched(touchedRepsByType.residual,
                                                             touchedGroupSims,
                                                             updatedStableGroups,
                                                             touchedBestRepsResults.missingGroups)
    mergedResidualStats = mergeResidualStatsByGroupId(cachedResidualStats, touchedGroups, touchedResidualStats)
    mergedResidualStats.collectFile(name: 'mergedResidualStats.txt', storeDir: params.outputDir)

    touchedIntraResidualGroupBlastFile = createIntraResidualGroupBlastFileForTouched(touchedGroupSims,
                                                                                     makeEmptyFileForIntraResidualGroupBlast(),
                                                                                     touchedRepsByType.residual)
    mergedIntraResidualGroupBlastFile = mergeIntraResidualGroupBlastByGroupId(cachedIntraResidualGroupBlastFile, touchedGroups, touchedIntraResidualGroupBlastFile)
    mergedIntraResidualGroupBlastFile.collectFile(name: 'mergedIntraResidualGroupBlastFile.tsv', storeDir: params.outputDir)

  emit:
    touchedGroups
    touchedGroupFastas
    mergedCoreBestReps = mergedBestReps.core
    mergedResidualBestReps = mergedBestReps.residual
    mergedPeripheralStats
    mergedIntraGroupBlastFile
    mergedResidualStats
    mergedIntraResidualGroupBlastFile
}
