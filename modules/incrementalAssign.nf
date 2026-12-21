#!/usr/bin/env nextflow
nextflow.enable.dsl=2

include { uncompressFastas as uncompressChangedFastas;
          combineProteomes;
        } from './shared.nf'
include { makeResidualAndPeripheralFastas as splitAssignedAndResidual;
          createCompressedResidualFastaDir;
        } from './peripheral.nf'


/**
 * Filter the previous run's core+residual group files down to "stable"
 * membership: drop any member sequence belonging to a changed/removed
 * organism, using the persisted protein-to-organism map (not sequence-ID
 * parsing, since not every proteome source encodes organism in its IDs).
 *
 * @param fullGroupFile: previous run's core+peripheral groups (cached)
 * @param residualGroupFile: previous run's residual groups (cached)
 * @param proteinToOrganism: persisted protein-id -> organism-abbrev map (cached)
 * @param outdatedOrganisms: organisms to drop
 * @return stableGroups combined, filtered core+residual groups file
 * @return droppedMemberGroups groups that lost >=1 member (need a new best rep)
 */
process filterStableGroups {
  container = 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: "copy"

  input:
    path fullGroupFile
    path residualGroupFile
    path proteinToOrganism
    path outdatedOrganisms

  output:
    path 'stableGroups.txt', emit: stableGroups
    path 'droppedMemberGroups.txt', emit: droppedMemberGroups

  script:
    template 'filterStableGroups.bash'
}


/**
 * Drop an outdated organism's stale entries from the cached previous-run
 * proteome before it gets combined with this run's current proteomes.
 *
 * combineProteomes is a plain concatenation with no dedup -- without this
 * step, a reprocessed organism's old sequence IDs would sit alongside its
 * current ones in fullProteome.fasta/ortho<buildVersion>db.dmnd forever,
 * and a future incremental run's diamond best-hit search could return one
 * of those stale, no-longer-valid IDs as its answer.
 */
process filterPreviousProteomeByOutdatedOrganisms {
  container = 'rdemko2332/orthofinder:latest'

  input:
    path previousFullProteome
    path proteinToOrganism
    path outdatedOrganisms

  output:
    path 'filteredPreviousProteome.fasta'

  script:
    template 'filterProteomeByOutdatedOrganisms.bash'
}


/**
 * Diamond-search changed/removed/new-organism sequences against the cached,
 * pre-built full-proteome diamond database from the previous run -- no
 * database rebuild needed, since that cached .dmnd already indexes every
 * sequence in every stable group.
 */
process incrementalDiamond {
  container 'veupathdb/diamondsimilarity:1.0.0'

  input:
    path fasta
    path database
    val outputList

  output:
    path '*.out', emit: similarities
    path fasta, emit: fasta

  script:
    template 'incrementalDiamondSimilarity.bash'
}


/**
 * Assign each sequence to whichever stable group (core or residual) its best
 * Diamond hit belongs to. A sequence whose best hit landed on a sequence that
 * was filtered out (outdated organism) is treated as no-hit, same as a
 * sequence with no hit at all.
 */
process assignToStableGroups {
  container = 'rdemko2332/orthofinder:latest'

  input:
    path diamondInput
    path fasta
    path stableGroups

  output:
    path 'groups.txt', emit: groups
    path fasta, emit: fasta

  script:
    template 'assignToStableGroups.bash'
}


/**
 * Merge newly-assigned sequences into the filtered stable groups file.
 */
process mergeAssignedIntoStableGroups {
  container = 'rdemko2332/orthofinder:latest'

  publishDir "$params.outputDir", mode: "copy"

  input:
    path stableGroups
    path assignments

  output:
    path 'updatedStableGroups.txt'

  script:
    template 'mergeAssignedIntoStableGroups.bash'
}


/**
 * Diff this run's changed/new/removed peripheral organisms against the
 * previous run's stable core+residual groups and assign every reprocessed
 * sequence to whichever existing group it best matches. Sequences with no
 * match to anything stable (the true leftovers) are packaged into
 * residualFastas.tar.gz -- the exact same shape peripheralWorkflow produces
 * -- so the existing, unmodified residualEntry can cluster them, instead of
 * this workflow calling residualWorkflow itself.
 *
 * Downstream of this entry: residualEntry (reused, pointed at this run's
 * residualFastas.tar.gz instead of peripheralEntry's) and
 * incrementalTouchedGroupsEntry (independent of residual clustering --
 * only needs this entry's own outputs).
 */
workflow incrementalAssignWorkflow {
  take:
    changedOrNewProteomeDir  // tarball of changed/removed/new-organism proteomes, one fasta per organism
    previousFullProteome     // cached combined core+peripheral+residual proteome fasta from the previous run

  main:
    // Organism identity for everything reprocessed this run -- extends the
    // persisted map so the next incremental run can filter by organism too.
    uncompressed = uncompressChangedFastas(changedOrNewProteomeDir)

    stable = filterStableGroups(params.fullGroupFile,
                                params.residualGroupFile,
                                params.proteinToOrganism,
                                params.outdatedOrganisms)

    similarities = incrementalDiamond(uncompressed.proteomes.flatten(),
                                      params.stableGroupsDatabase,
                                      params.orthoFinderDiamondOutputFields)

    assignResults = assignToStableGroups(similarities.similarities,
                                         similarities.fasta,
                                         stable.stableGroups.collect())

    // Per organism, split into "matched an existing stable group" vs "still
    // unassigned" (X) -- reusing the exact same core-vs-residual split logic
    // peripheralWorkflow already uses.
    split = splitAssignedAndResidual(assignResults.groups, assignResults.fasta)

    unassignedFasta = split.residualFasta.collectFile(name: 'unassigned.fasta', storeDir: params.outputDir)

    // Peripheral-cache counterpart of unassigned.fasta above: sequences that
    // *did* match an existing stable group this run. Not read by any loader
    // (same as the full-rebuild path's own peripherals.fasta), but published
    // so the persistent-cache-update step has a fresh copy to offer, same as
    // residuals.fasta.
    assignedFasta = split.peripheralFasta.collectFile(name: 'peripherals.fasta', storeDir: params.outputDir)

    groupAssignments = assignResults.groups.collectFile(name: 'newAssignments.txt', storeDir: params.outputDir)

    updatedStableGroups = mergeAssignedIntoStableGroups(stable.stableGroups, groupAssignments)

    proteinToOrganism = uncompressed.proteinToOrganism.collectFile(name: 'proteinToOrganism.tsv', storeDir: params.outputDir)

    // Strip a reprocessed organism's stale entries out of the cached
    // proteome first, so combining it with this run's current proteomes
    // replaces that organism's content instead of accumulating both.
    filteredPreviousProteome = filterPreviousProteomeByOutdatedOrganisms(previousFullProteome,
                                                                         params.proteinToOrganism,
                                                                         params.outdatedOrganisms)

    fullProteome = combineProteomes(filteredPreviousProteome, uncompressed.combinedProteomesFasta)

    // incrementalTouchedGroupsEntry needs this run's changed/new-organism
    // proteome on disk to rebuild touched-group fastas -- nothing else
    // publishes it (uncompressFastas itself has no publishDir).
    changedOrNewProteomesFasta = uncompressed.combinedProteomesFasta.collectFile(
        name: 'changedOrNewProteomes.fasta', storeDir: params.outputDir)

    // Only the true leftovers (X) need OrthoFinder clustering -- package them
    // exactly like peripheralWorkflow packages its own leftovers, so the
    // existing, unmodified residualEntry can run on just this small set
    // instead of the full accumulated residual pool.
    residualTarball = createCompressedResidualFastaDir(unassignedFasta, uncompressed.proteomeDir.collect())

  emit:
    updatedStableGroups
    droppedMemberGroups = stable.droppedMemberGroups
    groupAssignments
    changedOrNewProteomesFasta
    fullProteome
    residualFastaDir = residualTarball.fastaDir
    proteinToOrganism
    assignedFasta
    unassignedFasta
}
