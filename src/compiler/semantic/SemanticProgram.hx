package compiler.semantic;

import compiler.core.InternalError;
import compiler.core.QualifiedName;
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
	public final signatures:Map<String, AstFunction>;
	public final methodInfo:Map<String, SemanticMethodInfo>;

	/** `signatures` and `methodInfo` by owner, then member name (`QualifiedName.byOwner`). */
	public final signaturesByOwner:Map<String, Map<String, AstFunction>>;

	public final signaturesByOwnerId:SymbolMap<Map<String, AstFunction>>;

	public final methodsByOwner:Map<String, Map<String, SemanticMethodInfo>>;

	public final methodsByOwnerId:SymbolMap<Map<String, SemanticMethodInfo>>;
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
		var result = new SemanticProgram(inferred, declarations, null, null, null, lifecycle, {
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
		var result = new SemanticProgram(inferred, declarations, null, null, null, lifecycle, {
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
		fillSignatures(inferred.interfaces, inferred.classes, inferred.abstracts, inferred.functions, signatures,
			methodInfo, signaturesByOwner, signaturesByOwnerId, methodsByOwner, methodsByOwnerId);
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
		var nextSignatures = signatures.copy(),
			nextMethodInfo = methodInfo.copy(),
			nextSignaturesByOwner = signaturesByOwner.copy(),
			nextSignaturesByOwnerId = signaturesByOwnerId.copy(),
			nextMethodsByOwner = methodsByOwner.copy(),
			nextMethodsByOwnerId = methodsByOwnerId.copy();
		for (p in patches) {
			var prev = p.prev, next = p.next, owner = next.name, ownerSym = SymbolTable.intern(owner);
			for (method in prev.methods) {
				var qn = owner + "." + method.name;
				nextSignatures.remove(qn);
				nextMethodInfo.remove(qn);
			}
			if (next.methods.length == 0) {
				nextSignaturesByOwner.remove(owner);
				nextSignaturesByOwnerId.remove(ownerSym);
				nextMethodsByOwner.remove(owner);
				nextMethodsByOwnerId.remove(ownerSym);
			} else {
				var sigMembers:Map<String, AstFunction> = [],
					infoMembers:Map<String, SemanticMethodInfo> = [];
				for (method in next.methods) {
					var qn = owner + "." + method.name;
					nextSignatures.set(qn, method);
					sigMembers.set(method.name, method);
					var info:SemanticMethodInfo = {
						owner: owner,
						ownerSymbol: ownerSym,
						isStatic: method.isStatic,
						isConstructor: method.name == "new",
						qualifiedName: qn,
						signature: method
					};
					nextMethodInfo.set(qn, info);
					infoMembers.set(method.name, info);
				}
				nextSignaturesByOwner.set(owner, sigMembers);
				nextSignaturesByOwnerId.set(ownerSym, sigMembers);
				nextMethodsByOwner.set(owner, infoMembers);
				nextMethodsByOwnerId.set(ownerSym, infoMembers);
			}
		}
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
		var next = new SemanticProgram(nextProgram, declarations, nextSignatures, nextMethodInfo, relations,
			lifecycle.restarted(SignatureTyped), {
				declarationMs: 0.0,
				shapeConnectionMs: 0.0,
				signatureTypingMs: 0.0
			}, nextSignaturesByOwner, nextMethodsByOwner, nextSignaturesByOwnerId, nextMethodsByOwnerId,
			lifetimeGroups);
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
					|| p.prev.methods[i].isOverride != p.next.methods[i].isOverride)
					return false;
		}
		return true;
	}

	/**
	 * Patches a small set of classes in place on this `SemanticProgram` and its `DeclarationIndex` without copying
	 * the program-wide signature/method maps or re-checking unrelated classes. Restores every mutated table on error.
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
		var savedBackups:Array<{
			index:Int,
			prev:AstClass,
			next:AstClass,
			prevSource:Null<AstClass>,
			owner:String,
			ownerSym:SymbolId,
			prevSigMembers:Null<Map<String, AstFunction>>,
			prevInfoMembers:Null<Map<String, SemanticMethodInfo>>
		}> = [];
		var prevDeclRev = declarationsRevision,
			prevParallel = parallelSafetyMetadata,
			prevDemand = demandDeclarations,
			prevNativeAnn = hasNativeAnnotations,
			prevPurityTables = fastPurityTables;
		for (p in patches) {
			var owner = p.prev.name, ownerSym = SymbolTable.intern(owner);
			savedBackups.push({
				index: p.index,
				prev: p.prev,
				next: p.next,
				prevSource: p.index < classSources.length ? classSources[p.index] : null,
				owner: owner,
				ownerSym: ownerSym,
				prevSigMembers: signaturesByOwner.get(owner),
				prevInfoMembers: methodsByOwner.get(owner)
			});
		}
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

		// Mutate program.classes, classSources, and signature tables in place for ONLY the patched classes.
		var methodsUnchanged = sameMethodsAcrossPatches(patches);
		while (classSources.length < program.classes.length)
			classSources.push(null);
		for (p in patches) {
			program.classes[p.index] = p.next;
			classSources[p.index] = p.raw;
			var prev = p.prev, next = p.next, owner = next.name, ownerSym = SymbolTable.intern(owner);
			for (method in prev.methods) {
				var qn = owner + "." + method.name;
				signatures.remove(qn);
				methodInfo.remove(qn);
			}
			if (next.methods.length == 0) {
				signaturesByOwner.remove(owner);
				signaturesByOwnerId.remove(ownerSym);
				methodsByOwner.remove(owner);
				methodsByOwnerId.remove(ownerSym);
			} else {
				var sigMembers:Map<String, AstFunction> = [],
					infoMembers:Map<String, SemanticMethodInfo> = [];
				for (method in next.methods) {
					var qn = owner + "." + method.name;
					signatures.set(qn, method);
					sigMembers.set(method.name, method);
					var info:SemanticMethodInfo = {
						owner: owner,
						ownerSymbol: ownerSym,
						isStatic: method.isStatic,
						isConstructor: method.name == "new",
						qualifiedName: qn,
						signature: method
					};
					methodInfo.set(qn, info);
					infoMembers.set(method.name, info);
				}
				signaturesByOwner.set(owner, sigMembers);
				signaturesByOwnerId.set(ownerSym, sigMembers);
				methodsByOwner.set(owner, infoMembers);
				methodsByOwnerId.set(ownerSym, infoMembers);
			}
		}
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
			for (b in savedBackups) {
				program.classes[b.index] = b.prev;
				if (b.index < classSources.length)
					classSources[b.index] = b.prevSource;
				for (method in b.next.methods) {
					var qn = b.owner + "." + method.name;
					signatures.remove(qn);
					methodInfo.remove(qn);
				}
				var prevSigs = b.prevSigMembers, prevInfos = b.prevInfoMembers;
				if (prevSigs != null) {
					signaturesByOwner.set(b.owner, prevSigs);
					signaturesByOwnerId.set(b.ownerSym, prevSigs);
					for (name => m in prevSigs)
						signatures.set(b.owner + "." + name, m);
				} else {
					signaturesByOwner.remove(b.owner);
					signaturesByOwnerId.remove(b.ownerSym);
				}
				if (prevInfos != null) {
					methodsByOwner.set(b.owner, prevInfos);
					methodsByOwnerId.set(b.ownerSym, prevInfos);
					for (name => info in prevInfos)
						methodInfo.set(b.owner + "." + name, info);
				} else {
					methodsByOwner.remove(b.owner);
					methodsByOwnerId.remove(b.ownerSym);
				}
			}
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
	public function replaceBodies(current:AstProgram, selected:Map<String, Bool>):SemanticProgram {
		var functions = program.functions,
			classes = program.classes,
			abstracts = program.abstracts,
			selectedPositions:Map<Int, Bool> = [],
			changedSignatures:Array<{name:String, fn:AstFunction}> = [],
			nextClassSources = classSources,
			selectedAbstracts = new SymbolMap<Bool>(),
			selectsFunctions = false;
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
			var currentByName = new SymbolMap<AstFunction>();
			for (fn in current.functions)
				currentByName.set(SymbolTable.intern(fn.name), fn);
			functions = [for (fn in program.functions) {
				var fnId = SymbolTable.known(fn.name);
				var replacement = fnId.isNone() ? null : currentByName.get(fnId);
				if (selected.exists(fn.name) && replacement != null) {
					var next = withBody(fn, replacement);
					changedSignatures.push({name: fn.name, fn: next});
					declarations.declaredTypes.forgetFunction(fn);
					next;
				} else fn;
			}];
		}
		// The current classes are in the validated program's order (`SemanticAssembly`, `InterfaceFieldAccessors.withAccessors`); a
		// class not found at its position is looked up by name.
		var currentClasses:Null<SymbolMap<AstClass>> = null;
		function currentClass(index:Int, name:String):Null<AstClass> {
			var candidate = index < current.classes.length ? current.classes[index] : null;
			if (candidate != null && candidate.name == name)
				return candidate;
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
		for (index in 0...program.classes.length) {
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
				nextClassSources = [
					for (position in 0...program.classes.length)
						position < classSources.length ? classSources[position] : null
				];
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
			var currentEnums = new SymbolMap<compiler.syntax.Ast.AstEnum>();
			for (decl in current.enums)
				currentEnums.set(SymbolTable.intern(decl.name), decl);
			for (decl in program.enums) {
				var declId = SymbolTable.known(decl.name),
					replacement = declId.isNone() ? null : currentEnums.get(declId);
				if (replacement != null && replacement != decl) {
					declarations.declaredTypes.forgetEnum(decl);
					declarations.enums.set(decl.name, replacement);
					replacedEnums.set(decl.name, true);
				}
			}
		}
		var nextSignatures = signatures,
			nextMethodInfo = methodInfo,
			nextSignaturesByOwner = signaturesByOwner,
			nextSignaturesByOwnerId = signaturesByOwnerId,
			nextMethodsByOwner = methodsByOwner,
			nextMethodsByOwnerId = methodsByOwnerId;
		for (changed in changedSignatures) {
			var previous = signatures.get(changed.name);
			if (previous != null && previous != changed.fn)
				declarations.declaredTypes.forgetFunction(previous);
		}
		if (changedSignatures.length > 0) {
			nextSignatures = signatures.copy();
			nextMethodInfo = methodInfo.copy();
			nextSignaturesByOwner = signaturesByOwner.copy();
			nextSignaturesByOwnerId = signaturesByOwnerId.copy();
			nextMethodsByOwner = methodsByOwner.copy();
			nextMethodsByOwnerId = methodsByOwnerId.copy();
			var copiedSigOwners = new SymbolMap<Bool>(),
				copiedMethodOwners = new SymbolMap<Bool>();
			for (changed in changedSignatures) {
				nextSignatures.set(changed.name, changed.fn);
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
					nextMethodInfo.set(changed.name, updatedInfo);
				var separator = changed.name.findLast(".");
				if (separator == null)
					continue;
				var owner = changed.name.slice(changed.name.startIndex(), separator),
					ownerSym = updatedInfo != null ? updatedInfo.ownerSymbol : SymbolTable.intern(owner),
					memberName = changed.name.slice(changed.name.indexAfter(separator)),
					members = nextSignaturesByOwnerId.get(ownerSym);
				if (members != null) {
					if (!copiedSigOwners.exists(ownerSym)) {
						members = members.copy();
						nextSignaturesByOwner.set(owner, members);
						nextSignaturesByOwnerId.set(ownerSym, members);
						copiedSigOwners.set(ownerSym, true);
					}
					members.set(memberName, changed.fn);
				}
				if (updatedInfo != null) {
					var methodMembers = nextMethodsByOwnerId.get(ownerSym);
					if (methodMembers != null) {
						if (!copiedMethodOwners.exists(ownerSym)) {
							methodMembers = methodMembers.copy();
							nextMethodsByOwner.set(owner, methodMembers);
							nextMethodsByOwnerId.set(ownerSym, methodMembers);
							copiedMethodOwners.set(ownerSym, true);
						}
						methodMembers.set(memberName, updatedInfo);
					}
				}
			}
		}
		var next = new SemanticProgram(nextProgram, declarations, nextSignatures, nextMethodInfo, relations,
			lifecycle.restarted(SignatureTyped), {
				declarationMs: 0.0,
				shapeConnectionMs: 0.0,
				signatureTypingMs: 0.0
			}, nextSignaturesByOwner, nextMethodsByOwner, nextSignaturesByOwnerId, nextMethodsByOwnerId,
			lifetimeGroups);
		next.classSources = nextClassSources;
		next.written = current;
		next.positions = positions;
		next.replacedEnums = replacedEnums;
		next.parallelSafetyMetadata = parallelSafetyMetadata;
		next.demandDeclarations = demandDeclarations;
		next.hasNativeAnnotations = hasNativeAnnotations;
		next.enumsByFile = compiler.core.Maps.isEmpty(replacedEnums) ? enumsByFile : null;
		next.enumAbstractsByFile = enumAbstractsByFile;
		next.fastPurityTables = fastPurityTables;
		next.tolerated = tolerated == null ? null : tolerated.copy();
		next.toleratedIn = toleratedIn == null ? null : toleratedIn.copy();
		declarations.tolerateUnresolvedReadOnly = (next.tolerated != null);
		return next;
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

	function new(program:AstProgram, declarations:DeclarationIndex,
			?preparedSignatures:Map<String, AstFunction>,
			?preparedMethodInfo:Map<String, SemanticMethodInfo>, ?preparedRelations:TypeRelations,
			?preparedLifecycle:DeclarationLifecycle,
			?preparedLifecycleMetrics:SemanticLifecycleMetrics,
			?preparedSignaturesByOwner:Map<String, Map<String, AstFunction>>,
			?preparedMethodsByOwner:Map<String, Map<String, SemanticMethodInfo>>,
			?preparedSignaturesByOwnerId:SymbolMap<Map<String, AstFunction>>,
			?preparedMethodsByOwnerId:SymbolMap<Map<String, SemanticMethodInfo>>,
			?preparedLifetimeGroups:Map<String, String>) {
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
		if (preparedSignatures != null && preparedMethodInfo != null) {
			signatures = preparedSignatures;
			methodInfo = preparedMethodInfo;
			signaturesByOwner = preparedSignaturesByOwner == null
				? QualifiedName.byOwner(signatures) : preparedSignaturesByOwner;
			methodsByOwner = preparedMethodsByOwner == null
				? QualifiedName.byOwner(methodInfo) : preparedMethodsByOwner;
			signaturesByOwnerId = preparedSignaturesByOwnerId == null
				? indexByOwnerId(signaturesByOwner) : preparedSignaturesByOwnerId;
			methodsByOwnerId = preparedMethodsByOwnerId == null
				? indexByOwnerId(methodsByOwner) : preparedMethodsByOwnerId;
		} else {
			signatures = [];
			methodInfo = [];
			signaturesByOwner = [];
			signaturesByOwnerId = new SymbolMap();
			methodsByOwner = [];
			methodsByOwnerId = new SymbolMap();
			fillSignatures(program.interfaces, program.classes, program.abstracts, program.functions, signatures,
				methodInfo, signaturesByOwner, signaturesByOwnerId, methodsByOwner, methodsByOwnerId);
		}
		classSources = [];
	}

	static function indexByOwnerId<V>(byOwner:Map<String, Map<String, V>>):SymbolMap<Map<String, V>> {
		var result = new SymbolMap<Map<String, V>>();
		for (owner => members in byOwner)
			result.set(SymbolTable.intern(owner), members);
		return result;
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

	static inline function ownerBucket<V>(byOwner:Map<String, Map<String, V>>,
			byOwnerId:Null<SymbolMap<Map<String, V>>>, owner:String, ownerSymbol:SymbolId):Map<String, V> {
		var members = byOwner.get(owner);
		if (members == null) {
			members = [];
			byOwner.set(owner, members);
			if (byOwnerId != null)
				byOwnerId.set(ownerSymbol, members);
		}
		return members;
	}

	public static function fillSignatures(interfaces:Array<AstInterface>, classes:Array<AstClass>,
			abstracts:Array<AstAbstract>, functions:Array<AstFunction>,
			signatures:Map<String, AstFunction>, methodInfo:Null<Map<String, SemanticMethodInfo>>,
			?signaturesByOwner:Map<String, Map<String, AstFunction>>,
			?signaturesByOwnerId:SymbolMap<Map<String, AstFunction>>,
			?methodsByOwner:Map<String, Map<String, SemanticMethodInfo>>,
			?methodsByOwnerId:SymbolMap<Map<String, SemanticMethodInfo>>):Void {
		for (decl in interfaces) {
			if (decl.methods.length == 0)
				continue;
			var ownerSymbol = SymbolTable.intern(decl.name),
				sigMembers = signaturesByOwner == null ? null : ownerBucket(signaturesByOwner, signaturesByOwnerId,
					decl.name, ownerSymbol),
				infoMembers = methodsByOwner == null ? null : ownerBucket(methodsByOwner, methodsByOwnerId, decl.name,
					ownerSymbol);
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
				sigMembers = signaturesByOwner == null ? null : ownerBucket(signaturesByOwner, signaturesByOwnerId,
					decl.name, ownerSymbol),
				infoMembers = methodsByOwner == null ? null : ownerBucket(methodsByOwner, methodsByOwnerId, decl.name,
					ownerSymbol);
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
				sigMembers = signaturesByOwner == null ? null : ownerBucket(signaturesByOwner, signaturesByOwnerId,
					decl.name, ownerSymbol),
				infoMembers = methodsByOwner == null ? null : ownerBucket(methodsByOwner, methodsByOwnerId, decl.name,
					ownerSymbol);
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
						members = ownerBucket(signaturesByOwner, signaturesByOwnerId, owner,
							SymbolTable.intern(owner));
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
