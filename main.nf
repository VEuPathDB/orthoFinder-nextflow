#!/usr/bin/env nextflow
nextflow.enable.dsl=2

//---------------------------------------------------------------
// Including Workflows
//---------------------------------------------------------------

include { coreWorkflow; } from './modules/core.nf'
include { peripheralWorkflow } from './modules/peripheral.nf'
include { residualWorkflow;} from './modules/residual.nf'
include { postResidualWorkflow;} from './modules/postResidual.nf'
include { postProcessingWorkflow;} from './modules/postProcessing.nf'
include { incrementalAssignWorkflow;} from './modules/incrementalAssign.nf'
include { incrementalTouchedGroupsWorkflow;} from './modules/incrementalTouchedGroups.nf'
include { reassignmentCentroidWorkflow;} from './modules/reassignmentCentroid.nf'
include { reassignmentDistanceWorkflow; filterGroupFileToTouchedGroups;} from './modules/reassignmentDistance.nf'
include { reassignmentApplyWorkflow;} from './modules/reassignmentApply.nf'

//---------------------------------------------------------------
// core
//---------------------------------------------------------------

workflow coreEntry {

    if(params.proteomes) {
        inputFile = Channel.fromPath( params.proteomes )
    }
    else {
        throw new Exception("Missing params.proteomes")
    }

    if(!params.diamondSimilarityCache) {
        throw new Exception("Missing params.diamondSimilarityCache")
    }

    coreWorkflow(inputFile, "core")

}

//---------------------------------------------------------------
// peripheral
//---------------------------------------------------------------

workflow peripheralEntry {
  if(params.peripheralProteomes) {
    inputFile = Channel.fromPath(params.peripheralProteomes)
  }
  else {
    throw new Exception("Missing params.peripheralProteome")
  }

  peripheralWorkflow(inputFile)
   
}

//---------------------------------------------------------------
// residual
//---------------------------------------------------------------

workflow residualEntry {
  residualWorkflow(params.residualFastaDir)
}

//---------------------------------------------------------------
// postResidual
//---------------------------------------------------------------

workflow postResidualEntry {
  postResidualWorkflow(Channel.fromPath(params.groupsFile))
}

//---------------------------------------------------------------
// postProcessing
//---------------------------------------------------------------

workflow postProcessingEntry {
  postProcessingWorkflow(Channel.fromPath(params.coreBestRepsFasta))
}

//---------------------------------------------------------------
// incrementalAssign (core unchanged: diff this run's changed/removed/new
// peripheral organisms against the previous run's stable core/residual
// groups and assign every reprocessed sequence to whichever existing group
// it best matches. True leftovers are packaged into residualFastas.tar.gz,
// the same shape peripheralEntry produces, so the existing, unmodified
// residualEntry can be pointed at it to cluster them -- no separate
// "incremental residual" entry needed.
//
// Downstream of this entry: residualEntry (reused) and
// incrementalTouchedGroupsEntry (independent of residual clustering --
// see that entry's comment below).
//---------------------------------------------------------------

workflow incrementalAssignEntry {
  if(params.changedOrNewProteomes) {
    inputFile = Channel.fromPath(params.changedOrNewProteomes)
  }
  else {
    throw new Exception("Missing params.changedOrNewProteomes")
  }

  if(!params.previousFullProteome) {
    throw new Exception("Missing params.previousFullProteome")
  }

  incrementalAssignWorkflow(inputFile, Channel.fromPath(params.previousFullProteome))
}

//---------------------------------------------------------------
// incrementalTouchedGroups (recompute best representatives and group
// stats/intra-group blast values for every core/peripheral/residual group
// that gained or lost a member in incrementalAssignEntry. Never reads
// anything residualEntry's leftover-clustering run produces, so this can
// run in parallel with it rather than waiting on it.)
//---------------------------------------------------------------

workflow incrementalTouchedGroupsEntry {
  if(!params.updatedStableGroups) {
    throw new Exception("Missing params.updatedStableGroups")
  }
  if(!params.droppedMemberGroups) {
    throw new Exception("Missing params.droppedMemberGroups")
  }
  if(!params.groupAssignments) {
    throw new Exception("Missing params.groupAssignments")
  }
  if(!params.changedOrNewProteomesFasta) {
    throw new Exception("Missing params.changedOrNewProteomesFasta")
  }
  if(!params.fullProteome) {
    throw new Exception("Missing params.fullProteome")
  }
  if(!params.previousFullProteome) {
    throw new Exception("Missing params.previousFullProteome")
  }
  if(!params.cachedCoreBestReps) {
    throw new Exception("Missing params.cachedCoreBestReps")
  }
  if(!params.cachedResidualBestReps) {
    throw new Exception("Missing params.cachedResidualBestReps")
  }
  if(!params.cachedCoreStats) {
    throw new Exception("Missing params.cachedCoreStats")
  }
  if(!params.cachedPeripheralStats) {
    throw new Exception("Missing params.cachedPeripheralStats")
  }
  if(!params.cachedIntraGroupBlastFile) {
    throw new Exception("Missing params.cachedIntraGroupBlastFile")
  }
  if(!params.cachedResidualStats) {
    throw new Exception("Missing params.cachedResidualStats")
  }
  if(!params.cachedIntraResidualGroupBlastFile) {
    throw new Exception("Missing params.cachedIntraResidualGroupBlastFile")
  }

  incrementalTouchedGroupsWorkflow(Channel.fromPath(params.updatedStableGroups),
                      Channel.fromPath(params.droppedMemberGroups),
                      Channel.fromPath(params.groupAssignments),
                      Channel.fromPath(params.changedOrNewProteomesFasta),
                      Channel.fromPath(params.fullProteome),
                      Channel.fromPath(params.previousFullProteome),
                      Channel.fromPath(params.cachedCoreBestReps),
                      Channel.fromPath(params.cachedResidualBestReps),
                      Channel.fromPath(params.cachedCoreStats),
                      Channel.fromPath(params.cachedPeripheralStats),
                      Channel.fromPath(params.cachedIntraGroupBlastFile),
                      Channel.fromPath(params.cachedResidualStats),
                      Channel.fromPath(params.cachedIntraResidualGroupBlastFile))
}

//---------------------------------------------------------------
// reassignmentCentroid (recompute a real medoid-based representative, via
// approx_centroid.py, for every core/peripheral group with more than 2
// members -- replacing the production heuristic's summed-e-value-exponent
// pick for just those groups. Residual groups are untouched here; their
// representative only changes later, if reassignmentApplyEntry moves a
// member into one of them.
//
// Needs only peripheralEntry's own outputs, so this can run immediately
// after it -- independent of (and parallelizable with) residualEntry/
// postResidualEntry/postProcessingEntry.
//
// Shared by both the full-rebuild and incremental pipelines: both converge
// on the same peripheralEntryResults/postResidualEntryResults/
// postProcessingEntryResults output shapes, so one set of reassignment
// entries serves either rebuild mode, same reuse pattern as residualEntry.
//---------------------------------------------------------------

workflow reassignmentCentroidEntry {
  if(!params.coreGroupFastasDir) {
    throw new Exception("Missing params.coreGroupFastasDir")
  }
  if(!params.coreBestReps) {
    throw new Exception("Missing params.coreBestReps")
  }

  // By design, this step only ever recomputes core/peripheral (OG) centroids --
  // residual (OGR) centroids only change later, via reassignmentApplyEntry's
  // post-reassignment touched-group recompute. On the full-rebuild path
  // coreGroupFastasDir never contains OGR-prefixed fastas anyway, so this filter is a
  // no-op there; on the incremental path, coreGroupFastasDir is pointed at the
  // touched-groups directory, which mixes OG and OGR together, so without this filter
  // a handful of residual groups' rows would leak into newCoreBestReps.txt, which is
  // supposed to stay core/peripheral-only.
  coreGroupFastas = Channel.fromPath("${params.coreGroupFastasDir}/*.fasta", checkIfExists: true)
      .filter { !it.name.startsWith('OGR') }

  reassignmentCentroidWorkflow(coreGroupFastas, file(params.coreBestReps))
}

//---------------------------------------------------------------
// reassignmentDistance (every protein's distance to its own group's new
// representative, core+peripheral+residual alike; flags peripheral-origin
// proteins -- never core/reference sequences -- with a weak or absent fit
// to their own representative as candidates for reassignmentApplyEntry.
//
// Takes reassignmentCentroidEntry's own published newCoreBestReps.txt as a
// param, same checkpoint convention as every other entry in this repo --
// does not re-run that entry's work.
//
// params.residualGroupFastasDir is optional: on the incremental path, touched
// core/peripheral and residual groups' fastas are already mixed together in one
// directory (params.coreGroupFastasDir, pointed at incrementalTouchedGroupsOutput/
// touchedGroupFastas), so there's no separate residual directory to pass -- passing
// the same directory as both would double-count every touched group.
//
// params.touchedGroups is also optional: when set (incremental path), it scopes
// flagProteinsByDistance down to just those groups' members via
// filterGroupFileToTouchedGroups, below -- without it (full-rebuild path),
// flagProteinsByDistance sees the full group file unchanged, exactly as before.)
//---------------------------------------------------------------

workflow reassignmentDistanceEntry {
  if(!params.coreGroupFastasDir) {
    throw new Exception("Missing params.coreGroupFastasDir")
  }
  if(!params.newCoreBestReps) {
    throw new Exception("Missing params.newCoreBestReps")
  }
  if(!params.residualBestReps) {
    throw new Exception("Missing params.residualBestReps")
  }
  if(!params.fullGroupFile) {
    throw new Exception("Missing params.fullGroupFile")
  }
  if(!params.fullProteome) {
    throw new Exception("Missing params.fullProteome")
  }
  if(!params.peripheralFasta) {
    throw new Exception("Missing params.peripheralFasta")
  }
  if(!params.residualFasta) {
    throw new Exception("Missing params.residualFasta")
  }
  if(!params.intraGroupBlastFile) {
    throw new Exception("Missing params.intraGroupBlastFile")
  }
  if(!params.intraResidualGroupBlastFile) {
    throw new Exception("Missing params.intraResidualGroupBlastFile")
  }

  coreGroupFastas = Channel.fromPath("${params.coreGroupFastasDir}/*.fasta", checkIfExists: true)
  residualGroupFastas = params.residualGroupFastasDir
      ? Channel.fromPath("${params.residualGroupFastasDir}/*.fasta", checkIfExists: true)
      : Channel.empty()

  flagGroupsFile = params.touchedGroups
      ? filterGroupFileToTouchedGroups(file(params.fullGroupFile), file(params.touchedGroups))
      : Channel.fromPath(params.fullGroupFile)

  reassignmentDistanceWorkflow(
      Channel.fromPath(params.newCoreBestReps),
      coreGroupFastas,
      residualGroupFastas,
      flagGroupsFile)
}

//---------------------------------------------------------------
// reassignmentApply (blast every flagged peripheral-origin protein against
// every group's new representative; reassign it when a different group
// fits at least exponentImprovement orders of magnitude better. A protein
// already in a residual group may only move to another residual group --
// residual group *membership* came from a genuine all-vs-all + MCL run, so
// this entry's much more lenient global search isn't trusted to override
// it; representative *quality* can still be fixed by moving between
// residual groups.
//
// Takes reassignmentCentroidEntry's and reassignmentDistanceEntry's own
// published outputs as params, same checkpoint convention as above -- does
// not re-run either entry's work.
//
// Produces newGroupFile.txt/finalCoreBestReps.txt/finalResidualBestReps.txt
// -- ready to replace postProcessingEntryResults/fullGroupFile.txt and the
// cached best-rep files -- plus centroidComparison.tsv as the QA report for
// a human to check before promoting this into the persistent cache.)
//---------------------------------------------------------------

workflow reassignmentApplyEntry {
  if(!params.flaggedProteins) {
    throw new Exception("Missing params.flaggedProteins")
  }
  if(!params.newBestRepsFullFasta) {
    throw new Exception("Missing params.newBestRepsFullFasta")
  }
  if(!params.newCoreBestReps) {
    throw new Exception("Missing params.newCoreBestReps")
  }
  if(!params.centroidsTsv) {
    throw new Exception("Missing params.centroidsTsv")
  }
  if(!params.oldDistanceStats) {
    throw new Exception("Missing params.oldDistanceStats")
  }
  if(!params.newDistanceStats) {
    throw new Exception("Missing params.newDistanceStats")
  }
  if(!params.fullGroupFile) {
    throw new Exception("Missing params.fullGroupFile")
  }
  if(!params.fullProteome) {
    throw new Exception("Missing params.fullProteome")
  }
  if(!params.coreBestReps) {
    throw new Exception("Missing params.coreBestReps")
  }
  if(!params.residualBestReps) {
    throw new Exception("Missing params.residualBestReps")
  }

  reassignmentApplyWorkflow(
      Channel.fromPath(params.flaggedProteins),
      Channel.fromPath(params.newBestRepsFullFasta),
      Channel.fromPath(params.newCoreBestReps),
      Channel.fromPath(params.centroidsTsv),
      Channel.fromPath(params.oldDistanceStats),
      Channel.fromPath(params.newDistanceStats))
}

//---------------------------------------------------------------
// DISPATCH -- nextflow 26+ removed the CLI "-entry" option under
// strict syntax, so the caller now passes --entry <name> as an
// ordinary pipeline param instead, and this default workflow
// dispatches to the matching named workflow above. Default (no
// --entry given) stays core, matching the prior "-entry" default.
//---------------------------------------------------------------

workflow {
    if(params.entry == 'peripheralEntry') {
        peripheralEntry()
    }
    else if(params.entry == 'residualEntry') {
        residualEntry()
    }
    else if(params.entry == 'postResidualEntry') {
        postResidualEntry()
    }
    else if(params.entry == 'postProcessingEntry') {
        postProcessingEntry()
    }
    else if(params.entry == 'incrementalAssignEntry') {
        incrementalAssignEntry()
    }
    else if(params.entry == 'incrementalTouchedGroupsEntry') {
        incrementalTouchedGroupsEntry()
    }
    else if(params.entry == 'reassignmentCentroidEntry') {
        reassignmentCentroidEntry()
    }
    else if(params.entry == 'reassignmentDistanceEntry') {
        reassignmentDistanceEntry()
    }
    else if(params.entry == 'reassignmentApplyEntry') {
        reassignmentApplyEntry()
    }
    else {
        coreEntry()
    }
}
