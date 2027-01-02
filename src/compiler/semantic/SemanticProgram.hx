package compiler.semantic;

import compiler.core.InternalError;
import compiler.core.OverlayMap;
import compiler.core.OverlaySymbolMap;
import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.WideDigest;
import compiler.semantic.DeclarationLifecycle.DeclarationStage;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstFunctions;
import compiler.syntax.CanonicalDigest;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.types.AccessorSignatures;
import compiler.types.DeclarationIndex;
import compiler.types.TypeRelations;
import std.time.Clock;

typedef SemanticLifecycleMetrics = {
	final declarationMs:Float;
	final shapeConnectionMs:Float;
	final signatureTypingMs:Float;
}

typedef DeclarationPositions = {
	final classes:SymbolMap<Int>;
	final abstracts:SymbolMap<Int>;
	final enums:SymbolMap<Int>;
}

typedef SemanticMethodInfo = {
	final owner:String;
	final ownerSymbol:SymbolId;
	final isStatic:Bool;
	final isConstructor:Bool;
	final qualifiedName:String;
	final signature:AstFunction;
}

/** The signature and method tables of a `SemanticProgram`. */
private typedef SemanticTables = {
	final signatures:OverlayMap<AstFunction>;
	final methodInfo:OverlayMap<SemanticMethodInfo>;
	final signaturesByOwner:OverlaySymbolMap<Map<String, AstFunction>>;
	final methodsByOwner:OverlaySymbolMap<Map<String, SemanticMethodInfo>>;
}

/** Entries to set in a `SemanticProgram`'s tables, or with a null value to remove. */
private typedef TableChanges = {
	final signatures:Map<String, Null<AstFunction>>;
	final methodInfo:Map<String, Null<SemanticMethodInfo>>;
	final signaturesByOwner:SymbolMap<Null<Map<String, AstFunction>>>;
	final methodsByOwner:SymbolMap<Null<Map<String, SemanticMethodInfo>>>;
}

/** Validated global semantic facts for one canonical, assembled program. */
class SemanticProgram {
	/** How many classes `patchClasses` patches without asking how large a part of the program they are. */
	static inline final MANY_PATCHES = 32;

	public final program:AstProgram;

	/**
	 * The canonical syntax of the build this program is of. `program` keeps the declarations an edit did not change as an earlier
	 * build parsed them (`replaceBodies`), so what the declarations leave out, their comments, is read through this one.
	 */
	public var written(default, null):AstProgram;

	/** The lifetime group of each declaration that names one (`LifetimeGroups`), checked when the program is made. */
	public final lifetimeGroups:Map<String, String>;
	public final declarations:DeclarationIndex;
	public var declarationsRevision(default, null):Int;
	public final relations:TypeRelations;
	/**
	 * The function signatures and method metadata by qualified name, and by owner then member name. A program made from this one
	 * (`replaceBodies`, `patchClasses`) shares all of each but what it changed (`OverlayMap`), so no program's tables change.
	 */
	public var signatures(default, null):OverlayMap<AstFunction>;

	public var methodInfo(default, null):OverlayMap<SemanticMethodInfo>;
	public var signaturesByOwner(default, null):OverlaySymbolMap<Map<String, AstFunction>>;
	public var methodsByOwner(default, null):OverlaySymbolMap<Map<String, SemanticMethodInfo>>;
	public final lifecycle:DeclarationLifecycle;
	public final lifecycleMetrics:SemanticLifecycleMetrics;

	/**
	 * Where each module's `using` and each type's `@:using` find static extensions. The frontend sets it for each build from
	 * SemanticAssembly, which resolves it from the modules' syntax (a canonical program keeps no `using`); a program typed on its
	 * own has none.
	 */
	public var staticExtensions:StaticExtensionTable = StaticExtensionTable.empty();

	/** Per-file in-scope unit-bearing `abstract(Float)` types (`UnitScopeTable`). */
	public var unitScopes:UnitScopeTable = UnitScopeTable.empty();

	/**
	 * The canonical class each of `program.classes` was last refreshed from by `replaceBodies`, by position; null for one it has
	 * not refreshed (and past its end). A class whose canonical form has the same parts has nothing to refresh.
	 */
	var classSources:Array<Null<AstClass>>;

	var positions:Null<DeclarationPositions> = null;

	/**
	 * The enums `replaceBodies` took from the current program as other objects than the ones the program it refreshed had (a module
	 * parsed or canonicalized again); null for a program analyzed afresh, all of whose enums are new. An enum not among them is
	 * the declaration the typer validated in an earlier build.
	 */
	public var replacedEnums(default, null):Null<Map<String, Bool>> = null;

	/**
	 * The unknown names tolerated while this semantic program was analyzed and typed (`DeclarationIndex.tolerated`), and the
	 * function whose body each came from (`DeclarationIndex.toleratedIn`). Each candidate built by `replaceBodies` gets its own
	 * copies so a cancelled or failed analysis never mutates the committed snapshot.
	 */
	public var tolerated(default, null):Null<Array<compiler.core.Diagnostic>> = null;

	public var toleratedIn(default, null):Null<Array<Null<String>>> = null;

	/**
	 * Whether an unknown name was tolerated outside a function body: in a declaration or a field's initializer. Only checking
	 * every declaration again lists those names; without one, the declarations are as a build would have them, and are kept
	 * as a build keeps them.
	 */
	public function toleratesInDeclarations():Bool {
		var functions = toleratedIn;
		if (functions != null)
			for (fn in functions)
				if (fn == null || compiler.semantic.UnitKind.initializedClass(fn) != null)
					return true;
		return false;
	}

	/**
	 * Whether this program was made as `tolerating` asks: one that goes on past unknown names (`AnalysisRequest.tolerateUnresolved`)
	 * holds stand-ins a strict build must reject, and a strict one lists none of the names an editor's analysis reports.
	 */
	public inline function sameTolerance(tolerating:Bool):Bool
		return (tolerated != null) == tolerating;

	/**
	 * Whether a build or analysis after `previous` may keep declarations, checked or patched. A build keeps none of an analysis
	 * that tolerates: patched ones tolerate too, and the build would accept bodies that fail. An analysis that tolerates keeps
	 * those of another while none of them has an unknown name to list again and no module came or went.
	 */
	public static function mayKeepDeclarations(previous:Null<SemanticProgram>, tolerating:Bool,
			modulesChanged:Bool):Bool {
		if (previous == null)
			return !tolerating;
		return previous.sameTolerance(tolerating)
			&& (!tolerating || (!previous.toleratesInDeclarations() && !modulesChanged));
	}

	/** Whether this semantic program was constructed lazily for demand-loaded materialization (ADR 0025, F5.3c). */
	public var isLazy(default, null):Bool = false;

	/** What each module loaded since this program was made declares (`registerModule`), in the order they were. */
	public final registered:Array<AstProgram> = [];

	/** Cached `@:parallel` parameter and thread-safe declaration metadata across declaration-preserving body edits. */
	public var parallelSafetyMetadata:Null<compiler.types.analysis.ParallelSafetyChecker.ParallelMetadata> = null;

	/** Cached `DemandDeclarations` across declaration-preserving body edits. */
	public var demandDeclarations:Null<compiler.types.typing.SpecializationMembers.DemandDeclarations> = null;

	/** Cached check for whether `program` declares any `@:annotation` struct/abstract, preserved across body edits. */
	public var hasNativeAnnotations:Null<Bool> = null;

	/** What replacing bodies keeps of the whole program (`WarmLineage`). */
	public var warm = new compiler.semantic.WarmLineage();

	/** Cached file-to-enum index shared across warm body/class-member typing passes. */
	public var enumsByFile:Null<Map<String, Array<{name:String, declaration:compiler.syntax.Ast.AstEnum}>>> = null;

	/** Cached file-to-enum-abstract index shared across warm body/class-member typing passes. */
	public var enumAbstractsByFile:Null<Map<String, Array<AstAbstract>>> = null;

	/** Cached `DeclarationKeys` reused across editor fast-path typing passes. */
	public var fastDeclarationKeys:Null<compiler.types.typing.DeclarationKeys> = null;

	/** Cached seeded unannotated field types across editor fast-path typing passes. */
	public var fastInferredFields:Null<Map<String, compiler.types.Type.CompilerType>> = null;

	/** Cached seeded unannotated function signatures across editor fast-path typing passes. */
	public var fastInferredSignatures:Null<Map<String, compiler.types.DeclarationTypes.InferredSignature>> = null;

	/** Cached precomputed purity tables across editor fast-path typing passes. */
	public var fastPurityTables:Null<compiler.types.analysis.PurityInference.PurityTables> = null;

	public static function analyze(program:AstProgram,
			?leftOut:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration>,
			tolerateUnknownTypes = false, ?checks:compiler.types.DeclarationIndex.RecordedChecks):SemanticProgram {
		return analyzeThrough(program, SignatureTyped, leftOut, tolerateUnknownTypes, checks);
	}

	/**
	 * Build a semantic snapshot only through the requested declaration stage. `leftOut` is what `@:only` left out of the
	 * build (`TargetOnly`), so that a declaration naming one, a base class among them, says where it is available. With `checks`
	 * each class's, enum's and interface's signature checks are recorded under its declaration's unit, and skipped for a
	 * declaration whose record holds.
	 */
	public static function analyzeThrough(program:AstProgram, through:DeclarationStage,
			?leftOut:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration>,
			tolerateUnknownTypes = false, ?checks:compiler.types.DeclarationIndex.RecordedChecks):SemanticProgram {
		if ((through:Int) > (SignatureTyped:Int))
			throw new InternalError("Semantic analysis cannot type bodies or finalize without Typer");
		var started = Clock.unixTime() * 1000.0;
		// An unannotated accessor of an annotated property has the property's type; what else a signature leaves out, its body gives.
		var inferred =
			AccessorSignatures.withPropertyTypes(InterfaceDefaults.withDefaults(InterfaceFieldAccessors.withAccessors(program)));
		var declarations = DeclarationIndex.registered(inferred, leftOut, tolerateUnknownTypes),
			declaredAt = Clock.unixTime() * 1000.0,
			lifecycle = new DeclarationLifecycle(declarations),
			shapesAt = declaredAt,
			signaturesAt = declaredAt;
		if ((through:Int) >= (ShapeConnected:Int)) {
			declarations.connectShapes();
			lifecycle.advanceAll(ShapeConnected);
			shapesAt = Clock.unixTime() * 1000.0;
			signaturesAt = shapesAt;
		}
		if ((through:Int) >= (SignatureTyped:Int)) {
			declarations.validateProgramSignatures(inferred, checks);
			lifecycle.advanceAll(SignatureTyped);
			signaturesAt = Clock.unixTime() * 1000.0;
		}
		var result = new SemanticProgram(inferred, declarations, null, null, lifecycle, {
			declarationMs: declaredAt - started,
			shapeConnectionMs: shapesAt - declaredAt,
			signatureTypingMs: signaturesAt - shapesAt
		});
		if (program.classes.length == inferred.classes.length) {
			var sources:Array<Null<AstClass>> = [];
			for (index in 0...program.classes.length) {
				var source = program.classes[index];
				sources.push(source.name == inferred.classes[index].name ? source : null);
			}
			result.classSources = sources;
		}
		declarations.bindTolerated(null, null);
		declarations.tolerateUnresolvedReadOnly = (result.tolerated != null);
		return result;
	}

	/**
	 * Builds a demand-loaded `SemanticProgram` seeded with `initialProgram` (e.g. edited modules) and bound to lazy
	 * materialization callbacks (ADR 0025, F5.3b). Skips whole-program cycle and signature validation so unreferenced
	 * modules are not materialized up front; `onMiss(name)` should materialize the declaring module via `registerModule`.
	 */
	public static function forLazy(initialProgram:AstProgram, onMiss:Null<(String) -> Void>, onAll:Null<() -> Void>,
			?leftOut:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration>,
			tolerateUnknownTypes = false, ?emptySpan:compiler.core.Source.SourceSpan):SemanticProgram {
		var started = Clock.unixTime() * 1000.0;
		var inferred =
			AccessorSignatures.withPropertyTypes(InterfaceDefaults.withDefaults(InterfaceFieldAccessors.withAccessors(initialProgram)));
		var declarations = DeclarationIndex.registered(inferred, leftOut, tolerateUnknownTypes, emptySpan);
		declarations.bindMaterializer(onMiss, onAll);
		var declaredAt = Clock.unixTime() * 1000.0;
		var lifecycle = new DeclarationLifecycle(declarations, SignatureTyped);
		var result = new SemanticProgram(inferred, declarations, null, null, lifecycle, {
			declarationMs: declaredAt - started,
			shapeConnectionMs: 0.0,
			signatureTypingMs: 0.0
		});
		result.isLazy = true;
		declarations.bindTolerated(null, null);
		declarations.tolerateUnresolvedReadOnly = (result.tolerated != null);
		return result;
	}

	/**
	 * Checks the signatures of the declarations a lazy program holds so far, as `analyzeThrough` does every one's: for a restart that
	 * loaded the modules a changed function reaches. What the checks load is as the last build checked it.
	 */
	public function validateLoaded(checks:compiler.types.DeclarationIndex.RecordedChecks):Void
		declarations.validateSignatures({
			packageName: null,
			imports: [],
			aliases: program.aliases.copy(),
			enums: program.enums.copy(),
			abstracts: program.abstracts.copy(),
			dimensions: program.dimensions == null ? null : program.dimensions.copy(),
			interfaces: program.interfaces.copy(),
			classes: program.classes.copy(),
			functions: program.functions.copy()
		}, checks);

	/**
	 * Registers a lazily materialized module's declarations, function signatures, method metadata, and lifetime groups
	 * into this semantic program (ADR 0025, F5.3b).
	 */
	public function registerModule(moduleProgram:AstProgram):Void {
		var inferred = AccessorSignatures.withPropertyTypes(moduleProgram);
		declarations.registerProgram(inferred);
		registered.push(inferred);
		for (fn in inferred.functions)
			program.functions.push(fn);
		for (abs in inferred.abstracts)
			program.abstracts.push(abs);
		var inferredDims = inferred.dimensions, targetDims = program.dimensions;
		if (inferredDims != null && targetDims != null)
			for (dim in inferredDims)
				targetDims.push(dim);
		// Declarations no program had: written under the tables' own entries, where the session typing against them finds them.
		fillSignatures(inferred.interfaces, inferred.classes, inferred.abstracts, inferred.functions, signatures.base,
			methodInfo.base, signaturesByOwner.base, methodsByOwner.base);
		for (name => group in LifetimeGroups.of(inferred))
			lifetimeGroups.set(name, group);
		positions = null;
	}

	/**
	 * Incrementally patches this validated semantic program when only class members changed (e.g. adding, editing, or
	 * removing a private method or field in one module) while all non-class declarations and all class headers (names,
	 * visibility, inheritance, interfaces, type parameters, modifiers, and metadata) remained identical. Returns null to
	 * fall back to full `SemanticProgram.analyze` if any structural precondition does not hold.
	 */
	public function patchClasses(current:AstProgram,
			leftOut:Null<Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration>>,
			checks:Null<compiler.types.DeclarationIndex.RecordedChecks>,
			?onlyCheck:Array<AstClass>):Null<{
				semantic:SemanticProgram,
				hasExternChange:Bool,
				rollback:() -> Void,
				commit:() -> Void
			}> {
		if (isLazy || toleratesInDeclarations() || declarations.revision != declarationsRevision
			|| !declarations.sameLeftOut(leftOut))
			return null;
		if (program.classes.length != current.classes.length || !sameDeclarationsAsWritten(current))
			return null;
		var patches:Array<{index:Int, prev:AstClass, next:AstClass, raw:AstClass}> = [];
		var hasExternChange = false, hasGenericPatch = false, hasParallelMeta = false, hasStructPatch = false;
		var sources = classSources;
		for (index in 0...current.classes.length) {
			var prev = program.classes[index], cur = current.classes[index];
			if (prev.name != cur.name)
				return null;
			if (cur == prev || (index < sources.length && sources[index] == cur))
				continue;
			if (!sameClassHeader(prev, cur))
				return null;
			var inferred = AccessorSignatures.classWithPropertyTypes(cur);
			if (prev.isExtern == true || inferred.isExtern == true || hasExternOrNativeMeta(prev)
				|| hasExternOrNativeMeta(inferred))
				hasExternChange = true;
			if (inferred.typeParameters.length > 0)
				hasGenericPatch = true;
			if (inferred.isStruct == true || prev.isStruct == true)
				hasStructPatch = true;
			if (hasParallelMetadata(prev) || hasParallelMetadata(inferred))
				hasParallelMeta = true;
			patches.push({index: index, prev: prev, next: inferred, raw: cur});
		}
		// Patching most of the program costs more than analysing it.
		if (patches.length == 0 || (patches.length > MANY_PATCHES && patches.length * 2 > current.classes.length))
			return null;
		var nextClasses = program.classes.copy();
		var nextClassSources:Array<Null<AstClass>> = [
			for (pos in 0...program.classes.length)
				pos < sources.length ? sources[pos] : null
		];
		var indexPatches:Array<{prev:AstClass, next:AstClass}> = [];
		for (p in patches) {
			nextClasses[p.index] = p.next;
			nextClassSources[p.index] = p.raw;
			indexPatches.push({prev: p.prev, next: p.next});
		}
		// An editor's program records the unknown names the patched classes have, as analysing them would.
		var patchTolerated:Null<Array<compiler.core.Diagnostic>> = tolerated == null ? null : [],
			patchToleratedIn:Null<Array<Null<String>>> = tolerated == null ? null : [];
		declarations.tolerateUnresolvedReadOnly = false;
		declarations.bindTolerated(patchTolerated, patchToleratedIn);
		var patchedIndex = try declarations.patchClasses(indexPatches, nextClasses,
			checks, onlyCheck) catch (error:Exception) {
				declarations.bindTolerated(null, null);
				declarations.tolerateUnresolvedReadOnly = (tolerated != null);
				throw error;
			}
		declarations.bindTolerated(null, null);
		var changes = tableChanges(patches);
		var nextProgram:AstProgram = {
			packageName: program.packageName,
			imports: program.imports,
			usings: program.usings,
			aliases: program.aliases,
			enums: program.enums,
			abstracts: program.abstracts,
			dimensions: program.dimensions,
			interfaces: program.interfaces,
			classes: nextClasses,
			functions: program.functions
		};
		var next = new SemanticProgram(nextProgram, declarations, {
			signatures: signatures.updated(changes.signatures),
			methodInfo: methodInfo.updated(changes.methodInfo),
			signaturesByOwner: signaturesByOwner.updated(changes.signaturesByOwner),
			methodsByOwner: methodsByOwner.updated(changes.methodsByOwner)
		}, relations, lifecycle.restarted(SignatureTyped), {
			declarationMs: 0.0,
			shapeConnectionMs: 0.0,
			signatureTypingMs: 0.0
		}, lifetimeGroups);
		next.classSources = nextClassSources;
		next.written = current;
		next.positions = positions;
		next.replacedEnums = [];
		next.parallelSafetyMetadata = hasParallelMeta ? null : parallelSafetyMetadata;
		next.demandDeclarations = hasGenericPatch ? null : demandDeclarations;
		next.hasNativeAnnotations = hasStructPatch ? null : hasNativeAnnotations;
		next.enumsByFile = enumsByFile;
		next.enumAbstractsByFile = enumAbstractsByFile;
		next.fastPurityTables = sameMethodsAcrossPatches(patches) ? fastPurityTables : null;
		next.tolerated = patchTolerated;
		next.toleratedIn = patchToleratedIn;
		declarations.tolerateUnresolvedReadOnly = (tolerated != null);
		return {
			semantic: next,
			hasExternChange: hasExternChange,
			rollback: patchedIndex.rollback,
			commit: patchedIndex.commit
		};
	}

	/** The signatures of `owner`'s members by member name, or null when it has none. */
	public function ownerSignatures(owner:String):Null<Map<String, AstFunction>> {
		var id = SymbolTable.known(owner);
		return id.isNone() ? null : signaturesByOwner.get(id);
	}

	/** Position of class `name` in `program.classes`, or null if absent. */
	public function classPosition(name:String):Null<Int> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : declarationPositions().classes.get(id);
	}

	static function sameMethodsAcrossPatches(patches:Array<{index:Int, prev:AstClass, next:AstClass,
		raw:AstClass}>):Bool {
		for (p in patches) {
			if (p.prev.methods.length != p.next.methods.length)
				return false;
			for (i in 0...p.prev.methods.length)
				if (p.prev.methods[i].name != p.next.methods[i].name
					|| p.prev.methods[i].isStatic != p.next.methods[i].isStatic
					|| p.prev.methods[i].isOverride != p.next.methods[i].isOverride
					|| p.prev.methods[i].isFinal != p.next.methods[i].isFinal)
					return false;
		}
		return true;
	}

	/**
	 * Patches a small set of classes in place on this `SemanticProgram` and its `DeclarationIndex` without copying
	 * the program or re-checking unrelated classes. This program takes new signature and method tables, leaving those other
	 * programs share as they were.
	 */
	public function patchClassesInPlace(patches:Array<{index:Int, prev:AstClass, next:AstClass, raw:AstClass}>,
			checks:Null<compiler.types.DeclarationIndex.RecordedChecks>):Null<{
				rollback:() -> Void,
				commit:() -> Void
			}> {
		if (isLazy || toleratesInDeclarations() || declarations.revision != declarationsRevision
			|| patches.length == 0)
			return null;
		var indexPatches:Array<{prev:AstClass, next:AstClass}> = [];
		var onlyCheck:Array<AstClass> = [];
		var hasGenericPatch = false, hasParallelMeta = false, hasStructPatch = false;
		for (p in patches) {
			if (p.index < 0 || p.index >= program.classes.length || program.classes[p.index] != p.prev)
				return null;
			if (!sameClassHeader(p.prev, p.next))
				return null;
			if (p.next.typeParameters.length > 0)
				hasGenericPatch = true;
			if (p.next.isStruct == true || p.prev.isStruct == true)
				hasStructPatch = true;
			if (hasParallelMetadata(p.prev) || hasParallelMetadata(p.next))
				hasParallelMeta = true;
			indexPatches.push({prev: p.prev, next: p.next});
			onlyCheck.push(p.next);
		}
		var prevDeclRev = declarationsRevision,
			prevParallel = parallelSafetyMetadata,
			prevDemand = demandDeclarations,
			prevNativeAnn = hasNativeAnnotations,
			prevPurityTables = fastPurityTables,
			prevSignatures = signatures,
			prevMethodInfo = methodInfo,
			prevSignaturesByOwner = signaturesByOwner,
			prevMethodsByOwner = methodsByOwner;
		var prevSources:Array<Null<AstClass>> = [
			for (p in patches)
				p.index < classSources.length ? classSources[p.index] : null
		];
		var patchTolerated:Null<Array<compiler.core.Diagnostic>> = tolerated == null ? null : [],
			patchToleratedIn:Null<Array<Null<String>>> = tolerated == null ? null : [];
		declarations.tolerateUnresolvedReadOnly = false;
		declarations.bindTolerated(patchTolerated, patchToleratedIn);
		var patchedIndex = try declarations.patchClasses(indexPatches, program.classes, checks,
			onlyCheck) catch (error:Exception) {
				declarations.bindTolerated(null, null);
				declarations.tolerateUnresolvedReadOnly = (tolerated != null);
				throw error;
			}
		declarations.bindTolerated(null, null);
		declarations.tolerateUnresolvedReadOnly = (tolerated != null);
		// If patching introduced a new tolerated unresolved declaration type, roll back so full analysis reports it.
		if (patchTolerated != null && patchTolerated.length > 0) {
			patchedIndex.rollback();
			return null;
		}

		// Mutate program.classes and classSources in place for ONLY the patched classes.
		var methodsUnchanged = sameMethodsAcrossPatches(patches);
		while (classSources.length < program.classes.length)
			classSources.push(null);
		for (p in patches) {
			program.classes[p.index] = p.next;
			classSources[p.index] = p.raw;
		}
		var changes = tableChanges(patches);
		signatures = signatures.updated(changes.signatures);
		methodInfo = methodInfo.updated(changes.methodInfo);
		signaturesByOwner = signaturesByOwner.updated(changes.signaturesByOwner);
		methodsByOwner = methodsByOwner.updated(changes.methodsByOwner);
		declarationsRevision = declarations.revision;
		if (hasParallelMeta)
			parallelSafetyMetadata = null;
		if (hasGenericPatch)
			demandDeclarations = null;
		if (hasStructPatch)
			hasNativeAnnotations = null;
		if (!methodsUnchanged)
			fastPurityTables = null;
		var tol = tolerated, tolIn = toleratedIn;
		if (patchTolerated != null && patchToleratedIn != null && patchTolerated.length > 0 && tol != null
			&& tolIn != null)
			for (i in 0...patchTolerated.length) {
				tol.push(patchTolerated[i]);
				tolIn.push(patchToleratedIn[i]);
			}

		function rollback():Void {
			patchedIndex.rollback();
			for (index in 0...patches.length) {
				var p = patches[index];
				program.classes[p.index] = p.prev;
				if (p.index < classSources.length)
					classSources[p.index] = prevSources[index];
			}
			signatures = prevSignatures;
			methodInfo = prevMethodInfo;
			signaturesByOwner = prevSignaturesByOwner;
			methodsByOwner = prevMethodsByOwner;
			declarationsRevision = prevDeclRev;
			parallelSafetyMetadata = prevParallel;
			demandDeclarations = prevDemand;
			hasNativeAnnotations = prevNativeAnn;
			fastPurityTables = prevPurityTables;
		}
		return {
			rollback: rollback,
			commit: patchedIndex.commit
		};
	}

	/** What patching each class of `patches` changes in the signature and method tables: a null value removes the entry. */
	static function tableChanges(patches:Array<{index:Int, prev:AstClass, next:AstClass, raw:AstClass}>):TableChanges {
		var signatures:Map<String, Null<AstFunction>> = [],
			methodInfo:Map<String, Null<SemanticMethodInfo>> = [],
			signaturesByOwner = new SymbolMap<Null<Map<String, AstFunction>>>(),
			methodsByOwner = new SymbolMap<Null<Map<String, SemanticMethodInfo>>>();
		for (p in patches) {
			var prev = p.prev, next = p.next, owner = next.name, ownerSym = SymbolTable.intern(owner);
			for (method in prev.methods) {
				var qn = owner + "." + method.name;
				signatures.set(qn, null);
				methodInfo.set(qn, null);
			}
			var sigMembers:Null<Map<String, AstFunction>> = null,
				infoMembers:Null<Map<String, SemanticMethodInfo>> = null;
			if (next.methods.length > 0) {
				var members:Map<String, AstFunction> = [], infos:Map<String, SemanticMethodInfo> = [];
				for (method in next.methods) {
					var qn = owner + "." + method.name;
					var info:SemanticMethodInfo = {
						owner: owner,
						ownerSymbol: ownerSym,
						isStatic: method.isStatic,
						isConstructor: method.name == "new",
						qualifiedName: qn,
						signature: method
					};
					signatures.set(qn, method);
					methodInfo.set(qn, info);
					members.set(method.name, method);
					infos.set(method.name, info);
				}
				sigMembers = members;
				infoMembers = infos;
			}
			signaturesByOwner.set(ownerSym, sigMembers);
			methodsByOwner.set(ownerSym, infoMembers);
		}
		return {
			signatures: signatures,
			methodInfo: methodInfo,
			signaturesByOwner: signaturesByOwner,
			methodsByOwner: methodsByOwner
		};
	}

	/**
	 * Whether every declaration but the classes is written as this program has it, positions included: the same object, or
	 * one parsed again from text that says the same at the same place, as an edit of a body below it leaves it. This program
	 * then stays on its own objects.
	 */
	function sameDeclarationsAsWritten(current:AstProgram):Bool {
		var digest = new WideDigest(), canonical = new CanonicalDigest(digest);
		if (!sameWritten(program.aliases, current.aliases, digest, decl -> decl.span,
			decl -> canonical.alias(decl, Offsets)))
			return false;
		if (!sameWritten(program.enums, current.enums, digest, decl -> decl.span, decl -> {
			nameAt(digest, decl.nameSpan);
			canonical.enumDeclaration(decl, Offsets);
		}))
			return false;
		if (!sameWritten(program.abstracts, current.abstracts, digest, decl -> decl.span, decl -> {
			nameAt(digest, decl.nameSpan);
			canonical.abstractDeclaration(decl, Offsets);
		}))
			return false;
		var dimensions = program.dimensions, currentDimensions = current.dimensions;
		if (dimensions == null || currentDimensions == null) {
			if (dimensions != currentDimensions)
				return false;
		} else if (!sameWritten(dimensions, currentDimensions, digest, decl -> decl.span,
			decl -> canonical.dimensionDeclaration(decl, Offsets)))
			return false;
		if (!sameWritten(program.interfaces, current.interfaces, digest, decl -> decl.span, decl -> {
			nameAt(digest, decl.nameSpan);
			canonical.interfaceDeclaration(decl, Offsets);
		}))
			return false;
		return sameWritten(program.functions, current.functions, digest, decl -> decl.span,
			decl -> canonical.functionDeclaration(decl, Offsets));
	}

	static function nameAt(digest:WideDigest, span:Null<SourceSpan>):Void {
		digest.int(span == null ? -1 : span.start);
		digest.int(span == null ? -1 : span.end);
	}

	/**
	 * Whether `left` and `right` hold, in order, the same declarations or ones on the same lines that `write` digests the
	 * same into `digest`. The lines are compared by themselves: a digest counts none for a text that was released.
	 */
	static function sameWritten<T>(left:Array<T>, right:Array<T>, digest:WideDigest, spanOf:(T) -> SourceSpan,
			write:(T) -> Void):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length) {
			if (left[i] == right[i])
				continue;
			var before = spanOf(left[i]), after = spanOf(right[i]);
			if (before.file.lineAt(before.start) != after.file.lineAt(after.start)
				|| before.file.lineAt(before.end) != after.file.lineAt(after.end))
				return false;
			write(left[i]);
			digest.finish();
			var first = digest.first, second = digest.second, third = digest.third, fourth = digest.fourth;
			write(right[i]);
			digest.finish();
			if (first != digest.first || second != digest.second || third != digest.third || fourth != digest.fourth)
				return false;
		}
		return true;
	}

	static function sameClassHeader(a:AstClass, b:AstClass):Bool
		return a.name == b.name && a.isStruct == b.isStruct && a.isExtern == b.isExtern
			&& a.isAbstract == b.isAbstract && a.isFinal == b.isFinal && a.visibility == b.visibility
			&& compiler.syntax.CanonicalDigest.sameClassHeaders(a, b);

	static function hasExternOrNativeMeta(decl:AstClass):Bool {
		var meta = decl.metadata;
		if (meta != null)
			for (m in meta)
				if (m.name == ":hlNative" || m.name == "hlNative" || m.name == ":native" || m.name == "native"
					|| m.name == ":cNative" || m.name == "cNative" || m.name == ":extern" || m.name == "extern")
					return true;
		for (method in decl.methods)
			if (method.isExtern == true)
				return true;
		return false;
	}

	static function hasParallelMetadata(decl:AstClass):Bool {
		var meta = decl.metadata;
		if (meta != null)
			for (m in meta)
				if (m.name == ":parallel" || m.name == "parallel" || m.name == ":threadSafe" || m.name == "threadSafe")
					return true;
		for (method in decl.methods) {
			var mm = method.metadata;
			if (mm != null)
				for (m in mm)
					if (m.name == ":parallel" || m.name == "parallel")
						return true;
		}
		return false;
	}

	/**
	 * Reuses the validated declarations when only function bodies and field initializers changed. Only what changed is made again:
	 * the declarations whose canonical form `current` holds anew (a module whose canonical declarations were made again), and the
	 * selected functions, which take their current bodies. Everything else, the signature tables included, is shared with this
	 * program, which stays as it was.
	 */
	public function replaceBodies(current:AstProgram, selected:Map<String, Bool>,
			?delta:compiler.semantic.WarmLineage.CanonicalDelta):SemanticProgram {
		var functions = program.functions,
			classes = program.classes,
			abstracts = program.abstracts,
			selectedPositions:Map<Int, Bool> = [],
			changedSignatures:Array<{name:String, fn:AstFunction}> = [],
			nextClassSources = classSources,
			selectedAbstracts = new SymbolMap<Bool>(),
			selectsFunctions = false,
			replacedPositions = new compiler.semantic.WarmLineage.FileDeclarations();
		for (name in selected.keys()) {
			var info = methodInfo.get(name);
			if (info == null)
				selectsFunctions = true;
			else if (declarationPositions().classes.exists(info.ownerSymbol))
				selectedPositions.set(declarationPositions().classes.get(info.ownerSymbol) ?? -1, true);
			else if (declarationPositions().abstracts.exists(info.ownerSymbol))
				selectedAbstracts.set(info.ownerSymbol, true);
		}
		if (selectsFunctions) {
			// The current functions are in the validated program's order too: one not at its position is looked up by name.
			var currentByName:Null<SymbolMap<AstFunction>> = null;
			for (index in 0...program.functions.length) {
				var fn = program.functions[index];
				if (!selected.exists(fn.name))
					continue;
				var replacement:Null<AstFunction> = index < current.functions.length ? current.functions[index] : null;
				if (replacement == null || replacement.name != fn.name) {
					var map = currentByName;
					if (map == null) {
						map = new SymbolMap<AstFunction>();
						for (made in current.functions)
							map.set(SymbolTable.intern(made.name), made);
						currentByName = map;
					}
					var id = SymbolTable.known(fn.name);
					replacement = id.isNone() ? null : map.get(id);
				}
				if (replacement == null)
					continue;
				if (functions == program.functions)
					functions = program.functions.copy();
				var next = withBody(fn, replacement);
				functions[index] = next;
				replacedPositions.functions.push(index);
				changedSignatures.push({name: fn.name, fn: next});
				declarations.declaredTypes.forgetFunction(fn);
			}
		}
		// The current classes are in the validated program's order (`SemanticAssembly`, `InterfaceFieldAccessors.withAccessors`); a
		// class not found at its position is looked up by name.
		var currentClasses:Null<SymbolMap<AstClass>> = null,
			aligned = current.classes.length == program.classes.length;
		function currentClass(index:Int, name:String):Null<AstClass> {
			var candidate = index < current.classes.length ? current.classes[index] : null;
			if (candidate != null && candidate.name == name)
				return candidate;
			aligned = false;
			var map = currentClasses;
			if (map == null) {
				map = new SymbolMap<AstClass>();
				for (decl in current.classes)
					map.set(SymbolTable.intern(decl.name), decl);
				currentClasses = map;
			}
			var id = SymbolTable.known(name);
			return id.isNone() ? null : map.get(id);
		}
		// Where this program is current with the canonical classes, only those assembly replaced and the selected ones can need
		// anything; else every class is looked at.
		var visited:Null<Array<Int>> = null, base = warm.canonicalClasses;
		if (base != null && aligned) {
			var changed:Null<Array<Int>> = base == current.classes ? [] : delta != null && delta.baseClasses == base
				&& delta.classes == current.classes ? delta.changedClasses : null;
			if (changed != null) {
				var positions:Array<Int> = [];
				compiler.semantic.WarmLineage.union(positions, changed,
					[for (position in selectedPositions.keys()) position]);
				visited = positions;
			}
		}
		var visits = visited == null ? program.classes.length : visited.length;
		for (visit in 0...visits) {
			var index = visited == null ? visit : visited[visit];
			// The declaration this one was refreshed from, still at its position, needs nothing unless it is selected.
			var refreshedFrom = index < classSources.length ? classSources[index] : null;
			if (refreshedFrom != null && index < current.classes.length && current.classes[index] == refreshedFrom
				&& !selectedPositions.exists(index))
				continue;
			var decl = program.classes[index],
				replacement = currentClass(index, decl.name);
			if (replacement == null
				|| (sameRefreshedParts(replacement, refreshedFrom) && !selectedPositions.exists(index)))
				continue;
			if (classes == program.classes) {
				classes = program.classes.copy();
				nextClassSources = classSources.copy();
				while (nextClassSources.length < program.classes.length)
					nextClassSources.push(null);
			}
			var methods = withSelectedBodies(decl.name, decl.methods, replacement.methods, selected, changedSignatures,
				null);
			forgetReplaced(decl.methods, methods);
			// Keep validated field types while refreshing source-bearing initializer syntax.
			var fields = withInitializers(decl.fields, replacement.fields);
			for (fieldIndex in 0...decl.fields.length)
				if (fields[fieldIndex] != decl.fields[fieldIndex])
					declarations.declaredTypes.forgetField(decl.fields[fieldIndex]);
			classes[index] = copyClass(decl, methods, fields, replacement.metadata, replacement.span);
			nextClassSources[index] = replacement;
			replacedPositions.classes.push(index);
		}
		if (!selectedAbstracts.isEmpty()) {
			var currentAbstracts = new SymbolMap<AstAbstract>();
			for (decl in current.abstracts)
				currentAbstracts.set(SymbolTable.intern(decl.name), decl);
			abstracts = program.abstracts.copy();
			for (ownerSym in selectedAbstracts.keys()) {
				var index = declarationPositions().abstracts.get(ownerSym)
					?? throw new InternalError('Abstract ${ownerSym.name()} has no position'),
					decl = program.abstracts[index],
					replacement = currentAbstracts.get(ownerSym);
				if (replacement != null) {
					var methods = withSelectedBodies(decl.name, decl.methods, replacement.methods, selected,
						changedSignatures,
						decl.typeParameters);
					forgetReplaced(decl.methods, methods);
					abstracts[index] = copyAbstract(decl, methods);
					replacedPositions.abstracts.push(index);
				}
			}
		}
		var nextProgram:AstProgram = {
			packageName: program.packageName,
			imports: program.imports,
			usings: program.usings,
			aliases: program.aliases,
			enums: current.enums,
			abstracts: abstracts,
			dimensions: program.dimensions,
			interfaces: program.interfaces,
			classes: classes,
			functions: functions
		};
		// The enums are the current program's: those made again are other objects than the ones this program resolved.
		var replacedEnums:Map<String, Bool> = [];
		if (current.enums != program.enums) {
			// Only an enum that is another object at its position is looked up by name.
			var currentEnums:Null<SymbolMap<compiler.syntax.Ast.AstEnum>> = null;
			for (index in 0...program.enums.length) {
				var decl = program.enums[index];
				if (index < current.enums.length && current.enums[index] == decl)
					continue;
				replacedPositions.enums.push(index);
				var map = currentEnums;
				if (map == null) {
					map = new SymbolMap<compiler.syntax.Ast.AstEnum>();
					for (made in current.enums)
						map.set(SymbolTable.intern(made.name), made);
					currentEnums = map;
				}
				var declId = SymbolTable.known(decl.name),
					replacement = declId.isNone() ? null : map.get(declId);
				if (replacement != null && replacement != decl) {
					declarations.declaredTypes.forgetEnum(decl);
					declarations.enums.set(decl.name, replacement);
					replacedEnums.set(decl.name, true);
				}
			}
		}
		for (changed in changedSignatures) {
			var previous = signatures.get(changed.name);
			if (previous != null && previous != changed.fn)
				declarations.declaredTypes.forgetFunction(previous);
		}
		// Only the entries of the changed functions, and the member maps of their owners, are made again.
		var signatureChanges:Map<String, Null<AstFunction>> = [],
			infoChanges:Map<String, Null<SemanticMethodInfo>> = [],
			ownerSignatureChanges = new SymbolMap<Null<Map<String, AstFunction>>>(),
			ownerMethodChanges = new SymbolMap<Null<Map<String, SemanticMethodInfo>>>();
		for (changed in changedSignatures) {
			signatureChanges.set(changed.name, changed.fn);
			var prevInfo = methodInfo.get(changed.name);
			var updatedInfo:Null<SemanticMethodInfo> = prevInfo == null ? null : {
				owner: prevInfo.owner,
				ownerSymbol: prevInfo.ownerSymbol,
				isStatic: prevInfo.isStatic,
				isConstructor: prevInfo.isConstructor,
				qualifiedName: prevInfo.qualifiedName,
				signature: changed.fn
			};
			if (updatedInfo != null)
				infoChanges.set(changed.name, updatedInfo);
			var separator = changed.name.findLast(".");
			if (separator == null)
				continue;
			var owner = changed.name.slice(changed.name.startIndex(), separator),
				ownerSym = updatedInfo != null ? updatedInfo.ownerSymbol : SymbolTable.intern(owner),
				memberName = changed.name.slice(changed.name.indexAfter(separator)),
				members = ownerSignatureChanges.get(ownerSym);
			if (members == null) {
				var shared = signaturesByOwner.get(ownerSym);
				if (shared != null) {
					members = shared.copy();
					ownerSignatureChanges.set(ownerSym, members);
				}
			}
			if (members != null)
				members.set(memberName, changed.fn);
			if (updatedInfo == null)
				continue;
			var methodMembers = ownerMethodChanges.get(ownerSym);
			if (methodMembers == null) {
				var shared = methodsByOwner.get(ownerSym);
				if (shared != null) {
					methodMembers = shared.copy();
					ownerMethodChanges.set(ownerSym, methodMembers);
				}
			}
			if (methodMembers != null)
				methodMembers.set(memberName, updatedInfo);
		}
		var next = new SemanticProgram(nextProgram, declarations, {
			signatures: signatures.updated(signatureChanges),
			methodInfo: methodInfo.updated(infoChanges),
			signaturesByOwner: signaturesByOwner.updated(ownerSignatureChanges),
			methodsByOwner: methodsByOwner.updated(ownerMethodChanges)
		}, relations, lifecycle.restarted(SignatureTyped), {
			declarationMs: 0.0,
			shapeConnectionMs: 0.0,
			signatureTypingMs: 0.0
		}, lifetimeGroups);
		next.classSources = nextClassSources;
		next.written = current;
		next.positions = positions;
		next.replacedEnums = replacedEnums;
		next.parallelSafetyMetadata = parallelSafetyMetadata;
		next.demandDeclarations = demandDeclarations;
		next.hasNativeAnnotations = hasNativeAnnotations;
		next.warm = carriedLineage(current, delta, aligned, replacedPositions, replacedEnums);
		next.enumsByFile = compiler.core.Maps.isEmpty(replacedEnums) ? enumsByFile : null;
		next.enumAbstractsByFile = enumAbstractsByFile;
		next.fastPurityTables = fastPurityTables;
		next.tolerated = tolerated == null ? null : tolerated.copy();
		next.toleratedIn = toleratedIn == null ? null : toleratedIn.copy();
		declarations.tolerateUnresolvedReadOnly = (next.tolerated != null);
		return next;
	}

	/** The lineage of the program `replaceBodies` makes from this one, which replaced the declarations at `replaced`. */
	function carriedLineage(current:AstProgram, delta:Null<compiler.semantic.WarmLineage.CanonicalDelta>,
			alignedClasses:Bool, replaced:compiler.semantic.WarmLineage.FileDeclarations,
			replacedEnums:Map<String, Bool>):compiler.semantic.WarmLineage {
		var next = new compiler.semantic.WarmLineage();
		if (alignedClasses)
			next.canonicalClasses = current.classes;
		if (alignedFunctions(current, delta))
			next.canonicalFunctions = current.functions;
		var headers = warm.typedHeaders;
		if (headers != null) {
			next.typedHeaders = headers;
			var stale:Array<Int> = [];
			compiler.semantic.WarmLineage.union(stale, warm.staleClasses, replaced.classes);
			next.staleClasses = stale;
		}
		var files = warm.functionFiles;
		if (files != null)
			next.functionFiles = files.after(replaced);
		next.nativeBound = warm.nativeBound;
		// A descriptor is made from declarations, which stay what they declare; a replaced one can differ in its doc comment, which
		// a descriptor naming it holds. Annotation values are read from anything they name.
		var descriptors = warm.descriptors;
		if (descriptors != null && hasNativeAnnotations == false) {
			var names = [for (name in replacedEnums.keys()) name];
			for (index in replaced.classes)
				if (program.classes[index].isStruct == true)
					names.push(program.classes[index].name);
			for (index in replaced.abstracts)
				names.push(program.abstracts[index].name);
			if (!compiler.semantic.WarmLineage.describes(descriptors, names))
				next.descriptors = descriptors;
		}
		return next;
	}

	/** Whether this program's module functions are named as `current`'s, position by position. */
	function alignedFunctions(current:AstProgram, delta:Null<compiler.semantic.WarmLineage.CanonicalDelta>):Bool {
		var base = warm.canonicalFunctions;
		if (base != null) {
			if (base == current.functions)
				return true;
			if (delta != null && delta.baseFunctions == base && delta.functions == current.functions) {
				for (index in delta.changedFunctions)
					if (current.functions[index].name != program.functions[index].name)
						return false;
				return true;
			}
		}
		if (current.functions.length != program.functions.length)
			return false;
		for (index in 0...current.functions.length)
			if (current.functions[index].name != program.functions[index].name)
				return false;
		return true;
	}

	/** Forgets what was resolved for each method of `previous` that `next` replaced (`DeclaredTypes.forgetFunction`). */
	function forgetReplaced(previous:Array<AstFunction>, next:Array<AstFunction>):Void
		if (previous != next)
			for (index in 0...previous.length)
				if (next[index] != previous[index])
					declarations.declaredTypes.forgetFunction(previous[index]);

	/**
	 * Whether refreshing a class from `current` gives what refreshing it from `source` gave: the parts a refresh takes are the same
	 * objects. (A class given an implicit constructor is another object in every build, with the same parts.)
	 */
	static function sameRefreshedParts(current:AstClass, source:Null<AstClass>):Bool
		return source != null && current.span == source.span && current.metadata == source.metadata
			&& current.fields == source.fields;

	/**
	 * `methods` with the selected ones of `owner` given their bodies in `current`, each recorded in `changed` as the signature table
	 * holds it (with the owner's type parameters for an abstract's); `methods` itself when none is selected.
	 */
	static function withSelectedBodies(owner:String, methods:Array<AstFunction>, current:Array<AstFunction>,
			selected:Map<String, Bool>, changed:Array<{name:String, fn:AstFunction}>,
			ownerParameters:Null<Array<String>>):Array<AstFunction> {
		var result = methods, currentMethods:Null<SymbolMap<AstFunction>> = null;
		for (index in 0...methods.length) {
			var name = owner + "." + methods[index].name;
			if (!selected.exists(name))
				continue;
			if (currentMethods == null) {
				currentMethods = new SymbolMap<AstFunction>();
				for (method in current)
					currentMethods.set(SymbolTable.intern(method.name), method);
			}
			var methodId = SymbolTable.known(methods[index].name);
			var currentMethod = methodId.isNone() ? null : currentMethods.get(methodId);
			if (currentMethod == null)
				continue;
			if (result == methods)
				result = methods.copy();
			result[index] = withBody(methods[index], currentMethod);
			changed.push({
				name: name,
				fn: ownerParameters == null ? result[index] : withOwnerTypeParameters(result[index], ownerParameters)
			});
		}
		return result;
	}

	/**
	 * `declaration` as this program holds it, with the bodies and initializers it types: a program `replaceBodies` made gives an
	 * edited class its current ones, while the declaration index keeps the declarations it validated, which it shares. A class the
	 * program does not list (one a lazy program registered) is the index's, which has no older copy.
	 */
	public function currentClass(declaration:AstClass):AstClass {
		var id = SymbolTable.known(declaration.name);
		var index = id.isNone() ? null : declarationPositions().classes.get(id);
		return index == null ? declaration : program.classes[index];
	}

	/**
	 * The span the program has for the class, abstract or enum `name`, or null when it declares none: looked up by position, so
	 * that a build asking for a few declarations does not list them all.
	 */
	public function declaredSpan(name:String):Null<compiler.core.Source.SourceSpan> {
		var symbol = SymbolTable.intern(name);
		for (_ in 0...2) {
			var at = declarationPositions();
			var abstractAt = at.abstracts.get(symbol), classAt = at.classes.get(symbol), enumAt = at.enums.get(symbol);
			if (abstractAt != null) {
				if (abstractAt < program.abstracts.length && program.abstracts[abstractAt].name == name)
					return program.abstracts[abstractAt].span;
			} else if (classAt != null) {
				if (classAt < program.classes.length && program.classes[classAt].name == name)
					return program.classes[classAt].span;
			} else if (enumAt != null) {
				if (enumAt < program.enums.length && program.enums[enumAt].name == name)
					return program.enums[enumAt].span;
			} else
				return null;
			// A declaration was listed again at another position: index them again.
			positions = null;
		}
		return null;
	}

	/**
	 * The position of each class, abstract and enum in `program`, which the programs `replaceBodies` makes from this one share.
	 */
	function declarationPositions():DeclarationPositions {
		var known = positions;
		if (known == null) {
			var classes = new SymbolMap<Int>(), abstracts = new SymbolMap<Int>(), enums = new SymbolMap<Int>();
			for (index in 0...program.enums.length)
				enums.set(SymbolTable.intern(program.enums[index].name), index);
			for (index in 0...program.classes.length)
				classes.set(SymbolTable.intern(program.classes[index].name), index);
			for (index in 0...program.abstracts.length)
				abstracts.set(SymbolTable.intern(program.abstracts[index].name), index);
			known = {
				classes: classes,
				abstracts: abstracts,
				enums: enums
			};
			positions = known;
		}
		return known;
	}

	static function withInitializers(fields:Array<compiler.syntax.Ast.AstField>,
			current:Array<compiler.syntax.Ast.AstField>):Array<compiler.syntax.Ast.AstField> {
		var currentByName = new SymbolMap<compiler.syntax.Ast.AstField>();
		for (field in current)
			currentByName.set(SymbolTable.intern(field.name), field);
		return [for (field in fields) {
			var fieldId = SymbolTable.known(field.name);
			var replacement = fieldId.isNone() ? null : currentByName.get(fieldId);
			replacement == null ? field : {
				name: field.name,
				nameSpan: field.nameSpan,
				visibility: field.visibility,
				metadata: replacement.metadata,
				type: field.type,
				initializer: replacement.initializer,
				readAccess: field.readAccess,
				writeAccess: field.writeAccess,
				isStatic: field.isStatic,
				isInline: field.isInline,
				isFinal: field.isFinal,
				span: replacement.span
			};
		}];
	}

	static function copyClass(declaration:AstClass, methods:Array<AstFunction>, fields:Array<AstField>,
			metadata:Array<AstMetadata>, span:SourceSpan):AstClass
		return {
			name: declaration.name,
			nameSpan: declaration.nameSpan,
			visibility: declaration.visibility,
			isStruct: declaration.isStruct,
			isExtern: declaration.isExtern,
			isAbstract: declaration.isAbstract,
			isFinal: declaration.isFinal,
			typeParameters: declaration.typeParameters,
			typeConstraints: declaration.typeConstraints,
			metadata: metadata,
			base: declaration.base,
			interfaces: declaration.interfaces,
			fields: fields,
			methods: methods,
			span: span
		};

	static function copyAbstract(declaration:AstAbstract, methods:Array<AstFunction>):AstAbstract
		return {
			name: declaration.name,
			nameSpan: declaration.nameSpan,
			visibility: declaration.visibility,
			isExtern: declaration.isExtern,
			metadata: declaration.metadata,
			typeParameters: declaration.typeParameters,
			typeConstraints: declaration.typeConstraints,
			conformances: declaration.conformances,
			underlying: declaration.underlying,
			fromTypes: declaration.fromTypes,
			toTypes: declaration.toTypes,
			fields: declaration.fields,
			methods: methods,
			values: declaration.values,
			isRawEnum: declaration.isRawEnum,
			span: declaration.span
		};

	static function withBody(signature:AstFunction, body:AstFunction):AstFunction {
		// Preserve validated declaration attributes (notably inline) when only source syntax changes.
		var arguments:Array<AstArgument> = [for (index in 0...signature.arguments.length) {
			var argument = signature.arguments[index], current = body.arguments[index];
			{
				name: argument.name,
				type: argument.type,
				optional: argument.optional,
				defaultValueSpan: current.defaultValueSpan,
				nameSpan: current.nameSpan,
				defaultValue: current.defaultValue,
				span: current.span,
				metadata: argument.metadata,
				escapesByDefault: argument.escapesByDefault,
				// The body refers to a parameter the compiler made by its identity, which is the current function's.
				local: current.local
			};
		}];
		return AstFunctions.copy(signature, signature.name, signature.isStatic, body.metadata, signature.typeParameters,
			signature.typeConstraints, arguments,
			signature.result, body.body, body.span);
	}

	function new(program:AstProgram, declarations:DeclarationIndex, ?preparedTables:SemanticTables,
			?preparedRelations:TypeRelations, ?preparedLifecycle:DeclarationLifecycle,
			?preparedLifecycleMetrics:SemanticLifecycleMetrics, ?preparedLifetimeGroups:Map<String, String>) {
		this.program = program;
		written = program;
		this.declarations = declarations;
		this.declarationsRevision = declarations.revision;
		lifetimeGroups = preparedLifetimeGroups ?? LifetimeGroups.of(program);
		tolerated = declarations.tolerated;
		toleratedIn = declarations.toleratedIn;
		relations = preparedRelations == null ? new TypeRelations(declarations) : preparedRelations;
		lifecycle = preparedLifecycle == null ? new DeclarationLifecycle(declarations,
			SignatureTyped) : preparedLifecycle;
		lifecycleMetrics = preparedLifecycleMetrics == null ? {
			declarationMs: 0.0, shapeConnectionMs: 0.0, signatureTypingMs: 0.0
		} : preparedLifecycleMetrics;
		if (preparedTables != null) {
			signatures = preparedTables.signatures;
			methodInfo = preparedTables.methodInfo;
			signaturesByOwner = preparedTables.signaturesByOwner;
			methodsByOwner = preparedTables.methodsByOwner;
		} else {
			var functions:Map<String, AstFunction> = [],
				methods:Map<String, SemanticMethodInfo> = [],
				functionsByOwner = new SymbolMap<Map<String, AstFunction>>(),
				infosByOwner = new SymbolMap<Map<String, SemanticMethodInfo>>();
			fillSignatures(program.interfaces, program.classes, program.abstracts, program.functions, functions,
				methods, functionsByOwner, infosByOwner);
			signatures = new OverlayMap(functions);
			methodInfo = new OverlayMap(methods);
			signaturesByOwner = new OverlaySymbolMap(functionsByOwner);
			methodsByOwner = new OverlaySymbolMap(infosByOwner);
		}
		classSources = [];
	}

	/**
	 * The table of function signatures typing resolves calls against: interface, class and abstract methods under their
	 * qualified names, then the program's functions. Purity inference runs over it at typing time, and `SemanticAssembly` infers
	 * the answers typed bodies read (`FactAspect.Purity`) over the same table, so that the two agree.
	 */
	public static function signatureTable(program:AstProgram):Map<String, AstFunction> {
		var signatures:Map<String, AstFunction> = [];
		fillSignatures(program.interfaces, program.classes, program.abstracts, program.functions, signatures, null);
		return signatures;
	}

	static inline function ownerBucket<V>(byOwner:SymbolMap<Map<String, V>>, owner:SymbolId):Map<String, V> {
		var members = byOwner.get(owner);
		if (members == null) {
			members = [];
			byOwner.set(owner, members);
		}
		return members;
	}

	public static function fillSignatures(interfaces:Array<AstInterface>, classes:Array<AstClass>,
			abstracts:Array<AstAbstract>, functions:Array<AstFunction>,
			signatures:Map<String, AstFunction>, methodInfo:Null<Map<String, SemanticMethodInfo>>,
			?signaturesByOwner:SymbolMap<Map<String, AstFunction>>,
			?methodsByOwner:SymbolMap<Map<String, SemanticMethodInfo>>):Void {
		for (decl in interfaces) {
			if (decl.methods.length == 0)
				continue;
			var ownerSymbol = SymbolTable.intern(decl.name),
				sigMembers = signaturesByOwner == null ? null : ownerBucket(signaturesByOwner, ownerSymbol),
				infoMembers = methodsByOwner == null ? null : ownerBucket(methodsByOwner, ownerSymbol);
			for (method in decl.methods) {
				var name = decl.name + "." + method.name;
				signatures.set(name, method);
				if (sigMembers != null)
					sigMembers.set(method.name, method);
				if (methodInfo != null || infoMembers != null) {
					var info:SemanticMethodInfo = {
						owner: decl.name,
						ownerSymbol: ownerSymbol,
						isStatic: false,
						isConstructor: false,
						qualifiedName: name,
						signature: method
					};
					if (methodInfo != null)
						methodInfo.set(name, info);
					if (infoMembers != null)
						infoMembers.set(method.name, info);
				}
			}
		}
		for (decl in classes) {
			if (decl.methods.length == 0)
				continue;
			var ownerSymbol = SymbolTable.intern(decl.name),
				sigMembers = signaturesByOwner == null ? null : ownerBucket(signaturesByOwner, ownerSymbol),
				infoMembers = methodsByOwner == null ? null : ownerBucket(methodsByOwner, ownerSymbol);
			for (method in decl.methods) {
				var name = decl.name + "." + method.name;
				signatures.set(name, method);
				if (sigMembers != null)
					sigMembers.set(method.name, method);
				if (methodInfo != null || infoMembers != null) {
					var info:SemanticMethodInfo = {
						owner: decl.name,
						ownerSymbol: ownerSymbol,
						isStatic: method.isStatic,
						isConstructor: method.name == "new",
						qualifiedName: name,
						signature: method
					};
					if (methodInfo != null)
						methodInfo.set(name, info);
					if (infoMembers != null)
						infoMembers.set(method.name, info);
				}
			}
		}
		for (decl in abstracts) {
			if (decl.methods.length == 0)
				continue;
			var ownerSymbol = SymbolTable.intern(decl.name),
				sigMembers = signaturesByOwner == null ? null : ownerBucket(signaturesByOwner, ownerSymbol),
				infoMembers = methodsByOwner == null ? null : ownerBucket(methodsByOwner, ownerSymbol);
			for (method in decl.methods) {
				var name = decl.name + "." + method.name,
					signature = withOwnerTypeParameters(method, decl.typeParameters);
				signatures.set(name, signature);
				if (sigMembers != null)
					sigMembers.set(method.name, signature);
				if (methodInfo != null || infoMembers != null) {
					var info:SemanticMethodInfo = {
						owner: decl.name,
						ownerSymbol: ownerSymbol,
						isStatic: method.isStatic,
						isConstructor: method.name == "new",
						qualifiedName: name,
						signature: signature
					};
					if (methodInfo != null)
						methodInfo.set(name, info);
					if (infoMembers != null)
						infoMembers.set(method.name, info);
				}
			}
		}
		for (fn in functions) {
			signatures.set(fn.name, fn);
			if (signaturesByOwner != null) {
				var separator = fn.name.findLast(".");
				if (separator != null && separator != fn.name.startIndex()) {
					var owner = fn.name.slice(fn.name.startIndex(), separator),
						members = ownerBucket(signaturesByOwner, SymbolTable.intern(owner));
					members.set(fn.name.slice(fn.name.indexAfter(separator)), fn);
				}
			}
		}
	}

	public static function withOwnerTypeParameters(method:AstFunction, ownerParameters:Array<String>):AstFunction {
		var parameters = ownerParameters.copy(),
			methodParameters = method.typeParameters;
		if (methodParameters != null)
			for (parameter in methodParameters)
				parameters.push(parameter);
		return AstFunctions.withTypeParameters(method, parameters.length == 0 ? null : parameters);
	}
}
