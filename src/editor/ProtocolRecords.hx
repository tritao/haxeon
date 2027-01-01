package editor;

import compiler.Compiler.CompileMetrics;
import compiler.compilation.FrontendCompilation.FrontendStages;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.core.IrPassMeter.IrPassCost;
import compiler.ir.reuse.IrStageVisits;
import compiler.service.LanguageService.CompletionItem;
import std.json.JsonWriter;

/**
 * The records the JSON-lines protocol passes on whole. Editors depend on these bytes: the fields of each record are written
 * in the order of their names (those of `IrStageVisits`, a class, in the order it declares them), an optional field that is
 * unset is left out, and any other field that holds nothing is `null`. A field added to one of these records is written here
 * too.
 */
class ProtocolRecords {
	public static function writeMetrics(out:JsonWriter, metrics:CompileMetrics):Void {
		out.beginObject();
		out.name("abiPlanningMs").float(metrics.abiPlanningMs);
		out.name("allocationPhases").beginArray();
		for (phase in metrics.allocationPhases)
			phaseAllocation(out, phase);
		out.endArray();
		out.name("analysisMs").float(metrics.analysisMs);
		out.name("backendAssemblerCopyMs").float(metrics.backendAssemblerCopyMs);
		out.name("backendAssemblyMs").float(metrics.backendAssemblyMs);
		out.name("backendCachePreparationMs").float(metrics.backendCachePreparationMs);
		out.name("backendDebugAssemblyMs").float(metrics.backendDebugAssemblyMs);
		out.name("backendFinalizationMs").float(metrics.backendFinalizationMs);
		out.name("backendFunctionLoweringMs").float(metrics.backendFunctionLoweringMs);
		out.name("backendLoweringMs").float(metrics.backendLoweringMs);
		out.name("backendMetadataMs").float(metrics.backendMetadataMs);
		out.name("backendPublicationMs").float(metrics.backendPublicationMs);
		out.name("backendSnapshotMs").float(metrics.backendSnapshotMs);
		out.name("backendVerificationMs").float(metrics.backendVerificationMs);
		out.name("bodyTransitionMs").float(metrics.bodyTransitionMs);
		out.name("candidateSetupMs").float(metrics.candidateSetupMs);
		out.name("changedFunctions").int(metrics.changedFunctions);
		out.name("declarationMs").float(metrics.declarationMs);
		out.name("elapsedMs").float(metrics.elapsedMs);
		out.name("factsMoved").int(metrics.factsMoved);
		out.name("finalizationTransitionMs").float(metrics.finalizationTransitionMs);
		out.name("finalizeMs").float(metrics.finalizeMs);
		out.name("frontendGraphMs").float(metrics.frontendGraphMs);
		out.name("frontendMs").float(metrics.frontendMs);
		out.name("frontendStages");
		frontendStages(out, metrics.frontendStages);
		out.name("frontendTypedFunctions").int(metrics.frontendTypedFunctions);
		out.name("graphDependencyMs").float(metrics.graphDependencyMs);
		out.name("graphInitializationMs").float(metrics.graphInitializationMs);
		out.name("graphParseMs").float(metrics.graphParseMs);
		out.name("invalidatedArtifacts").int(metrics.invalidatedArtifacts);
		out.name("invalidationReasons").int(metrics.invalidationReasons);
		out.name("irAssemblyMs").float(metrics.irAssemblyMs);
		out.name("irGenerationMs").float(metrics.irGenerationMs);
		out.name("irPassCosts").beginArray();
		for (cost in metrics.irPassCosts)
			passCost(out, cost);
		out.endArray();
		out.name("linkedFunctions").int(metrics.linkedFunctions);
		out.name("moduleFunctions").int(metrics.moduleFunctions);
		out.name("moduleNatives").int(metrics.moduleNatives);
		out.name("modules").int(metrics.modules);
		out.name("modulesParsed").int(metrics.modulesParsed);
		out.name("movedFunctions").int(metrics.movedFunctions);
		out.name("patchBytes").int(metrics.patchBytes);
		out.name("patchEncodingMs").float(metrics.patchEncodingMs);
		out.name("regeneratedFunctions").int(metrics.regeneratedFunctions);
		out.name("retypedFunctions").int(metrics.retypedFunctions);
		out.name("reuse").string(metrics.reuse);
		out.name("scannedBodies").int(metrics.scannedBodies);
		optional(out, "sectionsEncoded", metrics.sectionsEncoded);
		out.name("semanticAliasMs").float(metrics.semanticAliasMs);
		out.name("semanticAllocatedBytes").float(metrics.semanticAllocatedBytes);
		out.name("semanticAssemblyMs").float(metrics.semanticAssemblyMs);
		out.name("semanticCanonicalizationMs").float(metrics.semanticCanonicalizationMs);
		out.name("semanticContributionRebuildMs").float(metrics.semanticContributionRebuildMs);
		out.name("semanticContributionReuseMs").float(metrics.semanticContributionReuseMs);
		out.name("semanticInvalidationMs").float(metrics.semanticInvalidationMs);
		out.name("shapeConnectionMs").float(metrics.shapeConnectionMs);
		out.name("signatureTypingMs").float(metrics.signatureTypingMs);
		out.name("stageRewrites").int(metrics.stageRewrites);
		var visits = metrics.stageVisits;
		if (visits != null) {
			out.name("stageVisits");
			stageVisits(out, visits);
		}
		optional(out, "storedBodiesDecoded", metrics.storedBodiesDecoded);
		optional(out, "storedModulesRestored", metrics.storedModulesRestored);
		out.name("transactionSnapshotMs").float(metrics.transactionSnapshotMs);
		out.name("typerAssemblyMs").float(metrics.typerAssemblyMs);
		out.name("typerClassBodiesMs").float(metrics.typerClassBodiesMs);
		out.name("typerFunctionBodiesMs").float(metrics.typerFunctionBodiesMs);
		out.name("typerGeneratedMs").float(metrics.typerGeneratedMs);
		out.name("typerMetadataMs").float(metrics.typerMetadataMs);
		out.name("typerNoReturnMs").float(metrics.typerNoReturnMs);
		out.name("typerSetupMs").float(metrics.typerSetupMs);
		out.name("typingLoweringMs").float(metrics.typingLoweringMs);
		out.endObject();
	}

	public static function writeCompletionItem(out:JsonWriter, item:CompletionItem):Void {
		out.beginObject();
		out.name("detail").string(item.detail);
		optional(out, "identity", item.identity);
		optional(out, "importPath", item.importPath);
		optional(out, "insertText", item.insertText);
		out.name("kind").string(item.kind);
		out.name("label").string(item.label);
		var revision = item.revision;
		if (revision != null)
			out.name("revision").int(revision);
		optional(out, "sortText", item.sortText);
		var stale = item.stale;
		if (stale != null)
			out.name("stale").bool(stale);
		out.endObject();
	}

	static function optional(out:JsonWriter, name:String, value:Null<String>):Void {
		if (value != null)
			out.name(name).string(value);
	}

	static function frontendStages(out:JsonWriter, stages:Null<FrontendStages>):Void {
		if (stages == null) {
			out.nil();
			return;
		}
		out.beginObject();
		out.name("parseBytes").float(stages.parseBytes);
		out.name("parseCount").float(stages.parseCount);
		out.name("parseMs").float(stages.parseMs);
		out.name("stages").beginArray();
		for (stage in stages.stages) {
			out.beginObject();
			out.name("allocation");
			phaseAllocation(out, stage.allocation);
			out.name("ms").float(stage.ms);
			out.name("name").string(stage.name);
			out.endObject();
		}
		out.endArray();
		out.endObject();
	}

	static function phaseAllocation(out:JsonWriter, phase:PhaseAllocation):Void {
		out.beginObject();
		out.name("bytes").float(phase.bytes);
		out.name("collections").float(phase.collections);
		out.name("count").float(phase.count);
		out.name("markMicros").float(phase.markMicros);
		out.name("name").string(phase.name);
		out.endObject();
	}

	static function passCost(out:JsonWriter, cost:IrPassCost):Void {
		out.beginObject();
		out.name("bytes").float(cost.bytes);
		out.name("count").float(cost.count);
		out.name("dropped").int(cost.dropped);
		out.name("made").int(cost.made);
		out.name("milliseconds").float(cost.milliseconds);
		out.name("name").string(cost.name);
		out.name("read").int(cost.read);
		out.endObject();
	}

	static function stageVisits(out:JsonWriter, visits:IrStageVisits):Void {
		out.beginObject();
		out.name("names").strings(visits.names);
		counts(out, "given", visits.given);
		counts(out, "compared", visits.compared);
		counts(out, "copied", visits.copied);
		out.name("losses").strings(visits.losses);
		out.name("untold").strings(visits.untold);
		out.name("known").bool(visits.known);
		out.endObject();
	}

	static function counts(out:JsonWriter, name:String, values:Array<Int>):Void {
		out.name(name).beginArray();
		for (value in values)
			out.int(value);
		out.endArray();
	}
}
