package compiler.compilation;

import compiler.modules.StoredModuleCodec.RestoredDeclarations;
import compiler.types.TypeDescriptorContents.StoredTypeDescriptor;
import compiler.types.TypedAst.TypedAnonymous;

/**
 * What a build records of itself for the next build of its state to compare against (`SessionState.lastBuild`). A build writes it
 * on its candidate as it goes, so the copy a build works on (`copy`) holds the build's own record once taken, and the state it was
 * copied from keeps the one before. Each field is replaced whole, never changed in place, so a copy shares the values. A query
 * store keeps all but the first three with the build's declarations (`StoredDeclarations`), and a restarted session takes them
 * back (`restore`).
 */
class LastBuild {
	/**
	 * The names every module's canonicalization resolves against, as `SemanticAssembly` keys them (`ProgramNames.universe`), and the
	 * build revision they took this value at: a module records the revision, so a build compares one number per module instead of
	 * the whole key.
	 */
	public var aliasUniverse:Null<String> = null;

	public var aliasUniverseRevision = 0;

	/** The modules of the program, in order. */
	public var moduleOrder:Array<String> = [];

	public var entryModule = "";

	/** A digest of `aliasUniverse`, which a restarted session compares where it has no universe yet. */
	public var aliasUniverseDigest = "";

	public var nativeAbiTarget = "";

	/** The natives' order as the store kept it, which restored declarations keep; only a restore sets it. */
	public var nativeOrder:Array<String> = [];

	/**
	 * The demand walk's roots besides the program's own bodies (entry, exports, root modules): when they change, the program can stop
	 * reaching a library body, so the build walks it whole (`DemandedBodies`).
	 */
	public var demandRoots = "";

	public var typeDescriptors:Array<StoredTypeDescriptor> = [];
	public var anonymousTypes:Array<TypedAnonymous> = [];

	/** On-demand IR generation counts from the last lowering build: functions lowered vs deferred/skipped. */
	public var demandLowered = 0;

	public var demandSkipped = 0;

	/** Whether every unit holding IR in the last demand-walk build was reached, and the declaration stubs emitted then. */
	public var demandAllReadyReached = false;

	public var demandStubNames:Array<String> = [];

	public function new() {}

	public function copy():LastBuild {
		var result = new LastBuild();
		result.aliasUniverse = aliasUniverse;
		result.aliasUniverseRevision = aliasUniverseRevision;
		result.moduleOrder = moduleOrder;
		result.entryModule = entryModule;
		result.aliasUniverseDigest = aliasUniverseDigest;
		result.nativeAbiTarget = nativeAbiTarget;
		result.nativeOrder = nativeOrder;
		result.demandRoots = demandRoots;
		result.typeDescriptors = typeDescriptors;
		result.anonymousTypes = anonymousTypes;
		result.demandLowered = demandLowered;
		result.demandSkipped = demandSkipped;
		result.demandAllReadyReached = demandAllReadyReached;
		result.demandStubNames = demandStubNames;
		return result;
	}

	/** Takes what a query store kept of the stored build (`StoredModules.restore`). */
	public function restore(restored:RestoredDeclarations):Void {
		moduleOrder = restored.moduleOrder;
		entryModule = restored.entryModule;
		aliasUniverseDigest = restored.aliasUniverseDigest;
		nativeAbiTarget = restored.nativeAbiTarget;
		nativeOrder = restored.nativeOrder;
		demandRoots = restored.demandRoots;
		typeDescriptors = restored.typeDescriptors;
		anonymousTypes = restored.anonymousTypes;
		demandAllReadyReached = restored.demandAllReadyReached;
		demandStubNames = restored.demandStubNames;
	}
}
