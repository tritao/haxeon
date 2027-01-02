package compiler.types.typing;

import compiler.semantic.UnitKind;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.semantic.LambdaName;
import compiler.syntax.Ast.AstArgument;
import compiler.core.Diagnostic;
import compiler.core.InternalError;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.runtime.RuntimeType;
import compiler.syntax.Ast.AstFunction;
import compiler.types.analysis.ClosureConversion;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedNativeLayout;
import compiler.core.Source.SourceSpan;
import compiler.types.analysis.Scope;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationPrints;
import compiler.semantic.DeclarationTable;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.OverlaySymbolMap;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.types.typing.keypaths.KeyPathTyping.KeyPathDefinition;
import compiler.types.typing.enums.EnumRuntimeRepresentations;
import compiler.types.typing.keypaths.KeyPathState;
import std.collections.ReadonlyArray;

/** Per-class side-effect delta captured by a parallel worker and merged in exact declaration order. */
typedef ClassBodyDelta = {
	final anonymousTypes:Null<Array<{name:String, fields:Array<compiler.types.Type.AnonymousField>}>>;
	final sharedOutputs:Null<Array<{name:String, output:TypingOutput}>>;
	final typedUnits:Null<Array<String>>;
	final ownerDelta:Null<{
		owners:Array<compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation>,
		aliases:Array<{key:String, name:String}>
	}>;
	final keyPathDelta:Null<{
		definitions:Array<{name:String, definition:KeyPathDefinition}>,
		parameters:Array<{specialization:String, constants:Map<String, String>}>
	}>;
	final recoveredErrors:Null<Array<Diagnostic>>;
	final nullSafetyFindings:Null<Array<Diagnostic>>;
	final workerReads:Null<compiler.semantic.DeclarationReads>;
	final workerFactMap:Null<Array<Int>>;
	final unitReads:Null<Array<{unit:String, ids:Array<Int>, checkOnly:Bool}>>;
	final standaloneUnits:Null<Array<String>>;
	final programUnits:Null<Array<String>>;

	/** The lint facts the worker recorded outside its units (a generic body checked alone), when it records each unit's. */
	final lintFacts:Null<compiler.types.typing.UnitRecords.UnitLintFacts>;

	/** What an editor's analysis keeps besides (`EditorDelta`), or null in a build. */
	final editor:Null<EditorDelta>;
}

/** What an editor's analysis keeps of the bodies a worker typed: the lists of the worker's session of the same names. */
typedef EditorDelta = {
	final tolerated:Array<Diagnostic>;
	final toleratedIn:Array<Null<String>>;
	final checkedBodies:Array<compiler.types.typing.TypingMetrics.CheckedBody>;
	final memberBodies:Array<{unit:String, name:String}>;
	final failedBodies:Array<FailedBody>;
	final standIns:Array<String>;
	final leavesOutBodies:Bool;
}

/** A body whose typing failed (`TypingSession.recordFailedBody`), and how `session`, which typed it, types it as far as it types. */
typedef FailedBody = {
	final name:String;
	final session:TypingSession;
	final retype:() -> compiler.types.TypedAst.TypedFunction;
}

/** Where typing stood before a body: see `TypingSession.checkpoint`. */
struct TypingCheckpoint {
	public final contexts:Int;

	/** How many units were recording their reads (`DeclarationReads.depth`). */
	public final reads:Int;
	public final outputs:Int;
	public final output:TypingOutput;
	public final defaultArgumentDepth:Int;
	public final monomorphs:Int;
	public final lintFacts:compiler.types.typing.UnitRecords.LintFactCounts;
	/** The body being typed, if any, and its counters, which typing that stops part way leaves raised. */
	public final context:Null<TypingContext>;
	public final loopDepth:Int;
	public final privateAccessDepth:Int;
	public final nullSafetyOffDepth:Int;
	public final unsafeDepth:Int;
	public final generatedDepth:Int;
	public final structureSwitches:Int;
	public final nullSafetyFindings:Int;
}

/**
 * The typing state of one compilation: an immutable program-wide environment (`env:ProgramTypeEnv`) shared across all
 * bodies and parallel workers, paired with per-session read-tracking overlays (`declarations`, `relations`, `signatures`,
 * `classDecls`, `interfaceDecls`, `enumDecls`, `enumAbstractDecls`) and per-body mutable typing state (the body context
 * stack, type variables, and the unit/program outputs merged in declaration order).
 */
class TypingSession implements compiler.types.analysis.PurityInference.PurityNames {
	/** Immutable program-wide type environment shared across the main session and all parallel worker sessions. */
	public final env:ProgramTypeEnv;

	/** The program's functions by name (`SemanticProgram.signatures`): a lookup reads the function's signature. */
	public var signatures = new DeclarationTable<AstFunction>(FactAspect.Signature, FactAspect.Signature,
		DeclarationPrints.KIND_FUNCTIONS);

	/**
	 * `signatures` and `methodInfo` by owner, then member name, as the program bound last has them; a lookup of a member reads its
	 * signature (`readSignature`).
	 */
	public var signaturesByOwner(get, never):OverlaySymbolMap<Map<String, AstFunction>>;

	inline function get_signaturesByOwner():OverlaySymbolMap<Map<String, AstFunction>>
		return env.signaturesByOwner;

	public var methodsByOwner(get, never):OverlaySymbolMap<Map<String, SemanticMethodInfo>>;

	inline function get_methodsByOwner():OverlaySymbolMap<Map<String, SemanticMethodInfo>>
		return env.methodsByOwner;

	/**
	 * `name` with a typedef owner replaced by the class or abstract it names (`Alias.make` is `Real.make`), as Haxe reaches
	 * a type's statics through a typedef of it, which statics take no type arguments from; a function the program declares
	 * under `name` itself, as a module function beside the typedef, keeps the name.
	 */
	public function staticReference(name:String):String {
		var resolution = names(), known = resolution.staticReference(name);
		if (known != null)
			return known;
		var resolved = resolveStaticReference(name);
		resolution.setStaticReference(name, resolved);
		return resolved;
	}

	function resolveStaticReference(name:String):String {
		if (hasSignature(name) || externals.exists(name))
			return name;
		var qualifier = compiler.core.QualifiedName.parentOrEmpty(name);
		if (qualifier.isEmpty())
			return name;
		var alias = declarations.aliases.get(qualifier);
		if (alias == null)
			return name;
		// A placeholder alias (`typedef Missing = Dynamic`) must not rewrite to `"Dynamic.member"`, which would be
		// indistinguishable from user-written `Dynamic`.
		if (compiler.types.DeclarationIndex.isPlaceholderAliasDecl(alias))
			return name;
		var target = switch alias.type {
			case NamedType(type) | AppliedType(type, _): type;
			case _: null;
		};
		// An enum's constructors take its type arguments, which a typedef can fix: `enumQualifierType` reaches them with those.
		if (target == null || declarations.enums.exists(target))
			return name;
		return staticReference(target + "." + compiler.core.QualifiedName.last(name));
	}

	/** What the program knows of method `name`, or null: a read of its signature. */
	public inline function methodInfoOf(name:String):Null<SemanticMethodInfo>
		return env.methodInfoOf(name, signatures, reads());

	/**
	 * The enum `enumName`, for code that names its constructor `caseName` alone: a read of the enum's shape and of that constructor
	 * (its index and parameters), not of the enum's other constructors.
	 */
	public function enumConstructorDeclaration(enumName:String, caseName:String):compiler.syntax.Ast.AstEnum {
		var declaration = enumDecls.header(enumName), recorder = reads();
		if (declaration == null)
			throw new InternalError('Missing enum "$enumName"');
		if (recorder != null)
			recorder.readMember(FactAspect.Case, enumName, caseName);
		return declaration;
	}

	/** `enumConstructorDeclaration` keyed by pre-interned `DeclarationId`. */
	public function enumConstructorDeclarationById(enumId:DeclarationId, caseName:String):compiler.syntax.Ast.AstEnum {
		var declaration = enumDecls.headerById(enumId.symbol), recorder = reads();
		if (declaration == null)
			throw new InternalError('Missing enum "${enumId.name}"');
		if (recorder != null)
			recorder.readMemberBySymbol(FactAspect.Case, enumId.symbol, caseName);
		return declaration;
	}

	/** Records that the unit being typed read `aspect` of member `member` of `owner`. */
	public function readMember(aspect:FactAspect, owner:String, member:String):Void {
		var recorder = reads();
		if (recorder != null)
			recorder.readMember(aspect, owner, member);
	}

	/** `readMember` keyed by pre-interned owner `SymbolId`. */
	public function readMemberBySymbol(aspect:FactAspect, owner:compiler.core.Symbol.SymbolId, member:String):Void {
		var recorder = reads();
		if (recorder != null)
			recorder.readMemberBySymbol(aspect, owner, member);
	}

	/** `readMember` keyed by pre-interned `DeclarationId`. */
	public inline function readMemberById(aspect:FactAspect, owner:DeclarationId, member:String):Void
		readMemberBySymbol(aspect, owner.symbol, member);

	/** A single field lookup reads the class header and the name even on a miss, so a new field
	 * shadowing an inherited one changes the answer. Whole-class operations still read Members. */
	public function classForField(owner:DeclarationId, name:String):Null<compiler.syntax.Ast.AstClass> {
		readMemberById(FactAspect.ClassField, owner, name);
		return classDecls.headerById(owner.symbol);
	}

	/** Records that the unit being typed read the signature of `name`, as a lookup of the signature table reads it. */
	public function readSignature(name:String):Void {
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.Signature, name);
	}

	/** Records that the unit being typed read the body of `name`. */
	public function readBody(name:String):Void {
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.Body, name);
	}

	/** Representation analysis uses a generic owner's method syntax without copying code. */
	public function readOwnerBody(name:String):Void {
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.OwnerBody, name);
	}

	/** The program's static extensions (`StaticExtensions`), from the program bound last. */
	public var staticExtensions(get, never):compiler.semantic.StaticExtensionTable;

	inline function get_staticExtensions():compiler.semantic.StaticExtensionTable
		return env.staticExtensions;

	/** Per-file in-scope unit-bearing `abstract(Float)` types (`UnitScopeTable`). */
	public var unitScopes(get, never):compiler.semantic.UnitScopeTable;

	inline function get_unitScopes():compiler.semantic.UnitScopeTable
		return env.unitScopes;

	public var externals(get, never):Map<String, {arguments:Array<CompilerType>, result:CompilerType}>;

	inline function get_externals():Map<String, {arguments:Array<CompilerType>, result:CompilerType}>
		return env.externals;

	/** Which types are borrowed views, and the check of what bodies do with them. */
	public var borrowedViews(default, null):compiler.types.analysis.BorrowedViews;

	public var classDecls:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstClass>;
	public var interfaceDecls:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstInterface>;
	public var enumDecls:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstEnum>;

	var _enumRepresentations:Null<EnumRuntimeRepresentations> = null;
	public var enumRepresentations(get, never):EnumRuntimeRepresentations;
	inline function get_enumRepresentations():EnumRuntimeRepresentations
		return requireInitialized(_enumRepresentations, "enumRepresentations");
	public var enumAbstractDecls:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstAbstract>;

	/**
	 * The enum abstract a source name denotes, directly or through typedefs, or null. Every lookup of an enum abstract by a
	 * name written in source goes through this, so `typedef K = E;` reaches E's values, statics and conversions as E does.
	 */
	public function enumAbstractName(name:String):Null<String> {
		var resolution = names();
		if (resolution.knowsEnumAbstract(name))
			return resolution.enumAbstract(name);
		var qualified = declarations.enumAbstractQualifier(name),
			resolved = qualified != null && enumAbstractDecls.exists(qualified) ? qualified : null;
		resolution.setEnumAbstract(name, resolved);
		return resolved;
	}

	/** Answers to name lookups found in the frame recording now (`NameResolution`). */
	final resolvedNames = new NameResolution();

	function names():NameResolution {
		var recorder = unitRecorder();
		resolvedNames.enter(recorder == null ? 0 : recorder.frameStamp);
		return resolvedNames;
	}

	/** Cached per-frame signature lookup (`signatures.get(name)`): records at most one query read per name per frame. */
	public function signatureOf(name:String):Null<AstFunction> {
		var resolution = names();
		var bits = resolution.flagsOf(name);
		if ((bits & NameResolution.KNOWN_SIGNATURE) != 0)
			return (bits & NameResolution.IS_SIGNATURE) != 0 ? resolution.cachedSignature(name) : null;
		var fn = signatures.get(name);
		resolution.setSignature(name, fn);
		return fn;
	}

	/** Cached per-frame signature presence (`signatures.exists(name)`). */
	public inline function hasSignature(name:String):Bool
		return signatureOf(name) != null;

	/** Cached per-frame class presence (`classDecls.exists(name)`). */
	public function hasClass(name:String):Bool {
		var resolution = names();
		var bits = resolution.flagsOf(name);
		if ((bits & NameResolution.KNOWN_CLASS) != 0)
			return (bits & NameResolution.IS_CLASS) != 0;
		var found = classDecls.exists(name);
		resolution.setFlag(name, NameResolution.KNOWN_CLASS, NameResolution.IS_CLASS, found);
		return found;
	}

	/**
	 * Cached per-frame presence of the storage class of the static variables of `name`, an abstract or enum (`TypeStatics`): what
	 * `hasClass` says of `TypeStatics.storageName(name)`, asked of nearly every name in an expression, without making that name.
	 */
	public function hasStatics(name:String):Bool {
		var resolution = names();
		var bits = resolution.flagsOf(name);
		if ((bits & NameResolution.KNOWN_STATICS) != 0)
			return (bits & NameResolution.HAS_STATICS) != 0;
		var found = hasClass(compiler.semantic.TypeStatics.storageName(name));
		resolution.setFlag(name, NameResolution.KNOWN_STATICS, NameResolution.HAS_STATICS, found);
		return found;
	}

	/** Cached per-frame enum presence (`enumDecls.exists(name)`). */
	public function hasEnum(name:String):Bool {
		var resolution = names();
		var bits = resolution.flagsOf(name);
		if ((bits & NameResolution.KNOWN_ENUM) != 0)
			return (bits & NameResolution.IS_ENUM) != 0;
		var found = enumDecls.exists(name);
		resolution.setFlag(name, NameResolution.KNOWN_ENUM, NameResolution.IS_ENUM, found);
		return found;
	}

	/** Cached per-frame interface presence (`interfaceDecls.exists(name)`). */
	public function hasInterface(name:String):Bool {
		var resolution = names();
		var bits = resolution.flagsOf(name);
		if ((bits & NameResolution.KNOWN_INTERFACE) != 0)
			return (bits & NameResolution.IS_INTERFACE) != 0;
		var found = interfaceDecls.exists(name);
		resolution.setFlag(name, NameResolution.KNOWN_INTERFACE, NameResolution.IS_INTERFACE, found);
		return found;
	}
	public var declarations:DeclarationIndex;

	/** The declaration types of the program bound last (`bindSemantic`), which `declarations.types` answers with. */
	public var types(default, null):Null<DeclarationTypeTable> = null;

	public var relations:TypeRelations;

	/**
	 * The program's output: the bodies' outputs merged in declaration order, and what typing outside any unit produces. See
	 * `TypingOutput`.
	 */
	public final programOutput = new TypingOutput(false, 1);

	/** Where typing writes now: the output of the unit being typed, or the program's. */
	public var output(default, null):TypingOutput;

	final outputs:Array<TypingOutput> = [];

	/** The outputs of the shared units typed in a unit, by name, until they are merged. */
	final sharedOutputs:Map<String, TypingOutput> = [];

	final mergedUnits:Map<String, Bool> = [];

	/**
	 * Whether the bodies typed for their errors alone are kept (`checkedBodies`), with their lint facts: for the editor, which
	 * indexes them, and lint, which reads them, as they read the program's bodies.
	 */
	public var keepsCheckedBodies = false;

	/**
	 * Whether each unit's lint facts are kept with its module (`ModuleUnit.lintFacts`), for a build that keeps a session: those of
	 * the bodies checked alone are kept, as `keepsCheckedBodies` keeps them, each as the unit checked, which is what its module
	 * keeps.
	 */
	public var recordsUnitLintFacts = false;

	/**
	 * Whether a body whose typing fails is typed again, as far as it types, for the editor to index (`typePartialBodies`): for the
	 * analyses that index what typing found, as `keepsCheckedBodies` is.
	 */
	public var keepsPartialBodies = false;

	/** The bodies whose typing failed (`recordFailedBody`), by name, each with how to type it again as far as it types. */
	final failedBodies:Array<FailedBody> = [];

	/** The functions whose bodies failed and which have their signature in the typed program (`standIn`), by name. */
	public final standIns:Map<String, Bool> = [];

	/** Whether a body failed and nothing stands in for it, so the typed program is not whole. */
	public var leavesOutBodies = false;

	/** Whether signatures stand in for failed bodies although nothing is tolerated (`TypingRequest.keepsFailedBodies`). */
	public var keepsFailedBodies = false;

	/** Whether the typed program is whole when bodies fail (`standIn`), as far as none was left out. */
	public function standsIn():Bool
		return (keepsFailedBodies || declarations.tolerated != null) && !leavesOutBodies;

	/**
	 * What stands for the body of `name` that failed: the function's `signature`, in an editor's analysis, which makes no code
	 * (`keepsFailedBodies`, or one that goes on past what is unknown, `DeclarationIndex.tolerated`). The program is whole with it, so the analysis can keep what
	 * it typed. Null in any other typing, and for a signature that does not type: the body is left out.
	 */
	public function standIn(name:String,
			signature:() -> compiler.types.TypedAst.TypedFunction):Null<compiler.types.TypedAst.TypedFunction> {
		if (keepsFailedBodies || declarations.tolerated != null) {
			var mark = checkpoint();
			try {
				var made = signature();
				standIns.set(name, true);
				return made;
			} catch (_:CompileError)
				rewind(mark);
		}
		leavesOutBodies = true;
		return null;
	}

	/** The checked bodies kept so far (`keepChecked`); `takeCheckedBodies` adds the abstracts' members nothing called. */
	final checkedBodies:Array<compiler.types.typing.TypingMetrics.CheckedBody> = [];

	/** The shared units of the non-generic abstracts' members typed for their errors (`GenericInstantiation.typeMemberBody`), by unit. */
	final memberBodies:Array<{unit:String, name:String}> = [];

	/**
	 * Keeps `typed`, checked as `unit` into `output`, and the lambdas written in it, when checked bodies are kept, with the lint
	 * facts `output` recorded, when checked bodies or each unit's facts are kept (`recordsUnitLintFacts`).
	 */
	public function keepChecked(unit:String, ownerKind:compiler.types.Type.NominalKind,
			typed:Null<compiler.types.TypedAst.TypedFunction>,
			output:TypingOutput):Void {
		if (!keepsCheckedBodies && !recordsUnitLintFacts)
			return;
		// The output is the body's alone, so each lambda it made is written in the body.
		var lambdas:Array<compiler.types.TypedAst.TypedFunction> = [];
		for (index in 0...output.closureConversion.generatedFunctionCount()) {
			var made = output.closureConversion.generatedFunction(index);
			if (made.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda)
				lambdas.push(made);
		}
		if (keepsCheckedBodies) {
			if (typed != null) {
				var typedFn:compiler.types.TypedAst.TypedFunction = typed;
				checkedBodies.push({unit: unit, ownerKind: ownerKind, typed: typedFn});
			}
			for (made in lambdas)
				checkedBodies.push({unit: unit, ownerKind: ownerKind, typed: made});
		}
		if (!recordsUnitLintFacts) {
			output.records.mergeLintFactsInto(programOutput.records);
			return;
		}
		output.records.mergeRenamedLintFactsInto(programOutput.records, _ -> unit);
	}

	/** Records that the member `unit` of a non-generic abstract was typed as the shared unit `name`, merged only if code calls it. */
	public function recordMemberBody(unit:String, name:String):Void
		if (keepsCheckedBodies || recordsUnitLintFacts)
			memberBodies.push({unit: unit, name: name});

	/**
	 * The checked bodies kept, with each abstract member nothing called, which is checked by being typed: call once, when no more
	 * code can call one.
	 */
	public function takeCheckedBodies():Array<compiler.types.typing.TypingMetrics.CheckedBody> {
		for (member in memberBodies) {
			var output = mergedUnits.exists(member.name) ? null : sharedOutputs.get(member.name);
			if (output == null)
				continue;
			var typed = null;
			for (index in 0...output.closureConversion.generatedFunctionCount())
				if (output.closureConversion.generatedFunction(index).name == member.name)
					typed = output.closureConversion.generatedFunction(index);
			keepChecked(member.unit, Class, typed, output);
		}
		memberBodies.truncate(0);
		var taken = checkedBodies.copy();
		checkedBodies.truncate(0);
		return taken;
	}

	/** Closure conversion for the unit being typed. */
	public var closureConversion(get, never):ClosureConversion;

	inline function get_closureConversion():ClosureConversion
		return output.closureConversion;

	/** Starts typing a unit (a function body, or a class's fields and initializers) into its own output. */
	public function beginUnit():TypingOutput
		return pushUnit(new TypingOutput(false, bodyContexts.length));

	/** Starts typing a unit into an existing empty `TypingOutput`, avoiding repeated allocations for empty methods. */
	public function beginUnitWith(unit:TypingOutput):TypingOutput
		return pushUnit(unit);

	/**
	 * Starts typing what is typed for its errors alone, into an output the caller drops (`endUnit`): shared, so nothing in it is
	 * attributed to a unit and the structures it meets wait for a merge that never comes. A shared unit or a declaration's unit it
	 * types is the program's, as anywhere else.
	 */
	public function beginDroppedUnit():TypingOutput
		return pushUnit(new TypingOutput(true, bodyContexts.length < 2 ? 2 : bodyContexts.length));

	/**
	 * Types `unit` for its errors alone with `type`, into an output it returns for the caller to drop (`beginDroppedUnit`): a body
	 * no code is made from. What it reads is recorded as a unit typed for its errors alone (`DeclarationReads.checkOnly`).
	 */
	public function typeCheckUnit<T>(unit:String, type:() -> T):{typed:T, output:TypingOutput} {
		var output = beginDroppedUnit(), recording = beginReads(unit, true);
		if (recording)
			sharedReadDepths.push(bodyContexts.length);
		try {
			var typed = type();
			endSharedReads(recording);
			endUnit(output);
			return {typed: typed, output: output};
		} catch (error:Exception) {
			endSharedReads(recording);
			endUnit(output);
			throw error;
		}
	}

	/**
	 * Records the reads of `unit`, typed for its errors alone (`DeclarationReads.checkOnly`) as the generic body that read `read`
	 * (`GenericBody.reads`): what it is made from, and what the body's typing read.
	 */
	public function recordCheckUnit(unit:String, read:Array<Int>):Void
		if (beginReads(unit, true)) {
			replayReads(read);
			var recorder = unitRecorder();
			if (recorder != null)
				recorder.end();
		}

	function pushUnit(unit:TypingOutput):TypingOutput {
		outputs.push(output);
		output = unit;
		return unit;
	}

	public function endUnit(unit:TypingOutput):Void {
		if (output != unit)
			throw new InternalError("Typing outputs must be left in stack order");
		var previous = outputs.pop();
		if (previous == null)
			throw new InternalError("Typing output stack underflow");
		output = previous;
	}

	/**
	 * Records that the code being typed uses the shared unit `name`: a generic function specialization, an inline constant. What
	 * the shared unit read is read through it (`FactAspect.Unit`).
	 */
	public function useSharedUnit(name:String):Void {
		var recorder = unitRecorder();
		if (recorder != null)
			recorder.read(FactAspect.Unit, name);
		if (output != programOutput) {
			output.recordUse(name, bodyContexts.length < 2 ? null : anonymousUnit());
			return;
		}
		// Code typed into the program's output (a helper) is the first user of a shared unit only a dropped unit used (a checked
		// body's call): the unit is merged here.
		var shared = mergedUnits.exists(name) ? null : sharedOutputs.get(name);
		if (shared == null)
			return;
		mergedUnits.set(name, true);
		shared.mergeInto(programOutput, sharedOutputs, mergedUnits, null);
		for (uses in programOutput.takePendingStructures())
			uses.registerStructures(this);
	}

	/** Unit edges also drive pruning within a single check, including through shared generic bodies. */
	inline function unitRecorder():Null<compiler.semantic.DeclarationReads>
		return declarations == null ? null : declarations.reads;

	/** Only incremental builds record declaration lookups. */
	inline function reads():Null<compiler.semantic.DeclarationReads> {
		var recorder = unitRecorder();
		return recorder == null || recorder.unitsOnly ? null : recorder;
	}

	/**
	 * The state of what generic owners are decided from (`DeclarationFacts.ownerDecisionsVersion`): the owners a type resolved to
	 * at the same state are the owners it resolves to now (`ProgramTypeUses.register`). -1 where that is not known, and while a unit
	 * records what it reads, which deciding an owner records into it.
	 */
	public function ownerDecisionsVersion():Int {
		var recorder = unitRecorder();
		return recorder == null || recorder.isWorker || recorder.recording ? -1 : recorder.facts.ownerDecisionsVersion;
	}

	/**
	 * Starts recording the reads of `unit`, which reads what it is made from: its own signature and body, a field's initializer,
	 * or the body and signature of the generic function a specialization is made from. `checkOnly` when the unit is typed for its
	 * errors alone (`typeCheckUnit`, `recordCheckUnit`).
	 */
	function beginReads(unit:String, checkOnly:Bool):Bool {
		var recorder = unitRecorder();
		if (recorder == null)
			return false;
		recorder.begin(unit, checkOnly);
		if (recorder.unitsOnly) {
			readInitializers(recorder, compiler.semantic.GeneratedNames.specializedFunction(unit));
			return true;
		}
		switch UnitKind.of(unit) {
			case Initializer:
				recorder.read(FactAspect.Initializer, UnitKind.initializedField(unit) ?? unit);
			case InlineConstant:
				recorder.read(FactAspect.Initializer, UnitKind.constantField(unit) ?? unit);
			case Function, Constructor, Specialization, OwnerSpecialization, OwnerMember, SharedHelper, Made,
				Declaration:
				readFunction(recorder, unit);
		}
		return true;
	}

	/** Records that `unit` reads the signature and body it is made from, what the signature names and, for a constructor, its fields. */
	function readFunction(recorder:compiler.semantic.DeclarationReads, unit:String):Void {
		var origin = compiler.semantic.GeneratedNames.specializedFunction(unit);
		recorder.read(FactAspect.Signature, origin);
		recorder.read(FactAspect.Body, origin);
		// A class in a signature contributes its shape and generic representation. Its fields and
		// methods are read where they are used. Keep the full read for other kinds and unloaded declarations.
		var parentReads = env.declarations.reads,
			sourceFacts = parentReads != null ? parentReads.facts : recorder.facts,
			sigId = sourceFacts.existing(FactAspect.Signature, origin),
			named = sigId < 0 ? null : sourceFacts.dependenciesOf(sigId);
		if (named != null)
			for (kind in named) {
				var name = sourceFacts.name(kind),
					decl = classDecls == null ? null : classDecls.loadedEntries().get(name);
				if (decl == null || sourceFacts.aspect(kind) != FactAspect.TypeKind)
					recorder.read(FactAspect.Members, name);
				else {
					recorder.read(FactAspect.Shape, name);
					if (decl.typeParameters.length > 0)
						recorder.read(FactAspect.GenericMembers, name);
				}
			}
		readInitializers(recorder, origin);
	}

	function readInitializers(recorder:compiler.semantic.DeclarationReads, origin:String):Void {
		// A constructor starts with its class's instance field initializers, each typed as a unit of its own.
		var owner = UnitKind.constructedClass(origin);
		if (owner != null) {
			var declaration = classDecls == null ? null : classDecls.entry(owner);
			if (declaration != null) {
				if (!recorder.unitsOnly) {
					recorder.read(FactAspect.Members, owner);
					for (method in declaration.methods)
						if (!method.isStatic && method.isDynamic == true)
							recorder.readMember(FactAspect.Signature, owner, method.name);
				}
				for (field in declaration.fields)
					if (!field.isStatic && field.initializer != null) {
						if (!recorder.unitsOnly)
							recorder.readMember(FactAspect.Initializer, owner, field.name);
						recorder.read(FactAspect.Unit, UnitKind.initializer(owner, field.name));
					}
			}
		}
	}

	/** The body depths at which a shared unit records its reads: the body it enters there is the shared unit's, not a unit of its own. */
	final sharedReadDepths:Array<Int> = [];

	function beginSharedReads(name:String):Bool {
		if (!beginReads(name, false))
			return false;
		sharedReadDepths.push(bodyContexts.length);
		return true;
	}

	function endSharedReads(recording:Bool):Void
		if (recording) {
			sharedReadDepths.pop();
			var recorder = unitRecorder();
			if (recorder != null)
				recorder.end();
		}

	/**
	 * Records what a unit the typer makes without typing a body reads (a constructor made of its class's field initializers): what
	 * it is made from, as `enterBody` records for a body.
	 */
	public function recordComposedUnit(unit:String):Void
		if (beginReads(unit, false)) {
			var recorder = unitRecorder();
			if (recorder != null)
				recorder.end();
		}

	/**
	 * Types the shared unit `name` with `type`, into an output of its own when a unit is being typed. Call `useSharedUnit` first:
	 * the shared unit's output is merged where its first user in declaration order used it, whichever body typed it. With
	 * `unused`, no code has used it yet, so it is typed into an output of its own even outside any unit: it is merged only if code
	 * uses it.
	 */
	public function typeSharedUnit(name:String, type:() -> Void, unused:Bool = false):Void {
		if (output == programOutput && !unused) {
			var recording = beginSharedReads(name);
			try {
				type();
			} catch (error:Exception) {
				endSharedReads(recording);
				throw error;
			}
			endSharedReads(recording);
			return;
		}
		var unit = new TypingOutput(true, bodyContexts.length);
		sharedOutputs.set(name, unit);
		if (addedSharedOutputs != null)
			addedSharedOutputs.push({name: name, output: unit});
		outputs.push(output);
		output = unit;
		var recording = beginSharedReads(name);
		try {
			type();
		} catch (error:Exception) {
			endSharedReads(recording);
			endUnit(unit);
			throw error;
		}
		endSharedReads(recording);
		endUnit(unit);
	}

	/**
	 * Starts typing a generic body once (`BodyTyper.typeGenericBody`), wherever it is first needed: into an output of its own that
	 * no unit merges, numbered by its own counters even inside a default argument's pseudo-body, and attributing nothing to a unit
	 * itself, with what it reads recorded apart. Each function made from it makes and reads them again where it is made
	 * (`TypingOutput.replayInto`, `replayReads`). Returns what `endGenericBody` restores.
	 */
	public function beginGenericBody():{output:TypingOutput, defaultArgumentDepth:Int} {
		var suspended = defaultArgumentDepth, recorder = unitRecorder();
		defaultArgumentDepth = 0;
		if (recorder != null)
			recorder.beginShared();
		// A shared unit used from inside a body attributes its anonymous types to its user (`anonymousUnit`).
		return {
			output: pushUnit(new TypingOutput(true, bodyContexts.length < 2 ? 2 : bodyContexts.length)),
			defaultArgumentDepth: suspended
		};
	}

	/** Ends the generic body `begun` and returns to the body that needed it: what the body made, and what it read. */
	public function endGenericBody(begun:{output:TypingOutput, defaultArgumentDepth:Int}):{
		output:TypingOutput,
		reads:Array<Int>
	} {
		endUnit(begun.output);
		defaultArgumentDepth = begun.defaultArgumentDepth;
		var recorder = unitRecorder();
		return {output: begun.output, reads: recorder == null ? [] : recorder.endShared()};
	}

	/** Enters the body of the generic body `name` typed once (`beginGenericBody`): no unit of its own. */
	public function enterGenericBody(name:String,
			typeSubstitutions:Map<String, compiler.types.Type.CompilerType>):TypingContext
		return enter(name, typeSubstitutions, null, null, false);

	/** Records for the unit being typed what a generic body typed once read (`endGenericBody`). */
	public function replayReads(read:Array<Int>):Void {
		var recorder = unitRecorder();
		if (recorder != null)
			recorder.replay(read, 0, read.length);
	}

	/** The generic bodies typed once in this session, by `GenericBody.key`. */
	final genericBodies:Map<String, GenericBody> = [];

	/** By abstract constructor, the function each construction calls (`constructorFunction`). */
	final constructorFunctions =
		new runtime.ObjectMap<compiler.syntax.Ast.AstFunction, compiler.syntax.Ast.AstFunction>();

	/**
	 * The constructor `constructor` of an abstract over `underlying`, as the function a construction calls: one that returns the
	 * representation `this` is assigned (`AbstractConstructorNormalizer`). Made once, so that every construction, and a
	 * specialization made again without one, types the same body.
	 */
	public function constructorFunction(constructor:compiler.syntax.Ast.AstFunction,
			underlying:compiler.syntax.Ast.AstType):compiler.syntax.Ast.AstFunction {
		var known = constructorFunctions.get(constructor);
		if (known != null)
			return known;
		var made = compiler.types.analysis.AbstractConstructorNormalizer.normalize(constructor, underlying),
			table = types;
		if (table != null)
			table.alias(made, constructor);
		constructorFunctions.set(constructor, made);
		return made;
	}

	/** The generic body `key` (`GenericBody.key`), typed by `type` the first time it is asked for in this session. */
	public function genericBody(key:String, type:() -> GenericBody):GenericBody {
		var known = genericBodies.get(key);
		if (known == null)
			genericBodies.set(key, known = type());
		return known;
	}

	/**
	 * Types specialization `name` of generic class `origin` with `type`, as a unit of its own: into an output of its own, merged
	 * into the program's at once, as typing it into the program's would. Its methods and field initializers are units of their
	 * own, which it reads; it reads its class's shape and members and the signatures, bodies and initializers its methods and
	 * fields are made from, which its methods' units do not name. The output is null when typing it made what the program keeps
	 * outside the outputs (a key path's definition), which a build keeping it would not make: such a specialization is typed again.
	 */
	public function typeOwnerSpecialization(name:String, origin:compiler.syntax.Ast.AstClass,
			type:() -> compiler.types.TypedAst.TypedClass):RetainedFromPrevious.OwnerSpecialization {
		var unit = beginUnit(), keyPathCount = keyPaths.definitions.size(), recorder = unitRecorder();
		if (recorder != null)
			recorder.begin(name, false);
		if (recorder != null && !recorder.unitsOnly) {
			recorder.read(FactAspect.Shape, origin.name);
			recorder.read(FactAspect.Members, origin.name);
			for (method in origin.methods)
				if (!method.isStatic) {
					recorder.readMember(FactAspect.Signature, origin.name, method.name);
					recorder.readMember(FactAspect.Body, origin.name, method.name);
				}
			for (field in origin.fields)
				if (!field.isStatic && field.initializer != null)
					recorder.readMember(FactAspect.Initializer, origin.name, field.name);
		}
		var typed = try type() catch (error:Exception) {
			if (recorder != null)
				recorder.end();
			endUnit(unit);
			throw error;
		}
		if (recorder != null) {
			for (method in typed.methods)
				recorder.read(FactAspect.Unit, method.name);
			for (field in typed.fields)
				if (field.initializer != null)
					recorder.read(FactAspect.Unit, UnitKind.initializer(name, field.name));
			recorder.end();
		}
		endUnit(unit);
		mergeUnits([unit]);
		return {typed: typed, output: keyPaths.definitions.size() == keyPathCount ? unit : null};
	}

	/** Records that the unit being typed read all of type `name`'s declaration: its shape and its members. */
	public function readDeclaration(name:String):Void {
		var recorder = reads();
		if (recorder != null) {
			recorder.read(FactAspect.Shape, name);
			recorder.read(FactAspect.Members, name);
		}
	}

	/**
	 * Types the declaration of the class, enum or interface `name`, which the file `path` declares, with `type` while recording what it reads as the type's
	 * declaration unit (`UnitKind.Declaration`): its shape and members and the signatures of `methods`, which it is made from, and
	 * what `type` looks up. Its output stays the caller's.
	 */
	public function typeDeclaration<T>(name:String, path:String, methods:Array<compiler.syntax.Ast.AstFunction>,
			type:() -> T):T {
		var recorder = reads();
		if (recorder == null || !recorder.beginDeclaration(name, path, methods, true))
			return type();
		var typed = try type() catch (error:Exception) {
			recorder.end();
			throw error;
		}
		recorder.end();
		return typed;
	}

	/**
	 * Types the shape of owner specialization `name` (`ProgramTyper.typeOwnerShape`) in a unit of its own, merged at once: what it
	 * reads is the specialization's, as when the drain types it, and what it asks for is the program's, not the requesting body's.
	 */
	public function typeOwnerShape(name:String, origin:compiler.syntax.Ast.AstClass,
			type:() -> compiler.types.TypedAst.TypedClass):compiler.types.TypedAst.TypedClass {
		var unit = beginUnit(), recorder = unitRecorder();
		if (recorder != null)
			recorder.begin(name, false);
		if (recorder != null && !recorder.unitsOnly) {
			recorder.read(FactAspect.Shape, origin.name);
			recorder.read(FactAspect.Members, origin.name);
			for (method in origin.methods)
				if (!method.isStatic)
					recorder.readMember(FactAspect.Signature, origin.name, method.name);
		}
		var typed = try type() catch (error:Exception) {
			if (recorder != null)
				recorder.end();
			endUnit(unit);
			throw error;
		}
		if (recorder != null)
			recorder.end();
		endUnit(unit);
		mergeUnits([unit]);
		return typed;
	}

	public function keyPathDefinitionCount():Int
		return keyPaths.definitions.size();

	/**
	 * Types owner specialization `name` of `origin` as a unit whose shape and each method manage their own `TypingOutput`s so a
	 * later build can keep unchanged methods without retyping the whole owner.
	 */
	public function typeOwnerSpecializationParts(name:String, origin:compiler.syntax.Ast.AstClass,
			type:() -> RetainedFromPrevious.OwnerSpecialization,
			?waits:(String) -> Bool):RetainedFromPrevious.OwnerSpecialization {
		var recorder = unitRecorder();
		if (recorder != null)
			recorder.begin(name, false);
		if (recorder != null && !recorder.unitsOnly) {
			recorder.read(FactAspect.Shape, origin.name);
			recorder.read(FactAspect.Members, origin.name);
			for (method in origin.methods)
				if (!method.isStatic) {
					recorder.readMember(FactAspect.Signature, origin.name, method.name);
					recorder.readMember(FactAspect.Body, origin.name, method.name);
				}
			for (field in origin.fields)
				if (!field.isStatic && field.initializer != null)
					recorder.readMember(FactAspect.Initializer, origin.name, field.name);
		}
		var result = try type() catch (error:Exception) {
			if (recorder != null)
				recorder.end();
			throw error;
		}
		if (recorder != null) {
			// A member that waits for code to reach it (`SpecializationMembers`) is the program's through that code, not its owner.
			for (method in result.typed.methods)
				if (waits == null || !waits(method.name))
					recorder.read(FactAspect.Unit, method.name);
			for (field in result.typed.fields)
				if (field.initializer != null)
					recorder.read(FactAspect.Unit, UnitKind.initializer(name, field.name));
			recorder.end();
		}
		return result;
	}

	/**
	 * Keeps one `TypingOutput` from an earlier build: merges it into the program's output, re-registers the structures it met,
	 * and restores the aliases of the generic owners it asked for, which `aliases` gives by owner
	 * (`TypeRepresentation.aliasesByOwner`).
	 */
	public function keepTypingOutput(output:TypingOutput, aliases:Map<String, Array<String>>):Void {
		mergeUnits([output]);
		output.records.forEachAnonymousType((name, fields) -> ProgramTypeUses.addStructure(this, name, fields));
		for (index in 0...output.ownerCount())
			representation.restoreOwnerAliases(aliases, output.owner(index).name);
	}

	/**
	 * Keeps the specialization an earlier build typed (`typeOwnerSpecialization`), whose `output` (and per-method outputs, when
	 * recorded) are merged into the program's as typing it again would merge them.
	 */
	public function keepOwnerSpecialization(specialization:RetainedFromPrevious.OwnerSpecialization,
			aliases:Map<String, Array<String>>):Void {
		var output = specialization.output;
		if (output != null)
			keepTypingOutput(output, aliases);
		var methodOutputs = specialization.methodOutputs;
		if (methodOutputs != null)
			for (entry in methodOutputs)
				keepTypingOutput(entry.output, aliases);
	}

	/**
	 * The errors typing recovered from, in the order they were met: one per body (a function, a field initializer) whose typing
	 * failed. The program typer goes on with the next body, then fails with all of them (`failIfRecovered`).
	 */
	public final recoveredErrors:Array<Diagnostic> = [];

	/** Whether to record `UnitRecords.lambdaTrailingValues`: `CompileOptions.lambdaTrailingValues`. */
	public var recordsLambdaTrailingValues(get, set):Bool;

	inline function get_recordsLambdaTrailingValues():Bool
		return env.recordsLambdaTrailingValues;

	inline function set_recordsLambdaTrailingValues(value:Bool):Bool
		return env.recordsLambdaTrailingValues = value;

	/**
	 * Where typing stands, to come back to when what is typed next fails: between bodies (`recover`), or between the statements
	 * of a body (`BodyTyper.typeColumnarBlock`).
	 */
	public function checkpoint():TypingCheckpoint {
		var context = bodyContexts.length == 0 ? null : currentContext;
		var recorder = unitRecorder();
		return new TypingCheckpoint(contexts: bodyContexts.length,
			reads: recorder == null ? 0 : recorder.depth,
			outputs: outputs.length,
			output: output,
			defaultArgumentDepth: defaultArgumentDepth,
			monomorphs: monomorphs.depth(),
			lintFacts: output.records.lintFactCounts(),
			context: context,
			loopDepth: context == null ? 0 : context.loopDepth,
			privateAccessDepth: context == null ? 0 : context.privateAccessDepth,
			nullSafetyOffDepth: context == null ? 0 : context.nullSafetyOffDepth,
			unsafeDepth: context == null ? 0 : context.unsafeDepth,
			generatedDepth: context == null ? 0 : context.generatedDepth,
			structureSwitches: (context == null
			|| context.structureSwitches == null) ? 0 : context.structureSwitches.length,
			nullSafetyFindings: nullSafety.findings.length);
	}

	/**
	 * Records the errors of a body whose typing failed and returns to `mark`, taken before it: the body contexts, outputs and
	 * type-variable frames it left open are closed (its type variables become Dynamic, so none escapes), and its output, which the
	 * caller drops, is no longer written to. Only a `CompileError` is recovered from; anything else is a compiler bug and stops typing.
	 */
	public function recover(mark:TypingCheckpoint, error:CompileError):Void {
		rewind(mark);
		for (diagnostic in error.diagnostics)
			recordRecovered(diagnostic);
	}

	/**
	 * Returns to `mark`, taken before a body whose typing stopped, without recording why (`recover` records it): the body contexts,
	 * outputs and type-variable frames it left open are closed, and its output is no longer written to.
	 */
	public function rewind(mark:TypingCheckpoint):Void {
		monomorphs.discardFrom(mark.monomorphs);
		var recorder = unitRecorder();
		if (recorder != null)
			recorder.endTo(mark.reads);
		if (bodyContexts.length > mark.contexts)
			bodyContexts.splice(mark.contexts, bodyContexts.length - mark.contexts);
		if (outputs.length > mark.outputs)
			outputs.splice(mark.outputs, outputs.length - mark.outputs);
		output = mark.output;
		// What typing abandons was never typed: a speculative typing's findings are not the program's.
		if (nullSafety.findings.length > mark.nullSafetyFindings)
			nullSafety.findings.truncate(mark.nullSafetyFindings);
		// A body typed in the output it returns to (a field initializer, in its class's) takes back the lint facts it recorded.
		output.records.truncateLintFacts(mark.lintFacts);
		defaultArgumentDepth = mark.defaultArgumentDepth;
		var context = mark.context;
		if (context != null) {
			context.loopDepth = mark.loopDepth;
			context.privateAccessDepth = mark.privateAccessDepth;
			context.nullSafetyOffDepth = mark.nullSafetyOffDepth;
			context.unsafeDepth = mark.unsafeDepth;
			context.generatedDepth = mark.generatedDepth;
			var switches = context.structureSwitches;
			if (switches != null && switches.length > mark.structureSwitches)
				switches.splice(mark.structureSwitches, switches.length - mark.structureSwitches);
		}
	}

	/** The null-safety errors of the bodies typed, which fail the typing as a failed body's error does. */
	function recordNullSafetyFindings():Void
		for (finding in nullSafety.takeFindings())
			recordRecovered(finding);

	/**
	 * The errors of the bodies typed so far, those that failed first and then the null-safety errors, as `failIfRecovered` fails
	 * with them; the session keeps none. For a caller that types bodies one by one (`AnalysisTransaction`).
	 */
	public function takeRecoveredErrors():Array<Diagnostic> {
		recordNullSafetyFindings();
		var errors = recoveredErrors.copy();
		recoveredErrors.truncate(0);
		return errors;
	}

	/**
	 * Drops the recovered errors inside `span`: what an interface default's copies reported in their classes' terms, which the
	 * default's own error stands for (`ProgramTyper.checkDefaults`).
	 */
	public function dropRecoveredWithin(span:compiler.core.Source.SourceSpan):Void {
		var index = recoveredErrors.length;
		while (index-- > 0) {
			var found = recoveredErrors[index].span;
			if (found.file.path == span.file.path && found.start >= span.start && found.end <= span.end)
				recoveredErrors.splice(index, 1);
		}
	}

	function recordRecovered(diagnostic:Diagnostic):Void {
		// A shared unit (an inline constant) that fails is typed again, and fails again, in each body that uses it: report it once.
		for (existing in recoveredErrors)
			if (existing.code == diagnostic.code && existing.message == diagnostic.message
				&& existing.span.start == diagnostic.span.start && existing.span.end == diagnostic.span.end
				&& existing.span.file.path == diagnostic.span.file.path)
				return;
		recoveredErrors.push(diagnostic);
	}

	/**
	 * Fails with every recovered error, if typing recovered from any, and with `typed`, the functions that did type, and the types the
	 * table gave the unannotated declarations that typed.
	 */
	public function failIfRecovered(typed:Array<compiler.types.TypedAst.TypedFunction>):Void {
		var failure = recoveredFailure(typed);
		if (failure != null) {
			// Last, as what it types is dropped: the failure is the program's as typing left it.
			indexPartialBodies(failure);
			throw failure;
		}
	}

	/** Adds to `failure` what the bodies that failed give as far as they type (`typePartialBodies`): once typing is over. */
	public function indexPartialBodies(failure:TypingFailure):Void
		for (fn in typePartialBodies())
			failure.partial.push(fn);

	/** What `failIfRecovered` fails with, without the partial bodies (`indexPartialBodies`), or null when typing recovered from nothing. */
	public function recoveredFailure(typed:Array<compiler.types.TypedAst.TypedFunction>):Null<TypingFailure> {
		recordNullSafetyFindings();
		if (recoveredErrors.length == 0)
			return null;
		var table = types,
			checked = takeCheckedBodies(),
			lint = programOutput.records.lintFacts(),
			errors = recoveredErrors.copy(),
			unboundLocals = lint.unboundLocals.copy(),
			nonExceptionThrows = lint.nonExceptionThrows.copy(),
			lambdaTrailingValues = lint.lambdaTrailingValues.copy(),
			typedefMutations = lint.typedefMutations.copy(),
			discardedResults = lint.discardedResults.copy(),
			unclosedDisposables = lint.unclosedDisposables.copy(),
			mutexDeferReleases = lint.mutexDeferReleases.copy(),
			fieldTypes:Map<String, CompilerType> = table == null ? [] : table.knownFieldTypes(),
			signatures:Map<String, compiler.types.DeclarationTypes.InferredSignature> = table == null
				? [] : table.typedSignatures();
		var failure = new TypingFailure(errors, typed, unboundLocals, nonExceptionThrows, lambdaTrailingValues,
			fieldTypes,
			signatures,
			checked, [], typedefMutations, discardedResults, unclosedDisposables, mutexDeferReleases);
		for (name in standIns.keys())
			failure.standIns.set(name, true);
		return failure;
	}

	/**
	 * Records the syntax errors of the modules typed as the parser repaired them (`Typer.TypingRequest.repairedSyntax`): what is
	 * typed of them is the editor's alone, so the typing fails with them first, as with a failed body's.
	 */
	public function recordRepairedSyntax(diagnostics:Array<Diagnostic>):Void
		for (diagnostic in diagnostics)
			recordRecovered(diagnostic);

	/**
	 * Records that the body `name` failed, for the editor (`keepsPartialBodies`): `retype` types it again as far as it types
	 * (`typePartialBodies`). A body that fails again, typed for another body that uses it, is recorded once.
	 */
	public function recordFailedBody(name:String, @:escaping retype:() -> compiler.types.TypedAst.TypedFunction):Void {
		if (!keepsPartialBodies)
			return;
		for (failed in failedBodies)
			if (failed.name == name)
				return;
		failedBodies.push({name: name, session: this, retype: retype});
	}

	/**
	 * Types each body that failed again, as far as it types (`TypingContext.keepsPartial`), for the editor to index what typing
	 * found in it: once typing is over, so nothing typed for the program is typed in another order, and in an output that is
	 * dropped, from where typing stands, to which it returns. The bodies with the lambdas written in them; one that stops part
	 * way all the same is left out.
	 */
	public function typePartialBodies():Array<compiler.types.TypedAst.TypedFunction> {
		var result:Array<compiler.types.TypedAst.TypedFunction> = [];
		for (failed in failedBodies) {
			var session = failed.session,
				mark = session.checkpoint(),
				unit = session.beginDroppedUnit();
			try {
				result.push(failed.retype());
				var conversion = unit.closureConversion;
				for (index in 0...conversion.generatedFunctionCount())
					result.push(conversion.generatedFunction(index));
			} catch (_:CompileError) {}
			session.rewind(mark);
		}
		failedBodies.truncate(0);
		return result;
	}

	/** `error`, with the errors recovered before it first: what a typing that stops at `error` fails with. */
	public function withRecovered(error:CompileError):CompileError {
		recordNullSafetyFindings();
		if (recoveredErrors.length == 0)
			return error;
		for (diagnostic in error.diagnostics)
			recordRecovered(diagnostic);
		return new CompileError(recoveredErrors[0], recoveredErrors.slice(1));
	}

	/**
	 * Merges the outputs of units typed in any order into the program's, in the order of `units` (declaration order), and
	 * registers the anonymous types of the shared units merged with them.
	 */
	public function mergeUnits(units:Array<TypingOutput>):Void {
		for (unit in units)
			unit.mergeInto(programOutput, sharedOutputs, mergedUnits, null);
		for (uses in programOutput.takePendingStructures())
			uses.registerStructures(this);
	}

	var _anonymousTypeRegistry:Null<AnonymousTypeRegistry> = null;
	var anonymousTypeRegistry(get, never):AnonymousTypeRegistry;
	inline function get_anonymousTypeRegistry():AnonymousTypeRegistry
		return requireInitialized(_anonymousTypeRegistry, "anonymousTypeRegistry");

	/**
	 * The unit the anonymous types used here belong to: the unit's outermost body, or null for the user of the shared unit being
	 * typed. A declaration's unit typed on demand begins inside the body that needed its type, and its outermost body is its own.
	 */
	function anonymousUnit():Null<String>
		return output.shared && output.baseDepth >= 2 ? null
			: bodyContexts[output.shared ? 1 : output.baseDepth].name;

	/** The type variables of the bodies being typed; see `Monomorphs`. */
	var _monomorphs:Null<MonomorphFrames> = null;
	public var monomorphs(get, never):MonomorphFrames;
	inline function get_monomorphs():MonomorphFrames
		return requireInitialized(_monomorphs, "monomorphs");

	/**
	 * Numbering of the names each body generates, and the lambdas typed so far: the unit's. A default argument is typed inside
	 * each caller, possibly in several units, so what its pseudo-body generates is numbered and cached program-wide, as one body.
	 */
	public var counters(get, never):BodyCounters;

	function get_counters():BodyCounters
		return defaultArgumentDepth > 0 ? programOutput.counters : output.counters;

	/** How many default argument pseudo-bodies (`$default:`) are open. */
	var defaultArgumentDepth = 0;

	/**
	 * Starts typing a declaration's own unit on demand (`DeclarationTypeTable`), wherever its type was first needed: a unit of its
	 * own, numbered by its own counters even inside a default argument's pseudo-body. Returns what `endDeclarationUnit` restores.
	 */
	public function beginDeclarationUnit():{unit:TypingOutput, defaultArgumentDepth:Int} {
		var suspended = defaultArgumentDepth;
		defaultArgumentDepth = 0;
		return {unit: beginUnit(), defaultArgumentDepth: suspended};
	}

	/** Ends the declaration unit `begun` and returns to the body that needed it. */
	public function endDeclarationUnit(begun:{unit:TypingOutput, defaultArgumentDepth:Int}):Void {
		endUnit(begun.unit);
		defaultArgumentDepth = begun.defaultArgumentDepth;
	}

	/** Passes the cached lambda typed at `key` through `map`, wherever it is cached. */
	public function mapCachedLambda(key:String, map:compiler.types.TypedTypeMap):Void {
		output.counters.mapLambda(key, map);
		if (output != programOutput)
			programOutput.counters.mapLambda(key, map);
	}

	public final bodyContexts:Array<TypingContext> = [outsideBodies()];

	/** The resolutions of what declarations hold outside their bodies (`SyntaxResolutions`). */
	public final syntaxResolutions:SyntaxResolutions;

	/** The context outside every body, where constants and metadata are typed: no local is declared there. */
	static function outsideBodies():TypingContext {
		var context = new TypingContext("");
		context.resolution = compiler.types.analysis.BodyResolution.empty();
		return context;
	}

	/** Attributes an anonymous type to the unit being typed: the outermost body, which a lambda is part of. */
	public function recordAnonymousUse(name:String, fields:Array<compiler.types.Type.AnonymousField>):Void {
		if (bodyContexts.length >= 2) {
			anonymousUses++;
			output.recordAnonymousUse(anonymousUnit(), name, fields);
		}
	}

	public final anonymousTypes:Map<String, Array<compiler.types.Type.AnonymousField>> = [];
	var addedAnonymousTypes:Null<Array<{name:String, fields:Array<compiler.types.Type.AnonymousField>}>> = null;
	var addedSharedOutputs:Null<Array<{name:String, output:TypingOutput}>> = null;
	var addedTypedUnits:Null<Array<String>> = null;
	var workerFactMap:Null<Array<Int>> = null;

	/** Records a newly registered anonymous type on a parallel worker for declaration-order merging. */
	public inline function noteAddedAnonymousType(name:String,
			fields:Array<compiler.types.Type.AnonymousField>):Void
		if (addedAnonymousTypes != null)
			addedAnonymousTypes.push({name: name, fields: fields});

	public final genericSpecializations:GenericSpecializationRegistry;
	public var nativeAbiTarget(get, never):String;

	inline function get_nativeAbiTarget():String
		return env.nativeAbiTarget;

	public var nativeLayoutsByName(get, never):Map<String, TypedNativeLayout>;

	inline function get_nativeLayoutsByName():Map<String, TypedNativeLayout>
		return env.nativeLayoutsByName;

	public var nativeLayoutsById(get, never):SymbolMap<TypedNativeLayout>;

	inline function get_nativeLayoutsById():SymbolMap<TypedNativeLayout>
		return env.nativeLayoutsById;
	public final emittedGenericBodies:Map<String, Bool> = [];

	/**
	 * Optional fast-path predicate: when non-null and `!specialization.isNew`, skips redundant body re-typing of a
	 * generic specialization already validated in the warm session.
	 */
	public var skipValidatedSpecialization:Null<(origin:String, name:String) -> Bool> = null;

	public var noReturnFunctions(get, set):Map<String, Bool>;

	inline function get_noReturnFunctions():Map<String, Bool>
		return env.noReturnFunctions;

	inline function set_noReturnFunctions(value:Map<String, Bool>):Map<String, Bool>
		return env.noReturnFunctions = value;

	public final runtimeDependencyTracker = new RuntimeDependencyTracker();

	public var flagsMasks(get, never):Map<String, Int64>;

	inline function get_flagsMasks():Map<String, Int64>
		return env.flagsMasks;

	public var cNativeFunctions(get, never):Map<String, Bool>;

	inline function get_cNativeFunctions():Map<String, Bool>
		return env.cNativeFunctions;

	/** Registers a native layout in both string and `SymbolId` lookup tables. */
	public inline function registerNativeLayout(name:String, layout:TypedNativeLayout):Void {
		nativeLayoutsByName.set(name, layout);
		nativeLayoutsById.set(SymbolTable.intern(name), layout);
	}

	/** Forgets the layout of `name`, which an edit can leave without one. */
	public inline function forgetNativeLayout(name:String):Void {
		nativeLayoutsByName.remove(name);
		nativeLayoutsById.remove(SymbolTable.intern(name));
	}

	/** Fast `SymbolId`-keyed native layout lookup (returns null immediately when no layouts exist). */
	public inline function nativeLayoutById(id:SymbolId):Null<TypedNativeLayout>
		return nativeLayoutsById.isEmpty() ? null : nativeLayoutsById.get(id);

	/** Fast `SymbolId`-keyed native layout presence check (returns false immediately when no layouts exist). */
	public inline function hasNativeLayoutById(id:SymbolId):Bool
		return !nativeLayoutsById.isEmpty() && nativeLayoutsById.exists(id);

	/** Fast presence check for `@:cNative` functions (returns false immediately when none are declared). */
	public inline function isCNativeFunction(name:String):Bool
		return !compiler.core.Maps.isEmpty(cNativeFunctions) && cNativeFunctions.exists(name);

	/** Inline constants and enum abstract values resolved so far. */
	public final constants = new InlineConstantState();

	public final keyPaths:KeyPathState;

	public final helperNames = new HelperNames();

	var _representation:Null<TypeRepresentation> = null;
	public var representation(get, never):TypeRepresentation;
	inline function get_representation():TypeRepresentation
		return requireInitialized(_representation, "representation");

	var _flatLayouts:Null<FlatLayouts> = null;

	/** Where flat values lie in memory. */
	public var flatLayouts(get, never):FlatLayouts;

	inline function get_flatLayouts():FlatLayouts
		return requireInitialized(_flatLayouts, "flatLayouts");

	public var currentContext(get, never):TypingContext;

	inline function get_currentContext():TypingContext
		return bodyContexts[bodyContexts.length - 1];

	/** Whether a body is being typed, so `currentContext` is its context. */
	public function inBody():Bool
		return bodyContexts.length > 0;

	/** The name prefix of the pseudo-body a default argument value is typed in. */
	public static inline final DEFAULT_ARGUMENT_PREFIX = "$default:";

	static inline final DEFAULT_ARGUMENT_SEPARATOR = "|";

	/**
	 * The pseudo-body a default of `declaration` is typed in for `caller`. It is named after both, so what it numbers (its
	 * adapters, its lambdas) belongs to the caller's unit and does not depend on which other caller typed the default first.
	 */
	public static function defaultArgumentBody(caller:String, declaration:String):String
		return DEFAULT_ARGUMENT_PREFIX + caller + DEFAULT_ARGUMENT_SEPARATOR + declaration;

	static inline function requireInitialized<T>(value:Null<T>, name:String):T {
		if (value == null)
			throw new InternalError('TypingSession.$name accessed before initialization');
		return value;
	}

	public function new(externals:Null<Map<String, {arguments:Array<CompilerType>, result:CompilerType}>>,
			specializations:Null<GenericSpecializationRegistry>, ?nativeAbiTarget:String,
			?workerSource:TypingSession, ?syntaxResolutions:SyntaxResolutions) {
		// Workers keep independent scratch and lazy position indexes. Only the primary typer
		// inherits the cache produced by the serial declaration pass.
		this.syntaxResolutions = syntaxResolutions ?? new SyntaxResolutions();
		this.output = programOutput;
		var env = workerSource != null ? workerSource.env : new ProgramTypeEnv(externals, nativeAbiTarget);
		this.env = env;
		this.genericSpecializations = workerSource != null ? workerSource.genericSpecializations.copy()
			: (specializations == null ? new GenericSpecializationRegistry() : specializations);
		this.keyPaths = workerSource != null ? workerSource.keyPaths.workerCopy() : new KeyPathState();
		var workerReads = if (workerSource != null) {
			var parentReads = env.declarations.reads;
			parentReads == null ? null : parentReads.workerClone();
		} else null;
		var declarations = workerSource != null ? env.declarations.workerClone(workerReads) : env.declarations;
		this.declarations = declarations;
		this.relations = workerSource != null ? new TypeRelations(declarations) : env.relations;
		this.borrowedViews = new compiler.types.analysis.BorrowedViews(declarations);
		this.classDecls = declarations.classes;
		this.interfaceDecls = declarations.interfaces;
		this.enumDecls = declarations.enums;
		this.enumAbstractDecls = declarations.enumAbstracts;
		var anonymousTypeRegistry = new AnonymousTypeRegistry(this);
		this._anonymousTypeRegistry = anonymousTypeRegistry;
		this._monomorphs = new MonomorphFrames(anonymousTypeRegistry.register);
		var representation = new TypeRepresentation(this);
		this._representation = representation;
		this._flatLayouts = new FlatLayouts(this);
		this._enumRepresentations = new EnumRuntimeRepresentations(this);
		var nullSafety = new NullSafety(this);
		this._nullSafety = nullSafety;
		if (workerSource != null) {
			representation.seedFrom(workerSource.representation);
			nullSafety.rules = workerSource.nullSafety.rules;
			this.workerFactMap = workerReads == null ? null : [];
			this.signatures = env.signatures.withReads(workerReads);
			this.localPurity = env.createLocalPurity(this.signatures, this.classDecls, this.enumDecls, this);
			this.constants.seedFrom(workerSource.constants);
			for (k => v in workerSource.anonymousTypes)
				this.anonymousTypes.set(k, v);
			for (k => v in workerSource.emittedGenericBodies)
				this.emittedGenericBodies.set(k, v);
			for (k => v in workerSource.sharedOutputs)
				this.sharedOutputs.set(k, v);
			for (k => v in workerSource.mergedUnits)
				this.mergedUnits.set(k, v);
			this.addedAnonymousTypes = [];
			this.addedSharedOutputs = [];
			this.addedTypedUnits = [];
		}
	}

	/** Pre-warms every lazy read-only cache so parallel workers can share `env` safely. */
	public function prewarmForParallel():Void {
		env.prewarmForParallel();
		localPurityInference();
	}

	/** Creates a lightweight worker-local session sharing all immutable tables from this session. */
	public function workerClone():TypingSession {
		var worker = new TypingSession(null, null, null, this);
		worker.recordsUnitLintFacts = recordsUnitLintFacts;
		worker.keepsCheckedBodies = keepsCheckedBodies;
		worker.keepsPartialBodies = keepsPartialBodies;
		worker.keepsFailedBodies = keepsFailedBodies;
		if (declarations.tolerated != null)
			worker.declarations.bindTolerated([], []);
		return worker;
	}

	/** Binds the worker's `DeclarationTypeTable` overlay after its `BodyTyper` is constructed. */
	public function bindWorkerTypes(parentTypes:DeclarationTypeTable,
			@:escaping defaultValueType:DeclarationTypeTable.DefaultValueType):Void {
		types = parentTypes.workerClone(this, declarations.declaredTypes, defaultValueType);
		declarations.bindTypes(types);
	}

	/** Drains every order-sensitive side effect recorded on this worker since the last class. */
	public function drainClassDelta():ClassBodyDelta {
		var anon = addedAnonymousTypes != null && addedAnonymousTypes.length > 0 ? addedAnonymousTypes.copy() : null;
		if (addedAnonymousTypes != null)
			addedAnonymousTypes.truncate(0);
		var shared = addedSharedOutputs != null && addedSharedOutputs.length > 0 ? addedSharedOutputs.copy() : null;
		if (addedSharedOutputs != null)
			addedSharedOutputs.truncate(0);
		var typed = addedTypedUnits != null && addedTypedUnits.length > 0 ? addedTypedUnits.copy() : null;
		if (addedTypedUnits != null)
			addedTypedUnits.truncate(0);
		var ownerDelta = representation.drainOwnerDelta();
		var keyPathDelta = keyPaths.drainDelta();
		var errors = recoveredErrors.length > 0 ? recoveredErrors.copy() : null;
		if (errors != null)
			recoveredErrors.truncate(0);
		var findings = nullSafety.findings.length > 0 ? nullSafety.findings.copy() : null;
		if (findings != null)
			nullSafety.findings.truncate(0);
		var unitReads:Null<Array<{unit:String, ids:Array<Int>, checkOnly:Bool}>> = null;
		var standaloneUnits:Null<Array<String>> = null;
		var progUnits:Null<Array<String>> = null;
		var recorder = unitRecorder();
		if (recorder != null) {
			for (unit => ids in recorder.units) {
				if (unitReads == null)
					unitReads = [];
				unitReads.push({
					unit: unit,
					ids: ids,
					checkOnly: recorder.checkOnly.exists(unit)
				});
			}
			recorder.units.clear();
			recorder.checkOnly.clear();
			for (unit in recorder.standalone.keys()) {
				if (standaloneUnits == null)
					standaloneUnits = [];
				standaloneUnits.push(unit);
			}
			recorder.standalone.clear();
			for (unit in recorder.programUnits.keys()) {
				if (progUnits == null)
					progUnits = [];
				progUnits.push(unit);
			}
			recorder.programUnits.clear();
		}
		return {
			anonymousTypes: anon,
			sharedOutputs: shared,
			typedUnits: typed,
			ownerDelta: ownerDelta,
			keyPathDelta: keyPathDelta,
			recoveredErrors: errors,
			nullSafetyFindings: findings,
			workerReads: recorder,
			workerFactMap: workerFactMap,
			unitReads: unitReads,
			standaloneUnits: standaloneUnits,
			programUnits: progUnits,
			lintFacts: recordsUnitLintFacts ? programOutput.records.takeLintFacts() : null,
			editor: drainEditorDelta()
		};
	}

	function drainEditorDelta():Null<EditorDelta> {
		var tolerated = declarations.tolerated, toleratedIn = declarations.toleratedIn;
		if (!keepsCheckedBodies && !keepsPartialBodies && tolerated == null)
			return null;
		var delta:EditorDelta = {
			tolerated: tolerated == null ? [] : tolerated,
			toleratedIn: toleratedIn == null ? [] : toleratedIn,
			checkedBodies: checkedBodies.copy(),
			memberBodies: memberBodies.copy(),
			failedBodies: failedBodies.copy(),
			standIns: [for (name in standIns.keys()) name],
			leavesOutBodies: leavesOutBodies
		};
		if (tolerated != null)
			declarations.bindTolerated([], []);
		checkedBodies.truncate(0);
		memberBodies.truncate(0);
		failedBodies.truncate(0);
		standIns.clear();
		leavesOutBodies = false;
		return delta;
	}

	function mergeEditorDelta(delta:EditorDelta):Void {
		var tolerated = declarations.tolerated, toleratedIn = declarations.toleratedIn;
		if (tolerated != null && toleratedIn != null)
			for (index in 0...delta.tolerated.length) {
				var found = delta.tolerated[index], known = false;
				for (other in tolerated)
					if (other.message == found.message && other.span.start == found.span.start
						&& other.span.file.path == found.span.file.path)
						known = true;
				if (!known) {
					tolerated.push(found);
					toleratedIn.push(delta.toleratedIn[index]);
				}
			}
		// Two workers can each have typed a shared body the other did: it is kept once, as one session keeps it.
		for (body in delta.checkedBodies) {
			var key = body.unit + "\n" + body.typed.name;
			if (!mergedChecked.exists(key)) {
				mergedChecked.set(key, true);
				checkedBodies.push(body);
			}
		}
		for (member in delta.memberBodies)
			if (!mergedChecked.exists(member.unit)) {
				mergedChecked.set(member.unit, true);
				memberBodies.push(member);
			}
		for (failed in delta.failedBodies)
			if (!failedBodies.any(known -> known.name == failed.name))
				failedBodies.push(failed);
		for (name in delta.standIns)
			standIns.set(name, true);
		if (delta.leavesOutBodies)
			leavesOutBodies = true;
	}

	/** The checked bodies and abstract members merged from workers (`mergeEditorDelta`), by unit and function, and by unit. */
	final mergedChecked:Map<String, Bool> = [];

	/** Merges a drained per-class delta into this main session in exact declaration order. */
	public function mergeClassDelta(delta:ClassBodyDelta):Void {
		if (delta.anonymousTypes != null)
			for (entry in delta.anonymousTypes)
				if (!anonymousTypes.exists(entry.name))
					anonymousTypes.set(entry.name, entry.fields);
		if (delta.sharedOutputs != null)
			for (entry in delta.sharedOutputs)
				if (!sharedOutputs.exists(entry.name))
					sharedOutputs.set(entry.name, entry.output);
		if (delta.typedUnits != null)
			for (name in delta.typedUnits)
				programOutput.records.typedUnits.set(name, true);
		if (delta.lintFacts != null)
			programOutput.records.addLintFacts(delta.lintFacts);
		if (delta.editor != null)
			mergeEditorDelta(delta.editor);
		representation.mergeOwnerDelta(delta.ownerDelta);
		keyPaths.mergeDelta(delta.keyPathDelta);
		if (delta.recoveredErrors != null)
			for (diagnostic in delta.recoveredErrors)
				recordRecovered(diagnostic);
		if (delta.nullSafetyFindings != null)
			for (finding in delta.nullSafetyFindings)
				nullSafety.findings.push(finding);
		var recorder = unitRecorder();
		if (recorder != null) {
			if (delta.unitReads != null && delta.workerReads != null) {
				var w = delta.workerReads;
				for (entry in delta.unitReads)
					recorder.mergeFromWorker(entry.unit, entry.ids, entry.checkOnly, w.parentFactCount,
						w.workerLocalAspects, w.workerLocalNames, delta.workerFactMap);
			}
			if (delta.standaloneUnits != null)
				for (unit in delta.standaloneUnits)
					recorder.standalone.set(unit, true);
			if (delta.programUnits != null)
				for (unit in delta.programUnits)
					recorder.programUnits.set(unit, true);
		}
	}

	/** Merges order-insensitive worker-level caches and registries into this main session after parallel typing. */
	public function mergeWorkerEndState(worker:TypingSession):Void {
		genericSpecializations.mergeFrom(worker.genericSpecializations);
		for (name in worker.emittedGenericBodies.keys())
			emittedGenericBodies.set(name, true);
		worker.constants.mergeInto(constants);
		declarations.mergeLocalTypeParameters(worker.declarations);
		worker.runtimeDependencyTracker.mergeInto(runtimeDependencyTracker);
		worker.programOutput.counters.mergeInto(programOutput.counters);
	}

	/** The null-safety checker of the bodies this session types. */
	var _nullSafety:Null<NullSafety> = null;
	public var nullSafety(get, never):NullSafety;
	inline function get_nullSafety():NullSafety
		return requireInitialized(_nullSafety, "nullSafety");

	/** The span of the lambda being typed as a call's argument, which runs during the call (`CallArguments.typeCallArgument`). */
	public var immediateLambda:Null<SourceSpan> = null;

	/** Whether a body is being typed. */
	public inline function hasBody():Bool
		return bodyContexts.length > 0;

	/**
	 * A shared generated implementation belongs to the type, independently of which caller requested it. A helper placed at a
	 * declaration holds positions in that declaration: the unit being typed reads its place and text (`FactAspect.Location`), so a
	 * helper kept from the last build is made again once the declaration moves or changes, not when the rest of its file does.
	 */
	public inline function helperSpan(type:CompilerType, fallback:SourceSpan):SourceSpan
		return env.helperSpan(type, fallback, declarations, classDecls, enumDecls, reads());

	public function bindSemantic(semantic:SemanticProgram,
			?defaultValueType:DeclarationTypeTable.DefaultValueType,
			?typing:DeclarationTypeTable.DeclarationTyping, ?moduleKeys:Array<DeclarationKeys.ModuleDeclarationKeys>,
			checkKeys:Bool = false, ?cachedKeys:DeclarationKeys):Void {
		resolvedNames.clear();
		constants.clearEnumAbstractValues();
		env.bindSemantic(semantic);

		declarations = env.declarations;
		borrowedViews = new compiler.types.analysis.BorrowedViews(declarations);
		// Every reader of a declaration's type asks the program's table from here on.
		types = new DeclarationTypeTable(declarations.declaredTypes, semantic, defaultValueType, this, typing,
			moduleKeys, checkKeys, null, cachedKeys);
		declarations.bindTypes(types);
		relations = env.relations;
		signatures = env.signatures;
		enumDecls = env.enumDecls;
		enumAbstractDecls = env.enumAbstractDecls;
	}

	/**
		The enums declared in the file at `path`. A bare case name resolves against its own file's enums, so this replaces
		a scan of every enum in the program for each identifier typed. `declarations.enums` is final, so the index lasts
		until the next `bindSemantic`.
	 **/
	public inline function enumsInFile(path:String):Array<{name:String, declaration:compiler.syntax.Ast.AstEnum}>
		return env.enumsInFile(path, enumDecls, declarations != null && declarations.isLazy(), reads());

	/**
	 * The enum abstracts declared in the file at `path`. A bare value name with no expected type resolves
	 * against them, its own abstract's and the imported ones (which name resolution qualifies), as in Haxe.
	 */
	public inline function enumAbstractsInFile(path:String):ReadonlyArray<compiler.syntax.Ast.AstAbstract>
		return env.enumAbstractsInFile(path, enumAbstractDecls, declarations != null && declarations.isLazy(),
			reads());

	public function bindNominalDeclarations():Void {
		resolvedNames.clear();
		env.bindNominalDeclarations();
		interfaceDecls = env.interfaceDecls;
		classDecls = env.classDecls;
		borrowedViews = new compiler.types.analysis.BorrowedViews(declarations);
	}

	/** `@:pure` on a function, or on the class of a static method, promises no observable writes.
	 * Calls to annotated or inferred-pure functions keep flow facts about captured locals, mutable fields and map entries.
	 *
	 * The unit being typed reads the answer (`FactAspect.Purity`): typed bodies are cached between incremental compiles, so a
	 * later compile whose purity answer for `name` changed types this body again, even though its own source did not change.
	 * A specialization, as a typed call names its callee, answers as the generic function it is made from.
	 */
	public function isPureCall(name:String):Bool {
		if (name.byteLength() > 0 && name.utf8Bytes().get(0) == "$".code) {
			if (isProvisionalName(name))
				return false;
			name = compiler.semantic.GeneratedNames.specializationOrigin(name);
		}
		return env.isPureCall(name, signatures, classDecls, reads());
	}

	/**
	 * Whether `name` stands for a helper's name until its type is known (`representedName`, `MonomorphFrames.knownName`). No fact is
	 * known of it, so a call of it can have any effect; and it is no read, as its number counts what this process typed before it,
	 * so that a restart would record another.
	 */
	static inline function isProvisionalName(name:String):Bool
		return name.startsWith(PARAMETER_NAME_PREFIX) || MonomorphFrames.isProvisionalName(name);

	/**
	 * Records that the unit being typed read what `unit` gave an unannotated declaration: its result and arguments, or its field's
	 * type (`DeclarationTypeTable`), which change with whatever `unit` read.
	 */
	public function readUnit(unit:String):Void {
		var recorder = unitRecorder();
		if (recorder != null)
			recorder.read(FactAspect.Unit, unit);
	}

	/** A value method can have global effects without writing its receiver. */
	public inline function isReadOnlyReceiver(name:String):Bool
		return !isProvisionalName(name) && env.isReadOnlyReceiver(name, reads());

	/** Whether writes through a binding may update the binding itself rather than a referenced object. */
	public function mayHoldValue(type:Null<compiler.syntax.Ast.AstType>,
			initializer:Null<compiler.syntax.Ast.AstExpression>):Bool {
		if (type != null && (switch (type) {
			case InferredType: false;
			default: true;
		})) {
			var resolved:Null<CompilerType> = null;
			try {
				resolved = declarations.resolve(type, null, currentContext.typeSubstitutions);
			} catch (_:compiler.core.Diagnostic.CompileError) {
				// The normal typing pass reports invalid or inferred annotations with the right source context.
				return true;
			}
			if (resolved == null)
				return true;
			return valueStorageType(resolved);
		}
		return switch initializer {
			case New(name, _,
				_) if (classDecls.exists(name)): relations.isValueClass(TInstance(NominalKind.Class,
				DeclarationId.of(name), []));
			case ObjectInitializer(target, _, _): mayHoldValue(null, target);
			case ArrayLiteral(_, _), ObjectLiteral(_, _), Lambda(_, _, _, _): false;
			default: true;
		};
	}

	function valueStorageType(type:CompilerType):Bool
		return switch type {
			case TNullable(element), TAbstract(_, _, element): valueStorageType(element);
			case TInstance(NominalKind.Class, name, _): !classDecls.existsById(name.symbol)
				|| relations.isValueClass(type);
			case TDynamic, TTypeParameter(_, _): true;
			default: false;
		};

	/** Storage analysis runs before expression typing; unknown receivers conservatively retain place writes. */
	public function mayBeKeyPath(type:Null<compiler.syntax.Ast.AstType>,
			initializer:Null<compiler.syntax.Ast.AstExpression>):Bool {
		if (type != null && (switch type {
			case InferredType: false;
			default: true;
		})) {
			try {
				return switch declarations.resolve(type, null, currentContext.typeSubstitutions) {
					case TKeyPath(_, _, _), TDynamic, TTypeParameter(_, _): true;
					default: false;
				};
			} catch (_:compiler.core.Diagnostic.CompileError)
				return true;
		}
		return switch initializer {
			case New(_, _, _), ObjectInitializer(_, _, _), ArrayLiteral(_, _), ObjectLiteral(_, _),
				Lambda(_, _, _, _): false;
			default: true;
		};
	}

	static final EMPTY_BINDINGS:ReadonlyArray<compiler.types.analysis.Scope.LocalBinding> = [];

	/** The visible locals a closure can write, so a call can change: the innermost of each name. */
	public function closureWritableBindings(scope:Scope):ReadonlyArray<compiler.types.analysis.Scope.LocalBinding> {
		var storage = currentContext.storage;
		if (!storage.hasClosureWrites())
			return EMPTY_BINDINGS;
		return scope.visibleBindings(storage.isClosureWrite);
	}

	/** An impure call may invoke an escaped closure, including one forwarded through a named function. */
	public function invalidateUnknownCall(scope:Scope):Void {
		if (currentContext.storage.hasClosureWrites())
			for (captured in closureWritableBindings(scope))
				scope.invalidateBinding(captured);
		scope.invalidateAllExpressions();
	}

	public function invalidateCallEffects(name:String, scope:Scope):Void {
		if (!isPureCall(name))
			invalidateUnknownCall(scope);
	}

	/**
		Forgets in `scope` what a call of `setter`, the setter of instance property `property`, can change. An inline setter
		cannot be overridden and its body is part of the call, so it forgets only the fields that body stores to.
	 */
	public function invalidateSetterEffects(setter:String, property:String, scope:Scope):Void {
		if (isPureCall(setter))
			return;
		var fields = inlineSetterStores(setter, property);
		if (fields == null) {
			invalidateUnknownCall(scope);
			return;
		}
		for (field in fields)
			scope.invalidateField(field);
	}

	function inlineSetterStores(setter:String, property:String):Null<Array<String>> {
		var fn = signatures.get(setter), owner = compiler.core.QualifiedName.parent(setter);
		if (fn == null || fn.isInline != true || owner == null)
			return null;
		readBody(setter);
		var found = compiler.types.analysis.PurityInference.setterStores(localPurityInference(), fn, owner, property),
			recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.Members, owner);
		return found == null || !dependenciesArePure(found.dependencies) ? null : found.fields;
	}

	/** Annotated functions and read-only compiler intrinsics; the inference seeds from these. */
	public function isAnnotatedPure(name:String):Bool
		return env.isAnnotatedPure(name, signatures, classDecls);

	/** Static and module functions inferred pure by `PurityInference`. */
	public var inferredPureFunctions(get, set):Map<String, Bool>;

	inline function get_inferredPureFunctions():Map<String, Bool>
		return env.inferredPureFunctions;

	inline function set_inferredPureFunctions(value:Map<String, Bool>):Map<String, Bool>
		return env.inferredPureFunctions = value;

	var localPurity:Null<compiler.types.analysis.PurityInference> = null;

	/**
	 * Whether calling this local function can change state that flow facts describe. Its body is read like any other
	 * function's: no direct effects and only pure callees, judged against the answers this session already gives.
	 */
	public function localFunctionIsPure(local:compiler.types.analysis.Scope.LocalFunction, owner:Null<String>):Bool
		return bodyIsPure(local.arguments, local.body, local.outerLocals, owner);

	/** Whether `fn`, the program's function `name` with another body, is pure as `PurityInference` infers it, against the answers now. */
	public function functionIsPure(fn:AstFunction, name:String):Bool {
		var dependencies = localPurityInference().dependenciesOf(fn, name);
		return dependencies != null && dependenciesArePure([for (dependency in dependencies.keys()) dependency]);
	}

	/** Whether running these statements can change state flow facts describe; `outerLocals` are locals it may freely write. */
	public function bodyIsPure(arguments:Array<AstArgument>,
			body:Array<compiler.syntax.Ast.AstStatement>, outerLocals:Array<String>,
			owner:Null<String>, ?privateMaps:Array<String>):Bool {
		var dependencies = compiler.types.analysis.PurityInference.localBodyDependencies(localPurityInference(),
			arguments, body,
			owner == null ? "$local" : owner + ".$local", outerLocals, privateMaps);
		return dependencies != null && dependenciesArePure(dependencies);
	}

	/**
		For a loop body: the fields it stores to and whether it stores to an element (array or map), when that is all
		it does to state anyone else can see; null when it may have any other effect.
	 */
	public function bodyStoresColumnar(body:compiler.syntax.AstBody, start:Int, count:Int,
			extraExprId:compiler.syntax.AstBody.AstExprId, outerLocals:Array<String>, owner:Null<String>,
			?privateMaps:Array<String>, ?outerArrays:Array<String>, ?outerMaps:Array<String>):Null<{
				fields:Array<String>,
				indexed:Bool
			}> {
		var found = compiler.types.analysis.PurityInference.localBodyStoresColumnar(localPurityInference(), body, start,
			count, extraExprId, owner == null ? "$local" : owner + ".$local", outerLocals, privateMaps, outerArrays,
			outerMaps);
		if (found == null || !dependenciesArePure(found.dependencies))
			return null;
		return {fields: found.fields, indexed: found.indexed};
	}

	public function bodyStores(body:Array<compiler.syntax.Ast.AstStatement>, outerLocals:Array<String>,
			owner:Null<String>, ?privateMaps:Array<String>,
			?outerArrays:Array<String>, ?outerMaps:Array<String>):Null<{
				fields:Array<String>,
				indexed:Bool
			}> {
		var found = compiler.types.analysis.PurityInference.localBodyStores(localPurityInference(), body,
			owner == null ? "$local" : owner + ".$local",
			outerLocals, privateMaps, outerArrays, outerMaps);
		if (found == null || !dependenciesArePure(found.dependencies))
			return null;
		return {fields: found.fields, indexed: found.indexed};
	}

	function localPurityInference():compiler.types.analysis.PurityInference {
		var inference = localPurity;
		if (inference == null) {
			inference = env.createLocalPurity(signatures, classDecls, enumDecls, this);
			localPurity = inference;
		}
		return inference;
	}

	function dependenciesArePure(dependencies:Array<String>):Bool {
		for (key in dependencies)
			// Typing a string conversion clears no facts either, so neither does depending on one.
			if (key != compiler.types.analysis.PurityInference.TO_STRING
				&& !(isPureCall(key) || isNoReturnCall(key)))
				return false;
		return true;
	}

	/**
	 * Takes the pure functions as already inferred, over the program this session types, and the tables of the inference that found
	 * them (`ProgramFacts.inference`); `check` (`--check-reuse`) compares those with tables made from this session's declarations.
	 */
	public function usePureFunctions(known:Map<String, Bool>,
			@:escaping inference:Null<() -> Null<compiler.types.analysis.PurityInference.PurityTables>>,
			check:Bool):Void {
		localPurity = null;
		env.usePureFunctions(known, inference, check);
	}

	public function inferPureFunctions():Void {
		localPurity = null;
		env.inferPureFunctions(this);
	}

	public function isTypeName(name:String):Bool
		return classDecls.has(name) || interfaceDecls.has(name) || enumDecls.has(name)
			|| declarations.abstracts.has(name) || enumAbstractName(name) != null;

	public inline function hasPureAnnotation(name:String):Bool
		return env.hasPureAnnotation(name, signatures, classDecls);

	/** Whether a call to `name` was typed as never returning; recorded the same way as `isPureCall`. */
	public inline function isNoReturnCall(name:String):Bool
		return !isProvisionalName(name) && env.isNoReturnCall(name, reads());

	/** Selects and registers the class a map of `key` to `value` is an instance of (`mapOwner`); null when it has none. */
	public function mapName(key:CompilerType, value:CompilerType):Null<String> {
		var owner = mapOwner(key, value);
		if (owner != null) {
			runtimeDependencyTracker.record(currentContext.name, owner);
			representation.specializedMapOwner(owner, key, value);
		}
		return owner;
	}

	public inline function isPayloadEnumKey(key:CompilerType):Bool
		return env.isPayloadEnumKey(key, enumDecls);

	public inline function specializedMapKey(key:CompilerType):CompilerType
		return env.specializedMapKey(key, enumDecls);

	/**
	 * The class a map of `key` to `value` is an instance of: `HashMap` for a key it hashes (`RuntimeType.isBuiltinMapKey`, or a
	 * `Hashable`, which a payload enum key must be), `ObjectMap` for a class or structure key compared by identity, else null.
	 */
	public function mapOwner(key:CompilerType, value:CompilerType):Null<String> {
		var hashable = DeclaredConformance.has(this, key, StdlibNames.HASHABLE);
		if (isPayloadEnumKey(key))
			return hashable ? StdlibNames.HASH_MAP : null;
		if (hashable || RuntimeType.isBuiltinMapKey(key))
			return StdlibNames.HASH_MAP;
		return switch key {
			case TInstance(NominalKind.Class | NominalKind.Interface, _, _) if (!relations.isStruct(key)):
				StdlibNames.OBJECT_MAP;
			case TAnonymous(_, _): StdlibNames.OBJECT_MAP;
			default: null;
		};
	}

	/** The value type a `HashMap`-owned map of `value` entries stores them as (`RuntimeType.mapStoredValue`). */
	public function mapStoredValue(value:CompilerType):CompilerType
		return RuntimeType.mapStoredValue(value, relations.isValueClass);

	/**
	 * Records the use of `type` (a structure use, or with `isEnum` an enum use) for the elaboration pass when it names a type
	 * parameter, and returns whether it did: what such a type reaches is registered for the types the pass substitutes
	 * (`elaborateParameterUses`), not for the parameter.
	 */
	public function deferParameterUse(type:CompilerType, isEnum:Bool):Bool {
		var resolved = compiler.types.Monomorphs.resolve(type);
		if (!TypeRepresentation.mentionsTypeParameter(resolved))
			return false;
		output.deferParameterUse(resolved, isEnum);
		return true;
	}

	/**
	 * Registers the uses recorded since `from` (`deferParameterUse`) for the types `map` gives them: one that still names a type
	 * parameter is an enclosing elaboration's (a local generic function's in a generic body), recorded again.
	 */
	public function elaborateParameterUses(from:Int, map:(CompilerType) -> CompilerType):Void
		for (use in output.takeParameterUses(from)) {
			var type = map(use.type);
			if (use.isEnum)
				enumRepresentations.discover(type);
			else
				anonymousTypeRegistry.register(type);
		}

	public function enterBody(name:String, ?typeSubstitutions:Map<String, CompilerType>, ?ownerOverride:String,
			?sourceFunctionName:String):TypingContext
		return enter(name, typeSubstitutions, ownerOverride, sourceFunctionName, true);

	/** The type a generated helper for values of `type` is named and keyed by: closed (`MonomorphFrames.closeReached`). */
	public function helperType(type:CompilerType):CompilerType
		return monomorphs.closeReached(type);

	/**
	 * Whether `type`, as the code being typed stands for it (`represented`), names a type parameter: code whose form depends on it
	 * is then the elaboration pass's to make (`represent`).
	 */
	public function namesParameter(type:CompilerType):Bool
		return TypeRepresentation.mentionsTypeParameter(represented(compiler.types.Monomorphs.resolve(type)));

	/**
	 * Code of type `type`, at `span`, that the elaboration pass makes of `valueIds` (as typed) and `types` (what its form depends
	 * on) for each representation of the body's type parameters: `makeId` makes it in this body's context as typing it there with
	 * those types stood for would (`elaborateDecisionId`). Until then the analyses read it as `shape` gives (`DecisionShape`).
	 */
	public function representId(b:compiler.types.TypedBody.TypedBodyBuilder, types:Array<CompilerType>,
			valueIds:Array<compiler.types.TypedBody.TypedExprId>, shape:compiler.types.TypedAst.DecisionShape,
			type:CompilerType, span:compiler.core.Source.SourceSpan,
			@:escaping makeId:(compiler.types.TypedBody.TypedBodyBuilder, Array<CompilerType>,
		Array<compiler.types.TypedBody.TypedExprId>) -> compiler.types.TypedBody.TypedExprId):compiler.types.TypedBody.TypedExprId {
		// What makes the code, later, may read a scope of the body.
		compiler.types.analysis.ScopePool.worker().keep();
		var decision = new compiler.types.TypedAst.ParameterDecision(types, currentContext, shape, makeId),
			viewId = compiler.types.TypedAst.ParameterDecision.viewId(b, shape, valueIds, type, span);
		return b.emitParameterOperationIds(Represented(decision), b.commitExprIds([viewId]), 1, type, span);
	}

	/**
	 * What `decision` makes of `valueIds` (`representId`) where `map` gives what the body's type parameters stand for: made in the
	 * body's context, whose types are then `map`'s (`TypingContext.localTypeRepresentation`).
	 */
	public function elaborateDecisionId(b:compiler.types.TypedBody.TypedBodyBuilder,
			decision:compiler.types.TypedAst.ParameterDecision,
			valueIds:Array<compiler.types.TypedBody.TypedExprId>,
			@:escaping map:(CompilerType) -> CompilerType):compiler.types.TypedBody.TypedExprId {
		var context = decision.context, previous = context.localTypeRepresentation;
		context.localTypeRepresentation = map;
		try {
			var made = withLexicalContext(context, () -> decision.makeId(b, decision.types, valueIds));
			context.localTypeRepresentation = previous;
			return made;
		} catch (error:Exception) {
			context.localTypeRepresentation = previous;
			throw error;
		}
	}

	/** What a provisional name of `representedName` starts with. */
	public static inline final PARAMETER_NAME_PREFIX = "$parameter-name:";

	/** Numbers the provisional names of `representedName`. */
	var parameterNames = 0;

	/**
	 * The name `name` gives `type` (a helper's, which it requests), as the code being typed stands for it: once the type
	 * variables `type` mentions are filled (`MonomorphFrames.knownName`) unless `now`, and closed (`helperType`). Where `type`
	 * names a type parameter, the name is the elaboration pass's to give, for each type the parameter stands for: a provisional
	 * name until then (`elaborateParameterName`). An elaborated `Channel<Int>` body, typed with its own `T`, calls `isOk` of
	 * `Result<Int, ChannelError>`.
	 */
	public function representedName(type:CompilerType, @:escaping name:(CompilerType) -> String,
			now:Bool = false):String {
		function represented(known:CompilerType):String {
			var closed = helperType(known);
			if (!TypeRepresentation.mentionsTypeParameter(closed))
				return name(closed);
			var provisional = PARAMETER_NAME_PREFIX + parameterNames++;
			output.deferParameterName(provisional, closed, name);
			return provisional;
		}
		return now ? represented(type) : monomorphs.knownName(type, represented);
	}

	/**
	 * The name the provisional `provisional` (`representedName`) stands for in a body whose type parameters `map` substitutes:
	 * provisional again where the substituted type still names one, which an enclosing elaboration substitutes.
	 */
	public function elaborateParameterName(provisional:String, map:(CompilerType) -> CompilerType):String {
		var deferred = output.deferredParameterName(provisional);
		if (deferred == null)
			throw new InternalError('Unknown provisional name "$provisional"');
		return representedName(map(deferred.type), deferred.name, true);
	}

	/**
	 * `type` as the elaboration pass stands for it while it makes a decision of a body typed with its own `T`
	 * (`TypingContext.localTypeRepresentation`): what depends on the representation (whether a value is a struct, a member's
	 * owner specialization) is decided for the representation's type. `type` itself while typing.
	 */
	public function represented(type:CompilerType):CompilerType {
		var representation = currentContext.localTypeRepresentation;
		return representation == null ? type : representation(type);
	}

	/**
	 * Asks for a generated helper (`HelperRequests`). A helper is typed only from requests, so the code asking reads the helper's
	 * unit: when what the helper read changes, the code is typed again and asks for it again, as a fresh build does.
	 */
	public function requestHelper(request:HelperRequests.HelperRequest):Bool {
		var recorder = unitRecorder();
		if (recorder != null)
			HelperRequests.askUnits(request, recorder.askHelper);
		return output.requests.add(request);
	}

	/**
	 * Enters the body of generated helper `helper` of values of `type`, owned by its subject's declaration (`HelperRequests.subjectOrigin`);
	 * `ownerless` is the owner when the subject has none. No code that asked for the helper lends it a context: a fresh and a warm
	 * build type it alike, whoever asked first. What it reads is the helper's unit's (`typeHelper`).
	 */
	public function enterHelperBody(helper:String, type:CompilerType, ownerless:String):TypingContext {
		var subject = HelperRequests.originSubject(HelperRequests.subjectOrigin(type)),
			body = enter(helper, null, subject == null || subject == "" ? ownerless : subject, null, false);
		body.recordsReads = beginHelperReads(helper);
		body.helper = helper;
		body.madeAtEntry = madeBesidesRequests();
		return body;
	}

	/**
	 * Helper `helper` as the last build made it, placed at `span` (`helperSpan`), or null when it is made again. A helper is a
	 * unit: the last build's is kept while nothing it read changed (`RetainedFromPrevious.helpers`), its declaration is where it
	 * was in the same parse of its file (`helperSpan`), and typing it made nothing but the function and the helpers it asked for
	 * (`UnitReads.standalone`), which the prune keeps with it (`ProgramUnits`). Which code asks for it does not matter.
	 */
	public inline function keptHelper(helper:String, span:SourceSpan):Null<compiler.types.TypedAst.TypedFunction>
		return env.keptHelper(helper, span);

	/** The helpers the last build made that this one may keep (`keptHelper`). */
	public var keptHelpers(get, set):Null<Map<String, compiler.types.TypedAst.TypedFunction>>;

	inline function get_keptHelpers():Null<Map<String, compiler.types.TypedAst.TypedFunction>>
		return env.keptHelpers;

	inline function set_keptHelpers(value:Null<Map<String, compiler.types.TypedAst.TypedFunction>>):Null<Map<String, compiler.types.TypedAst.TypedFunction>>
		return env.keptHelpers = value;

	/** The structures attributed to units so far, which typing a helper can add to (`madeBesidesRequests`). */
	var anonymousUses = 0;

	/** The generic owners and enum specializations typing asked for so far, each time it asked (`madeBesidesRequests`). */
	var specializationsAsked = 0;

	/**
	 * Asks the output being typed for generic owner `owner`. Counted each time, as one asked for before is made again by a build
	 * whose code that asked first is kept: a helper that asks for one is made with it (`madeBesidesRequests`).
	 */
	public function requestOwner(owner:compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation):Void {
		specializationsAsked++;
		output.requestOwner(owner);
	}

	/** Asks the output being typed for enum specialization `name` of `type`, counted as `requestOwner` counts. */
	public function discoverEnum(name:String, type:CompilerType):Void {
		specializationsAsked++;
		output.discoverEnum(name, type);
	}

	/**
	 * How much typing has made that the program types or lists besides helper requests, with the specializations it asked for: what
	 * a standalone helper adds nothing to.
	 */
	function madeBesidesRequests():Int
		return programOutput.closureConversion.generatedFunctionCount() + representation.genericOwnerRequestCount()
			+ enumRepresentations.count() + keyPaths.definitions.size() + anonymousUses + specializationsAsked;

	/** Makes generated helper `helper` with `make`, recording what it reads as the helper's unit (`requestHelper`). */
	public function typeHelper<T>(helper:String, make:() -> T, reusable:Bool = false):T {
		var recorder = unitRecorder();
		if (recorder == null)
			return make();
		recorder.begin(helper, false);
		var before = reusable ? madeBesidesRequests() : -1;
		try {
			var made = make();
			if (reusable && madeBesidesRequests() == before)
				recorder.standalone.set(helper, true);
			recorder.end();
			return made;
		} catch (error:Exception) {
			recorder.end();
			throw error;
		}
	}

	function beginHelperReads(helper:String):Bool {
		var recorder = unitRecorder();
		if (recorder == null)
			return false;
		recorder.begin(helper, false);
		return true;
	}

	/** A new temporary of the body being typed. */
	public function temporary(name:String):compiler.syntax.Ast.TemporaryLocal
		return currentContext.temporaries.make(name);

	/** A temporary named `prefix` and its ordinal in the function being typed (`TemporaryNumbers.name`). */
	public function numberedTemporary(prefix:String):compiler.syntax.Ast.TemporaryLocal
		return temporary(temporaryName(prefix));

	/** `prefix` and the next ordinal in the function being typed, for a local made without a declaration (`TemporaryNumbers.name`). */
	public function temporaryName(prefix:String):String
		return currentContext.temporaries.name(prefix);

	function enter(name:String, typeSubstitutions:Null<Map<String, CompilerType>>, ownerOverride:Null<String>,
			sourceFunctionName:Null<String>, unit:Bool):TypingContext {
		var isLambda = LambdaName.is(name),
			// A specialization's `name` is generated (`$generic:...`); its declaration is `sourceFunctionName`, whose owner it
			// takes: its access rights and null-safety mode are the declaration's, whichever module asked for it.
			owner = codeOwner(ownerOverride != null ? ownerOverride : isLambda
				? currentContext.lexicalOwner : parentPath(sourceFunctionName ?? name)),
			source = sourceFunctionName != null ? sourceFunctionName : isLambda
				? currentContext.sourceFunctionName : null,
			body = new TypingContext(name, typeSubstitutions, owner, source,
				isLambda ? currentContext.temporaries : null),
			parent = bodyContexts.length == 0 ? null : currentContext;
		if (isLambda) {
			body.privateAccessDepth = currentContext.privateAccessDepth;
			body.generatedDepth = currentContext.generatedDepth;
			body.memberInitializer = currentContext.memberInitializer;
			body.resolution = currentContext.resolution;
			body.parameters = currentContext.parameters;
		}
		// A unit's outermost body: a top-level one, or a declaration's unit typed on demand inside another body.
		if (unit && (bodyContexts.length == 1 || (!output.shared && bodyContexts.length == output.baseDepth))) {
			programOutput.records.typedUnits.set(name, true);
			if (addedTypedUnits != null)
				addedTypedUnits.push(name);
			if (sharedReadDepths.length == 0 || sharedReadDepths[sharedReadDepths.length - 1] != bodyContexts.length)
				body.recordsReads = beginReads(name, false);
		}
		// It reads the body's own declaration (its metadata), which the body's unit records: before `beginReads`, the unit
		// that first asked for this body would record it, and a restart asks in another order.
		nullSafety.enter(body, parent);
		if (name.startsWith(DEFAULT_ARGUMENT_PREFIX))
			defaultArgumentDepth++;
		bodyContexts.push(body);
		return body;
	}

	/** Records a warning on the body being typed: the innermost one that is not a lambda, since a lambda is part of its function. */
	public function warn(diagnostic:Diagnostic):Void {
		var index = bodyContexts.length - 1;
		while (index > 0 && LambdaName.is(bodyContexts[index].name))
			index--;
		bodyContexts[index].warnings.push(diagnostic);
	}

	public function withLexicalContext<T>(context:TypingContext, run:() -> T):T {
		var depth = bodyContexts.length;
		if (currentContext != context)
			bodyContexts.push(context);
		try {
			var result = run();
			bodyContexts.truncate(depth);
			return result;
		} catch (error:Exception) {
			bodyContexts.truncate(depth);
			throw error;
		}
	}

	public function leaveBody(body:TypingContext):Void {
		if (currentContext != body)
			throw new InternalError("Body typing contexts must be left in stack order");
		bodyContexts.pop();
		var recorder = unitRecorder();
		if (body.recordsReads && recorder != null) {
			var helper = body.helper;
			if (helper != null && madeBesidesRequests() == body.madeAtEntry)
				recorder.standalone.set(helper, true);
			recorder.end();
		}
		if (body.name.startsWith(DEFAULT_ARGUMENT_PREFIX))
			defaultArgumentDepth--;
	}

	/** The declaration whose code a body of `owner` is: an abstract's, for its statics' storage class (`TypeStatics`). */
	static function codeOwner(owner:Null<String>):Null<String>
		return compiler.semantic.TypeStatics.ownerOf(owner) ?? owner;

	static inline function parentPath(path:String):Null<String>
		return compiler.core.QualifiedName.parent(path);
}
