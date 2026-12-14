package compiler.modules;

import compiler.semantic.ScannedDependencies.StoredReferences;
import compiler.types.DeclarationTypes.InferredSignature;

/**
 * What a kept session records of one module for its next build to decide what to redo, and nothing in the build that made it
 * reads: a module's part of the session scope (`compiler.compilation.SessionScope`). A build writes it only through
 * `SessionScope.moduleRecord`, which it reaches only as `CompilationContext.session`, so a module of a compile that keeps no
 * session has none (`ModuleState.sessionRecord` is null) and nothing of it to release. It goes with its module: a module copied
 * for a build copies it (`ModuleState.copy`), and a module that leaves the session takes it along.
 */
@:nullSafety(Strict)
class ModuleSessionRecord {
	/**
	 * The type each unannotated declaration of the module was typed with when it was last typed, spelled by `SemanticSignature`: the
	 * recorded answer that the readers of its type (its `DeclarationType` edges) were typed against. `--check-reuse` checks that
	 * a declaration whose type changed had every such reader typed again.
	 */
	public var declarationTypeDigests:Map<String, String>;

	/**
	 * The signature each unannotated function of the module was given by its body when it was last typed, by its key
	 * (`DeclarationTypeTable.functionKey`): a warm build gives it to the functions it does not type again, instead of typing their
	 * bodies to read their signatures (`DeclarationTypeTable.seedFunctions`).
	 */
	public var inferredSignatures:Map<String, InferredSignature>;

	/**
	 * What each body the demand walk scanned references, as that scan found it: a walk that has to know all the program reaches
	 * follows these in place of scanning again, and comparing a changed body's with its new ones tells whether the edit can have
	 * stopped the program reaching a library body (docs/design/DEMAND_TYPING.md).
	 */
	public var bodyReferences:Map<String, StoredReferences>;

	/** The structures each unit the module holds met (`ModuleStructures`), or null for none. */
	public var structures:Null<compiler.compilation.ModuleStructures>;

	/**
	 * What the module's canonical declarations were resolved in, besides their own text (`SemanticAssembly.scopeKey`): the names
	 * every module sees and the module's imports and declarations.
	 */
	public var canonicalScope:String;

	/**
	 * The key of the static extensions the module's bodies were typed with (`StaticExtensionTable.keyOfModule`): when it changes,
	 * they are typed again, since a call may resolve to another extension.
	 */
	public var staticExtensionKey:String;

	/**
	 * What resolving `dependencies` read of the set of modules besides the modules it found: the names it looked for and did not
	 * find, and the packages it listed, as `pack.*` (`ModuleAnalyzer.resolveSourceDependencies`), each by its key
	 * (`ModuleAnalyzer.resolutionReadKey`). A module that enters or leaves the program under one of these names, or under a
	 * dependency's, makes the resolution stale (`SessionState.moduleSetChanges`).
	 */
	public var resolutionReads:Array<Int>;

	/**
	 * The typed functions of `units` the analysis left out of the semantic model's index (`AnalysisRequest.indexedBodyModules`),
	 * which a query over every module indexes first (`LanguageService.indexLeftOutBodies`), or null when none.
	 */
	public var unindexedBodies:Null<Map<String, Bool>>;

	public function new(?declarationTypeDigests:Map<String, String>, ?inferredSignatures:Map<String, InferredSignature>,
			?bodyReferences:Map<String, StoredReferences>, ?structures:compiler.compilation.ModuleStructures,
			canonicalScope = "", staticExtensionKey = "", ?resolutionReads:Array<Int>,
			?unindexedBodies:Map<String, Bool>) {
		this.declarationTypeDigests = declarationTypeDigests ?? [];
		this.inferredSignatures = inferredSignatures ?? [];
		this.bodyReferences = bodyReferences ?? [];
		this.structures = structures;
		this.canonicalScope = canonicalScope;
		this.staticExtensionKey = staticExtensionKey;
		this.resolutionReads = resolutionReads ?? [];
		this.unindexedBodies = unindexedBodies;
	}

	/** Marks `name` as left out of the semantic model's index, allocating the map on first use. */
	public function markUnindexedBody(name:String):Void {
		var map = unindexedBodies;
		if (map == null)
			unindexedBodies = map = [];
		map.set(name, true);
	}

	public function copy():ModuleSessionRecord
		return new ModuleSessionRecord(declarationTypeDigests.copy(), inferredSignatures.copy(), bodyReferences.copy(),
			structures == null ? null : structures.copy(), canonicalScope, staticExtensionKey, resolutionReads,
			unindexedBodies == null ? null : unindexedBodies.copy());
}
