package compiler.types.typing;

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
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;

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
		definitions:Array<{name:String, definition:KeyPathTyping.KeyPathDefinition}>,
		parameters:Array<{specialization:String, constants:Map<String, String>}>
	}>;
	final recoveredErrors:Null<Array<Diagnostic>>;
	final nullSafetyFindings:Null<Array<Diagnostic>>;
	final unitReads:Null<Array<{unit:String, targets:Array<String>, checkOnly:Bool}>>;
	final programUnits:Null<Array<String>>;
}

/** Where typing stood before a body: see `TypingSession.checkpoint`. */
typedef TypingCheckpoint = {
	final contexts:Int;

	/** How many units were recording their reads (`DeclarationReads.depth`). */
	final reads:Int;
	final outputs:Int;
	final output:TypingOutput;
	final defaultArgumentDepth:Int;
	final monomorphs:Int;
	final lintFacts:compiler.types.typing.UnitRecords.LintFactCounts;
	/** The body being typed, if any, and its counters, which typing that stops part way leaves raised. */
	final context:Null<TypingContext>;
	final loopDepth:Int;
	final privateAccessDepth:Int;
	final nullSafetyOffDepth:Int;
	final structureSwitches:Int;
	final nullSafetyFindings:Int;
}

/**
 * The typing state of one compilation: the program view bodies are typed against (declarations, relations, signatures,
 * representations, the facts about purity and no-return functions) and the body context stack, plus where typing writes:
 * the output of the unit being typed (`output`), merged into the program's (`programOutput`) in declaration order.
 */
class TypingSession implements compiler.types.analysis.PurityInference.PurityNames {
	/** The program's functions by name (`SemanticProgram.signatures`): a lookup reads the function's signature. */
	public var signatures = new DeclarationTable<AstFunction>(FactAspect.Signature, FactAspect.Signature,
		DeclarationPrints.KIND_FUNCTIONS);

	/**
	 * What the program knows of each method, by name. Its values are flat records, so they stay in a map: a lookup goes through
	 * `methodInfoOf`, which reads the method's signature.
	 */
	var methodInfo:Map<String, SemanticMethodInfo> = [];

	/**
	 * `signatures` and `methodInfo` by owner, then member name, as the program bound last has them; a lookup of a member reads its
	 * signature (`readSignature`).
	 */
	public var signaturesByOwner:Map<String, Map<String, AstFunction>> = [];

	public var signaturesByOwnerId:SymbolMap<Map<String, AstFunction>> = new SymbolMap();

	public var methodsByOwner:Map<String, Map<String, SemanticMethodInfo>> = [];

	public var methodsByOwnerId:SymbolMap<Map<String, SemanticMethodInfo>> = new SymbolMap();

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
		var dot = name.lastIndexOf(".");
		if (dot <= 0 || signatures.exists(name) || externals.exists(name))
			return name;
		var alias = declarations.aliases.get(name.substr(0, dot));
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
		return staticReference(target + name.substr(dot));
	}

	/** What the program knows of method `name`, or null: a read of its signature. */
	public function methodInfoOf(name:String):Null<SemanticMethodInfo> {
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.Signature, name);
		var found = methodInfo.get(name);
		if (found == null) {
			var miss = signatures.onMiss;
			if (miss != null) {
				miss(name);
				found = methodInfo.get(name);
			}
		}
		return found;
	}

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

	/** Records that the unit being typed read `aspect` of member `member` of `owner`. */
	public function readMember(aspect:FactAspect, owner:String, member:String):Void {
		var recorder = reads();
		if (recorder != null)
			recorder.readMember(aspect, owner, member);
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

	/** The program's static extensions (`StaticExtensions`), from the program bound last. */
	public var staticExtensions:compiler.semantic.StaticExtensionTable = compiler.semantic.StaticExtensionTable.empty();
	public final externals:Map<String, {arguments:Array<CompilerType>, result:CompilerType}>;
	public var classDecls:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstClass>;
	public var interfaceDecls:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstInterface>;
	public var enumDecls:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstEnum>;

	var enumsByFile:Null<Map<String, Array<{name:String, declaration:compiler.syntax.Ast.AstEnum}>>> = null;

	var enumAbstractsByFile:Null<Map<String, Array<compiler.syntax.Ast.AstAbstract>>> = null;

	public final enumRepresentations:EnumRuntimeRepresentations;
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
		var recorder = reads();
		resolvedNames.enter(recorder == null ? 0 : recorder.frameStamp);
		return resolvedNames;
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

	/** The checked bodies kept so far (`keepChecked`); `takeCheckedBodies` adds the abstracts' members nothing called. */
	final checkedBodies:Array<compiler.types.typing.TypingMetrics.CheckedBody> = [];

	/** The shared units of the non-generic abstracts' members typed for their errors (`GenericInstantiation.typeMemberBody`), by unit. */
	final memberBodies:Array<{unit:String, name:String}> = [];

	/**
	 * Keeps `typed`, checked as `unit` into `output`, and the lambdas written in it, with the lint facts `output` recorded, when
	 * checked bodies are kept.
	 */
	public function keepChecked(unit:String, ownerKind:compiler.types.Type.NominalKind,
			typed:Null<compiler.types.TypedAst.TypedFunction>,
			output:TypingOutput):Void {
		if (!keepsCheckedBodies)
			return;
		if (typed != null)
			checkedBodies.push({unit: unit, ownerKind: ownerKind, typed: typed});
		// The output is the body's alone, so each lambda it made is written in the body.
		for (index in 0...output.closureConversion.generatedFunctionCount()) {
			var made = output.closureConversion.generatedFunction(index);
			if (made.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda)
				checkedBodies.push({unit: unit, ownerKind: ownerKind, typed: made});
		}
		output.records.mergeLintFactsInto(programOutput.records);
	}

	/** Records that the member `unit` of a non-generic abstract was typed as the shared unit `name`, merged only if code calls it. */
	public function recordMemberBody(unit:String, name:String):Void
		if (keepsCheckedBodies)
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

	/**
	 * Starts typing a unit for its errors alone, into an output the caller drops: a body whose code is typed elsewhere (a generic
	 * abstract's member or a generic function, per specialization). A shared unit or a declaration's unit it types is the program's, as anywhere else.
	 */
	public function beginCheckUnit():TypingOutput
		return pushUnit(new TypingOutput(false, bodyContexts.length, true));

	function pushUnit(unit:TypingOutput):TypingOutput {
		outputs.push(output);
		output = unit;
		return unit;
	}

	public function endUnit(unit:TypingOutput):Void {
		if (output != unit)
			throw new InternalError("Typing outputs must be left in stack order");
		output = outputs.pop();
	}

	/**
	 * Records that the code being typed uses the shared unit `name`: a generic function specialization, an inline constant. What
	 * the shared unit read is read through it (`FactAspect.Unit`).
	 */
	public function useSharedUnit(name:String):Void {
		var recorder = reads();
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

	/** Where the reads of the units typed are recorded, or null where nothing records. */
	inline function reads():Null<compiler.semantic.DeclarationReads>
		return declarations == null ? null : declarations.reads;

	/**
	 * Starts recording the reads of `unit`, which reads what it is made from: its own signature and body, a field's initializer,
	 * or the body and signature of the generic function a specialization is made from. `checkOnly` when the unit is typed for its
	 * errors alone (`beginCheckUnit`).
	 */
	function beginReads(unit:String, checkOnly:Bool):Bool {
		var recorder = reads();
		if (recorder == null)
			return false;
		recorder.begin(unit, checkOnly);
		var field = compiler.semantic.InitializerUnit.field(unit);
		if (field != null)
			recorder.read(FactAspect.Initializer, field);
		else if (StringTools.startsWith(unit, INLINE_CONSTANT_PREFIX))
			recorder.read(FactAspect.Initializer, unit.substr(INLINE_CONSTANT_PREFIX.length));
		else {
			var origin = compiler.semantic.GeneratedNames.specializedFunction(unit);
			recorder.read(FactAspect.Signature, origin);
			recorder.read(FactAspect.Body, origin);
			// A function is typed against the types its own signature names, whatever their kind: their members are its reads too.
			// Its callers read only the typedefs and abstracts the signature expands (`DeclarationFacts.setDependencies`).
			if (!recorder.unitsOnly) {
				var facts = recorder.facts, named = facts.dependenciesOf(facts.id(FactAspect.Signature, origin));
				if (named != null)
					for (shape in named)
						recorder.read(FactAspect.Members, facts.name(shape));
			}
			// A constructor starts with its class's instance field initializers, each typed as a unit of its own.
			if (StringTools.endsWith(origin, CONSTRUCTOR_SUFFIX)) {
				var owner = origin.substr(0, origin.length - CONSTRUCTOR_SUFFIX.length),
					declaration = classDecls == null ? null : classDecls.entry(owner);
				if (declaration != null) {
					recorder.read(FactAspect.Members, owner);
					for (method in declaration.methods)
						if (!method.isStatic && method.isDynamic == true)
							recorder.readMember(FactAspect.Signature, owner, method.name);
					for (field in declaration.fields)
						if (!field.isStatic && field.initializer != null) {
							recorder.readMember(FactAspect.Initializer, owner, field.name);
							recorder.read(FactAspect.Unit, compiler.semantic.InitializerUnit.of(owner, field.name));
						}
				}
			}
		}
		return true;
	}

	static inline final CONSTRUCTOR_SUFFIX = ".new";

	/** The body depths at which a shared unit records its reads: the body it enters there is the shared unit's, not a unit of its own. */
	final sharedReadDepths:Array<Int> = [];

	function beginSharedReads(name:String):Bool {
		if (!beginReads(name, output.checkOnly))
			return false;
		sharedReadDepths.push(bodyContexts.length);
		return true;
	}

	function endSharedReads(recording:Bool):Void
		if (recording) {
			sharedReadDepths.pop();
			reads().end();
		}

	/**
	 * Records what a unit the typer makes without typing a body reads (a constructor made of its class's field initializers): what
	 * it is made from, as `enterBody` records for a body.
	 */
	public function recordComposedUnit(unit:String):Void
		if (beginReads(unit, false))
			reads().end();

	/** The name prefix of an inline constant's shared unit (`InlineConstantResolver`). */
	public static inline final INLINE_CONSTANT_PREFIX = "$inline:";

	/**
	 * Types the shared unit `name` with `type`, into an output of its own when a unit is being typed. Call `useSharedUnit` first:
	 * the shared unit's output is merged where its first user in declaration order used it, whichever body typed it. With
	 * `checkOnly`, the unit is typed for its errors alone (`beginCheckUnit`): a specialization for type parameters of a body
	 * being checked, which no program code can call. With `unused`, no code has used it yet, so it is typed into an output of its
	 * own even outside any unit: it is merged only if code uses it.
	 */
	public function typeSharedUnit(name:String, type:() -> Void, checkOnly:Bool = false, unused:Bool = false):Void {
		if (output == programOutput && !checkOnly && !unused) {
			var recording = beginSharedReads(name);
			try {
				type();
			} catch (error:haxe.Exception) {
				endSharedReads(recording);
				throw error;
			}
			endSharedReads(recording);
			return;
		}
		var unit = new TypingOutput(true, bodyContexts.length, checkOnly);
		sharedOutputs.set(name, unit);
		if (addedSharedOutputs != null)
			addedSharedOutputs.push({name: name, output: unit});
		outputs.push(output);
		output = unit;
		var recording = beginSharedReads(name);
		try {
			type();
		} catch (error:haxe.Exception) {
			endSharedReads(recording);
			endUnit(unit);
			throw error;
		}
		endSharedReads(recording);
		endUnit(unit);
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
		var unit = beginUnit(), keyPathCount = Lambda.count(keyPaths.definitions), recorder = reads();
		if (recorder != null) {
			recorder.begin(name, false);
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
		var typed = try type() catch (error:haxe.Exception) {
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
					recorder.read(FactAspect.Unit, compiler.semantic.InitializerUnit.of(name, field.name));
			recorder.end();
		}
		endUnit(unit);
		mergeUnits([unit]);
		return {typed: typed, output: Lambda.count(keyPaths.definitions) == keyPathCount ? unit : null};
	}

	/**
	 * Types the shape of owner specialization `name` (`ProgramTyper.typeOwnerShape`) in a unit of its own, merged at once: what it
	 * reads is the specialization's, as when the drain types it, and what it asks for is the program's, not the requesting body's.
	 */
	public function typeOwnerShape(name:String, origin:compiler.syntax.Ast.AstClass,
			type:() -> compiler.types.TypedAst.TypedClass):compiler.types.TypedAst.TypedClass {
		var unit = beginUnit(), recorder = reads();
		if (recorder != null) {
			recorder.begin(name, false);
			recorder.read(FactAspect.Shape, origin.name);
			recorder.read(FactAspect.Members, origin.name);
			for (method in origin.methods)
				if (!method.isStatic)
					recorder.readMember(FactAspect.Signature, origin.name, method.name);
		}
		var typed = try type() catch (error:haxe.Exception) {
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

	/**
	 * Keeps the specialization an earlier build typed (`typeOwnerSpecialization`), whose `output` is merged into the program's as
	 * typing it again would merge it: what it asked for is asked for again, the structures it met are the program's, and the
	 * owners it asked for keep the aliases they had in that build's program (`aliases`).
	 */
	public function keepOwnerSpecialization(output:TypingOutput, aliases:Map<String, String>):Void {
		mergeUnits([output]);
		output.records.forEachAnonymousType((name, fields) -> ProgramTypeUses.addStructure(this, name, fields));
		representation.restoreGenericOwnerAliases(aliases, [
			for (index in 0...output.ownerCount())
				output.owner(index).name => true
		]);
	}

	/**
	 * The errors typing recovered from, in the order they were met: one per body (a function, a field initializer) whose typing
	 * failed. The program typer goes on with the next body, then fails with all of them (`failIfRecovered`).
	 */
	public final recoveredErrors:Array<Diagnostic> = [];

	/** Whether to record `UnitRecords.lambdaTrailingValues`: `CompileOptions.lambdaTrailingValues`. */
	public var recordsLambdaTrailingValues = false;

	/**
	 * Where typing stands, to come back to when what is typed next fails: between bodies (`recover`), or between the statements
	 * of a body (`BodyTyper.typeStatements`).
	 */
	public function checkpoint():TypingCheckpoint {
		var context = bodyContexts.length == 0 ? null : currentContext;
		var recorder = reads();
		return {
			contexts: bodyContexts.length,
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
			structureSwitches: context == null
				|| context.structureSwitches == null ? 0 : context.structureSwitches.length,
			nullSafetyFindings: nullSafety.findings.length
		};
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
		var recorder = reads();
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
		recordNullSafetyFindings();
		if (recoveredErrors.length == 0)
			return;
		var table = types, checked = takeCheckedBodies();
		throw new TypingFailure(recoveredErrors.copy(), typed, programOutput.records.unboundLocals.copy(),
			programOutput.records.nonExceptionThrows.copy(), programOutput.records.lambdaTrailingValues.copy(),
			table == null ? [] : table.knownFieldTypes(),
			table == null ? [] : table.typedSignatures(), checked);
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

	final anonymousTypeRegistry:AnonymousTypeRegistry;

	/**
	 * The unit the anonymous types used here belong to: the unit's outermost body, or null for the user of the shared unit being
	 * typed. A declaration's unit typed on demand begins inside the body that needed its type, and its outermost body is its own.
	 */
	function anonymousUnit():Null<String>
		return output.shared && output.baseDepth >= 2 ? null : bodyContexts[output.shared ? 1 : output.baseDepth].name;

	/** The type variables of the bodies being typed; see `Monomorphs`. */
	public final monomorphs:MonomorphFrames;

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
	public final syntaxResolutions = new SyntaxResolutions();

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

	/** Records a newly registered anonymous type on a parallel worker for declaration-order merging. */
	public inline function noteAddedAnonymousType(name:String,
			fields:Array<compiler.types.Type.AnonymousField>):Void
		if (addedAnonymousTypes != null)
			addedAnonymousTypes.push({name: name, fields: fields});

	public final genericSpecializations:GenericSpecializationRegistry;
	public final nativeAbiTarget:String;
	public final nativeLayoutsByName:Map<String, TypedNativeLayout>;
	public final nativeLayoutsById:SymbolMap<TypedNativeLayout>;
	public final emittedGenericBodies:Map<String, Bool> = [];
	public final noReturnFunctions:Map<String, Bool>;
	public final runtimeDependencyTracker = new RuntimeDependencyTracker();

	public final flagsMasks:Map<String, haxe.Int64>;

	public final cNativeFunctions:Map<String, Bool>;

	/** Registers a native layout in both string and `SymbolId` lookup tables. */
	public inline function registerNativeLayout(name:String, layout:TypedNativeLayout):Void {
		nativeLayoutsByName.set(name, layout);
		nativeLayoutsById.set(SymbolTable.intern(name), layout);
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

	public final representation:TypeRepresentation;

	public var currentContext(get, never):TypingContext;

	inline function get_currentContext():TypingContext
		return bodyContexts[bodyContexts.length - 1];

	/** Whether a body is being typed, so `currentContext` is its context. */
	public function inBody():Bool
		return bodyContexts.length > 0;

	/** Helpers requested while checking defaults belong to the callee's real function, not its pseudo-body. */
	public function generatedFunctionOrigin():String {
		var name = currentContext.name;
		return StringTools.startsWith(name, DEFAULT_ARGUMENT_PREFIX)
			? name.substr(name.indexOf(DEFAULT_ARGUMENT_SEPARATOR) + 1) : name;
	}

	/** The name prefix of the pseudo-body a default argument value is typed in. */
	public static inline final DEFAULT_ARGUMENT_PREFIX = "$default:";

	static inline final DEFAULT_ARGUMENT_SEPARATOR = "|";

	/**
	 * The pseudo-body a default of `declaration` is typed in for `caller`. It is named after both, so what it numbers (its
	 * adapters, its lambdas) belongs to the caller's unit and does not depend on which other caller typed the default first.
	 */
	public static function defaultArgumentBody(caller:String, declaration:String):String
		return DEFAULT_ARGUMENT_PREFIX + caller + DEFAULT_ARGUMENT_SEPARATOR + declaration;

	public function new(externals:Null<Map<String, {arguments:Array<CompilerType>, result:CompilerType}>>,
			specializations:Null<GenericSpecializationRegistry>, ?nativeAbiTarget:String,
			?workerSource:TypingSession) {
		output = programOutput;
		if (workerSource != null) {
			this.externals = workerSource.externals;
			this.genericSpecializations = workerSource.genericSpecializations.copy();
			this.nativeAbiTarget = workerSource.nativeAbiTarget;
			this.nativeLayoutsByName = workerSource.nativeLayoutsByName;
			this.nativeLayoutsById = workerSource.nativeLayoutsById;
			this.noReturnFunctions = workerSource.noReturnFunctions;
			this.flagsMasks = workerSource.flagsMasks;
			this.cNativeFunctions = workerSource.cNativeFunctions;
			this.keyPaths = workerSource.keyPaths.workerCopy();
			this.anonymousTypeRegistry = new AnonymousTypeRegistry(this);
			this.monomorphs = new MonomorphFrames(anonymousTypeRegistry.register);
			this.representation = new TypeRepresentation(this);
			this.representation.seedFrom(workerSource.representation);
			this.enumRepresentations = new EnumRuntimeRepresentations(this);
			this.nullSafety = new NullSafety(this);
			this.nullSafety.rules = workerSource.nullSafety.rules;
			var workerReads = workerSource.declarations.reads == null ? null : new compiler.semantic
				.DeclarationReads(new compiler.semantic.DeclarationFacts(new compiler.query.QueryDatabase()),
				true);
			this.declarations = workerSource.declarations.workerClone(workerReads);
			this.relations = new TypeRelations(this.declarations);
			this.signatures = workerSource.signatures.withReads(workerReads);
			this.methodInfo = workerSource.methodInfo;
			this.signaturesByOwner = workerSource.signaturesByOwner;
			this.signaturesByOwnerId = workerSource.signaturesByOwnerId;
			this.methodsByOwner = workerSource.methodsByOwner;
			this.methodsByOwnerId = workerSource.methodsByOwnerId;
			this.staticExtensions = workerSource.staticExtensions;
			this.classDecls = this.declarations.classes;
			this.interfaceDecls = this.declarations.interfaces;
			this.enumDecls = this.declarations.enums;
			this.enumAbstractDecls = this.declarations.enumAbstracts;
			this.enumsByFile = workerSource.enumsByFile;
			this.enumAbstractsByFile = workerSource.enumAbstractsByFile;
			this.helperSpans = workerSource.helperSpans;
			this.inferredPureFunctions = workerSource.inferredPureFunctions;
			this.localPurity = compiler.types.analysis.PurityInference.create(signatures.withoutReads(),
				classDecls.withoutReads(), enumDecls.withoutReads(), this, workerSource.localPurity);
			this.recordsLambdaTrailingValues = workerSource.recordsLambdaTrailingValues;
			this.keptHelpers = workerSource.keptHelpers;
			this.declaresFunction = workerSource.declaresFunction;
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
			return;
		}
		this.externals = externals == null ? [] : externals;
		this.genericSpecializations = specializations == null ? new GenericSpecializationRegistry() : specializations;
		this.nativeAbiTarget = nativeAbiTarget == null ? "portable-abi64" : nativeAbiTarget;
		this.nativeLayoutsByName = [];
		this.nativeLayoutsById = new SymbolMap();
		this.noReturnFunctions = [];
		this.flagsMasks = [];
		this.cNativeFunctions = [];
		this.keyPaths = new KeyPathState();
		anonymousTypeRegistry = new AnonymousTypeRegistry(this);
		this.monomorphs = new MonomorphFrames(anonymousTypeRegistry.register);
		this.representation = new TypeRepresentation(this);
		this.enumRepresentations = new EnumRuntimeRepresentations(this);
		this.nullSafety = new NullSafety(this);
	}

	/** Pre-warms every lazy read-only cache so parallel workers can share the underlying tables safely. */
	public function prewarmForParallel():Void {
		declarations.prewarmForParallel();
		declarations.bindTableMaterializer(signatures);
		enumsInFile("");
		enumAbstractsInFile("");
		localPurityInference();
	}

	/** Creates a lightweight worker-local session sharing all immutable tables from this session. */
	public function workerClone():TypingSession
		return new TypingSession(null, null, null, this);

	/** Binds the worker's `DeclarationTypeTable` overlay after its `BodyTyper` is constructed. */
	public function bindWorkerTypes(parentTypes:DeclarationTypeTable,
			@:escaping defaultValueType:compiler.syntax.Ast.AstExpression->Null<CompilerType>):Void {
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
		var unitReads:Null<Array<{unit:String, targets:Array<String>, checkOnly:Bool}>> = null;
		var progUnits:Null<Array<String>> = null;
		var recorder = reads();
		if (recorder != null) {
			var facts = recorder.facts;
			for (unit => ids in recorder.units) {
				if (unitReads == null)
					unitReads = [];
				unitReads.push({
					unit: unit,
					targets: [for (id in ids) facts.name(id)],
					checkOnly: recorder.checkOnly.exists(unit)
				});
			}
			recorder.units.clear();
			recorder.checkOnly.clear();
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
			unitReads: unitReads,
			programUnits: progUnits
		};
	}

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
		representation.mergeOwnerDelta(delta.ownerDelta);
		keyPaths.mergeDelta(delta.keyPathDelta);
		if (delta.recoveredErrors != null)
			for (diagnostic in delta.recoveredErrors)
				recordRecovered(diagnostic);
		if (delta.nullSafetyFindings != null)
			for (finding in delta.nullSafetyFindings)
				nullSafety.findings.push(finding);
		var recorder = reads();
		if (recorder != null) {
			if (delta.unitReads != null) {
				var facts = recorder.facts;
				for (entry in delta.unitReads) {
					if (!entry.checkOnly)
						recorder.checkOnly.remove(entry.unit);
					else if (!recorder.units.exists(entry.unit))
						recorder.checkOnly.set(entry.unit, true);
					var ids = [for (target in entry.targets) facts.id(FactAspect.Unit, target)];
					var known = recorder.units.get(entry.unit);
					if (known == null)
						recorder.units.set(entry.unit, ids);
					else
						for (id in ids)
							known.push(id);
				}
			}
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
		worker.runtimeDependencyTracker.mergeInto(runtimeDependencyTracker);
		worker.programOutput.counters.mergeInto(programOutput.counters);
	}

	/** The null-safety checker of the bodies this session types. */
	public final nullSafety:NullSafety;

	/** The span of the lambda being typed as a call's argument, which runs during the call (`CallResolver.typeCallArgument`). */
	public var immediateLambda:Null<SourceSpan> = null;

	/** Whether a body is being typed. */
	public inline function hasBody():Bool
		return bodyContexts.length > 0;

	var helperSpans:Map<String, SourceSpan> = [];
	final builtinHelperSpan:SourceSpan = SourceSpan.generated("value-equality");

	/**
	 * A shared generated implementation belongs to the type, independently of which caller requested it. A helper placed at a
	 * declaration holds positions in that declaration's file, as a copied default argument does: the unit being typed reads the
	 * file's text (`FactAspect.Snapshot`), so a helper kept from the last build is made again once that text moves it.
	 */
	public function helperSpan(type:CompilerType, fallback:SourceSpan):SourceSpan {
		return switch type {
			case TNullable(element): helperSpan(element, fallback);
			case TInstance(_, name, _), TAbstract(name, _, _):
				var span = helperSpans.get(name.name);
				if (span == null && declarations != null && declarations.isLazy()) {
					var cls = classDecls.entryById(name.symbol);
					if (cls != null)
						span = cls.span;
					else {
						var en = enumDecls.entryById(name.symbol);
						if (en != null)
							span = en.span;
						else {
							var abs = declarations.abstracts.entryById(name.symbol);
							if (abs != null)
								span = abs.span;
						}
					}
					if (span != null)
						helperSpans.set(name.name, span);
				}
				if (span == null)
					builtinHelperSpan;
				else {
					var recorder = reads();
					if (recorder != null && span.generatedReason == null)
						recorder.read(FactAspect.Snapshot, span.file.path);
					span;
				}
			// A structural type (an array, a map, an anonymous structure, a function) belongs to no declaration: its helper carries the
			// generated span, never the span of whichever caller asked first.
			case _: builtinHelperSpan;
		};
	}

	public function bindSemantic(semantic:SemanticProgram,
			?defaultValueType:compiler.syntax.Ast.AstExpression->Null<CompilerType>,
			?typing:DeclarationTypeTable.DeclarationTyping, ?moduleKeys:Array<DeclarationKeys.ModuleDeclarationKeys>,
			checkKeys:Bool = false):Void {
		resolvedNames.clear();
		constants.clearEnumAbstractValues();
		flagsMasks.clear();
		for (declaration in semantic.program.enums)
			helperSpans.set(declaration.name, declaration.span);
		for (declaration in semantic.program.classes)
			helperSpans.set(declaration.name, declaration.span);
		for (declaration in semantic.program.abstracts)
			helperSpans.set(declaration.name, declaration.span);

		declarations = semantic.declarations;
		// Every reader of a declaration's type asks the program's table from here on.
		types = new DeclarationTypeTable(declarations.declaredTypes, semantic, defaultValueType, this, typing,
			moduleKeys,
			checkKeys);
		declarations.bindTypes(types);
		relations = semantic.relations;
		signatures = new DeclarationTable(FactAspect.Signature, FactAspect.Signature, DeclarationPrints.KIND_FUNCTIONS,
			semantic.signatures);
		declarations.bindTableMaterializer(signatures);
		methodInfo = semantic.methodInfo;
		signaturesByOwner = semantic.signaturesByOwner;
		signaturesByOwnerId = semantic.signaturesByOwnerId;
		methodsByOwner = semantic.methodsByOwner;
		methodsByOwnerId = semantic.methodsByOwnerId;
		signatures.reads = declarations.reads;
		staticExtensions = semantic.staticExtensions;
		enumDecls = declarations.enums;
		enumsByFile = null;
		enumAbstractsByFile = null;
		enumAbstractDecls = declarations.enumAbstracts;
	}

	/**
		The enums declared in the file at `path`. A bare case name resolves against its own file's enums, so this replaces
		a scan of every enum in the program for each identifier typed. `declarations.enums` is final, so the index lasts
		until the next `bindSemantic`.
	**/
	public function enumsInFile(path:String):Array<{name:String, declaration:compiler.syntax.Ast.AstEnum}> {
		if (declarations != null && declarations.isLazy()) {
			var found:Null<Array<{name:String, declaration:compiler.syntax.Ast.AstEnum}>> = null;
			for (name => declaration in enumDecls.loadedEntries())
				if (declaration.span.file.path == path) {
					if (found == null)
						found = [];
					found.push({name: name, declaration: declaration});
				}
			var recorder = reads();
			if (recorder != null && found != null)
				for (entry in found)
					recorder.read(FactAspect.Members, entry.name);
			return found == null ? noEnums : found;
		}
		var index = enumsByFile;
		if (index == null) {
			index = [];
			for (name => declaration in enumDecls.withoutReads()) {
				var filePath = declaration.span.file.path,
					entries = index.get(filePath);
				if (entries == null) {
					entries = [];
					index.set(filePath, entries);
				}
				entries.push({name: name, declaration: declaration});
			}
			enumsByFile = index;
		}
		var found = index.get(path);
		// What a file's enums are is a read of each of them, whichever unit built the index.
		var recorder = reads();
		if (recorder != null && found != null)
			for (entry in found)
				recorder.read(FactAspect.Members, entry.name);
		return found == null ? noEnums : found;
	}

	/**
	 * The enum abstracts declared in the file at `path`. A bare value name with no expected type resolves
	 * against them, its own abstract's and the imported ones (which name resolution qualifies), as in Haxe.
	 */
	public function enumAbstractsInFile(path:String):haxe.ds.ReadOnlyArray<compiler.syntax.Ast.AstAbstract> {
		if (declarations != null && declarations.isLazy()) {
			var found:Null<Array<compiler.syntax.Ast.AstAbstract>> = null;
			for (declaration in enumAbstractDecls.loadedEntries())
				if (declaration.span.file.path == path) {
					if (found == null)
						found = [];
					found.push(declaration);
				}
			var recorder = reads();
			if (recorder != null && found != null)
				for (declaration in found)
					recorder.read(FactAspect.Members, declaration.name);
			return found == null ? [] : found;
		}
		var index = enumAbstractsByFile;
		if (index == null) {
			index = [];
			for (declaration in enumAbstractDecls.withoutReads()) {
				var filePath = declaration.span.file.path,
					entries = index.get(filePath);
				if (entries == null) {
					entries = [];
					index.set(filePath, entries);
				}
				entries.push(declaration);
			}
			enumAbstractsByFile = index;
		}
		var found = index.get(path);
		// What a file's enum abstracts are is a read of each of them, whichever unit built the index.
		var recorder = reads();
		if (recorder != null && found != null)
			for (declaration in found)
				recorder.read(FactAspect.Members, declaration.name);
		if (found == null)
			return [];
		return found;
	}


	@:processWide("a shared empty value, never added to")
	static final noEnums:Array<{
		name:String,
		declaration:compiler.syntax.Ast.AstEnum
	}> = [];

	public function bindNominalDeclarations():Void {
		resolvedNames.clear();
		interfaceDecls = declarations.interfaces;
		classDecls = declarations.classes;
	}

	/** `@:pure` on a function, or on the class of a static method, promises no observable writes.
	 * Calls to annotated or inferred-pure functions keep flow facts about captured locals, mutable fields and map entries.
	 *
	 * The unit being typed reads the answer (`FactAspect.Purity`): typed bodies are cached between incremental compiles, so a
	 * later compile whose purity answer for `name` changed types this body again, even though its own source did not change.
	 */
	public function isPureCall(name:String):Bool {
		var answer = inferredPureFunctions.exists(name) || isAnnotatedPure(name);
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.Purity, name);
		return answer;
	}

	/**
	 * Records that the unit being typed read what `unit` gave an unannotated declaration: its result and arguments, or its field's
	 * type (`DeclarationTypeTable`), which change with whatever `unit` read.
	 */
	public function readUnit(unit:String):Void {
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.Unit, unit);
	}

	/** A value method can have global effects without writing its receiver. */
	public function isReadOnlyReceiver(name:String):Bool {
		var key = compiler.types.analysis.ReceiverMutationInference.PREFIX + name,
			answer = inferredPureFunctions.exists(key);
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.Purity, key);
		return answer;
	}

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
			case ArrayLiteral(_, _), ObjectLiteral(_, _), Lambda(_, _, _, _): false;
			default: true;
		};
	}

	function valueStorageType(type:CompilerType):Bool
		return switch type {
			case TNullable(element), TAbstract(_, _, element): valueStorageType(element);
			case TInstance(NominalKind.Class, name, _): !classDecls.existsById(name.symbol) || relations.isValueClass(type);
			case TDynamic, TTypeParameter(_, _), TInstance(NominalKind.NativeValue, _, _): true;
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
			case New(_, _, _), ArrayLiteral(_, _), ObjectLiteral(_, _), Lambda(_, _, _, _): false;
			default: true;
		};
	}

	static final EMPTY_BINDINGS:Array<compiler.types.analysis.Scope.LocalBinding> = [];

	/** The visible locals a closure can write, so a call can change: the innermost of each name. */
	public function closureWritableBindings(scope:Scope):Array<compiler.types.analysis.Scope.LocalBinding> {
		var storage = currentContext.storage;
		if (!storage.hasClosureWrites())
			return EMPTY_BINDINGS;
		return [for (value in scope.visibleBindings()) if (storage.isClosureWrite(value.declaration)) value];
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
		return StringTools.startsWith(name, FlagsGenerator.PREFIX)
			|| StringTools.startsWith(name, RawEnumGenerator.PREFIX)
			|| compiler.runtime.CompilerIntrinsics.isPure(name) || DiffIntrinsics.isConstant(name)
			|| hasPureAnnotation(name);

	/** Static and module functions inferred pure by `PurityInference`. */
	public var inferredPureFunctions:Map<String, Bool> = [];

	var localPurity:Null<compiler.types.analysis.PurityInference> = null;

	/** Gives the inference the program's purity was found with, whose tables `localPurityInference` takes (`ProgramFacts.inference`). */
	var programInference:Null<() -> compiler.types.analysis.PurityInference> = null;

	/** `--check-reuse`: the tables taken from `programInference` are compared with tables made from this session's declarations. */
	var checkPurityTables = false;

	/**
	 * Whether calling this local function can change state that flow facts describe. Its body is read like any other
	 * function's: no direct effects and only pure callees, judged against the answers this session already gives.
	 */
	public function localFunctionIsPure(local:compiler.types.analysis.Scope.LocalFunction, owner:Null<String>):Bool
		return bodyIsPure(local.arguments, local.body, local.outerLocals, owner);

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
			var program = programInference, tables = program == null ? null : program();
			programInference = null;
			inference = compiler.types.analysis.PurityInference.create(signatures.withoutReads(),
				classDecls.withoutReads(), enumDecls.withoutReads(), this, tables);
			if (tables != null && checkPurityTables) {
				var different = compiler.types.analysis.PurityInference.differentTable(inference,
					compiler.types.analysis.PurityInference.create(signatures.withoutReads(), classDecls.withoutReads(),
					enumDecls.withoutReads(), this));
				if (different != null)
					throw new compiler.core
						.InternalError('--check-reuse: the program purity\'s $different are not those the typed declarations give');
			}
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
			@:escaping inference:() -> compiler.types.analysis.PurityInference,
			check:Bool):Void {
		localPurity = null;
		programInference = inference;
		checkPurityTables = check;
		inferredPureFunctions = known;
	}

	public function inferPureFunctions():Void {
		localPurity = null;
		programInference = null;
		inferredPureFunctions = compiler.types.analysis.PurityInference.infer(signatures.withoutReads(),
			classDecls.withoutReads(),
			declarations.abstracts.withoutReads(), declarations.aliases.withoutReads(), enumDecls.withoutReads(),
			this);
	}

	public function isTypeName(name:String):Bool
		return classDecls.has(name) || interfaceDecls.has(name) || enumDecls.has(name)
			|| declarations.abstracts.has(name) || enumAbstractName(name) != null;

	public function hasPureAnnotation(name:String):Bool {
		var fn = signatures.entry(name);
		if (fn == null)
			return false;
		if (compiler.types.analysis.PurityAnnotations.hasPureMetadata(fn.metadata))
			return true;
		var dot = name.lastIndexOf(".");
		if (dot < 0 || !fn.isStatic)
			return false;
		var owner = classDecls.entry(name.substr(0, dot));
		return owner != null && compiler.types.analysis.PurityAnnotations.hasPureMetadata(owner.metadata);
	}

	/** Whether a call to `name` was typed as never returning; recorded the same way as `isPureCall`. */
	public function isNoReturnCall(name:String):Bool {
		var answer = noReturnFunctions.exists(name);
		var recorder = reads();
		if (recorder != null)
			recorder.read(FactAspect.NoReturn, name);
		return answer;
	}

	/** Select and register the concrete storage for a Map. */
	public function mapName(key:CompilerType, value:CompilerType):Null<String> {
		var owner = mapOwner(key, value);
		if (owner != null) {
			runtimeDependencyTracker.record(currentContext.name, owner);
			representation.specializedMapOwner(owner, key, value);
			return owner;
		}
		return isPayloadEnumKey(key) ? null : RuntimeType.mapName(key, value);
	}

	public function isPayloadEnumKey(key:CompilerType):Bool {
		var info = enumKeyType(key);
		if (info == null)
			return false;
		var declaration = enumDecls.get(info.name);
		if (declaration == null)
			return false;
		for (constructor in declaration.cases)
			if (constructor.params.length > 0)
				return true;
		return false;
	}

	public function specializedMapKey(key:CompilerType):CompilerType
		return isPayloadEnumKey(key) ? key : RuntimeType.specializedMapKey(key);

	public function mapOwner(key:CompilerType, value:CompilerType):Null<String> {
		var hashable = DeclaredConformance.has(this, key, StdlibNames.HASHABLE);
		// Payload enum keys use their declared hash and equality.
		if (isPayloadEnumKey(key))
			return hashable ? StdlibNames.HASH_MAP : null;
		if (!hashable && RuntimeType.mapName(key, value) == null)
			return switch key {
				case TInstance(NominalKind.Class | NominalKind.Interface, _, _) if (!relations.isStruct(key)):
					StdlibNames.OBJECT_MAP;
				default: null;
			};
		return RuntimeType.usesSpecializedMap(key, value, mapValueType, _ -> hashable)
			? StdlibNames.HASH_MAP : null;
	}

	function mapValueType(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation), TNullable(representation): mapValueType(representation);
			case TInstance(NominalKind.Class, _, _): relations.isValueClass(type);
			default: false;
		};

	static function enumKeyType(type:CompilerType):Null<{name:String, arguments:Array<CompilerType>}> {
		return switch type {
			case TAbstract(_, _, representation): enumKeyType(representation);
			case TInstance(NominalKind.Enum, name, arguments): {name: name.name, arguments: arguments};
			default: null;
		};
	}

	public function enterBody(name:String, ?typeSubstitutions:Map<String, CompilerType>, ?ownerOverride:String,
			?sourceFunctionName:String):TypingContext
		return enter(name, typeSubstitutions, ownerOverride, sourceFunctionName, true);

	/**
	 * The type a generated helper for values of `type` is named and keyed by: closed (`MonomorphFrames.closeReached`), and as
	 * the body being typed represents it. An elaborated `Channel<Int>` body, typed with its own `T`, calls `isOk` of
	 * `Result<Int, ChannelError>`, as typing it for `Int` does (`TypingContext.localTypeRepresentation`).
	 */
	public function helperType(type:CompilerType):CompilerType
		return represented(monomorphs.closeReached(type));

	/**
	 * `type` as the body being typed represents it (`TypingContext.localTypeRepresentation`): an elaborated body typed with its
	 * own `T` stands for its specialization, so what depends on the representation (whether a value is a struct, the name of a
	 * helper) is decided for the representation's type. `type` itself elsewhere.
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
		var unit = HelperRequests.unitOf(request), recorder = reads();
		if (unit != null && recorder != null)
			recorder.askHelper(unit);
		return output.requests.add(request);
	}

	/**
	 * Enters the body of `origin`, the code generated helper `helper` was first requested from, to type the helper as that code
	 * sees it; `ownerless` is the owner when `origin` has none. It is no unit of `origin`'s, which would replace what `origin` read
	 * in a build that keeps its body: what it reads is the helper's unit's (`typeHelper`).
	 */
	public function enterHelperBody(helper:String, origin:String, ownerless:String):TypingContext {
		var body = enter(origin, null, parentPath(origin) ?? ownerless, null, false);
		body.recordsReads = beginHelperReads(helper);
		body.helper = helper;
		body.madeAtEntry = madeBesidesRequests();
		return body;
	}

	/**
	 * Helper `helper` as the last build made it, for a request from `origin` placed at `span` (`helperSpan`), or null when it is
	 * made again. A helper is a unit: the last build's is kept while nothing it read changed (`RetainedFromPrevious.helpers`), it
	 * is asked for from the same code, its declaration is where it was in the same parse of its file (`helperSpan`), and typing it
	 * made nothing but the function and the helpers it asked for (`UnitReads.standalone`), which the prune keeps with it
	 * (`ProgramUnits`).
	 */
	public function keptHelper(helper:String, origin:String,
			span:SourceSpan):Null<compiler.types.TypedAst.TypedFunction> {
		var kept = keptHelpers == null ? null : keptHelpers.get(helper);
		if (kept == null || !samePlace(kept.span, span))
			return null;
		return kept.origin == origin
			|| kept.origin != null && declaresFunction != null && declaresFunction(kept.origin) ? kept : null;
	}

	/** Whether a function name is declared by a module in the current program (`KeptDeclarations.declares`). */
	public var declaresFunction:Null<String->Bool> = null;

	/** Whether two spans are the same place of the same parse, or the same compiler-owned place. */
	static function samePlace(left:SourceSpan, right:SourceSpan):Bool {
		if (left.start != right.start || left.end != right.end)
			return false;
		var reason = left.generatedReason;
		return reason == null ? left.file == right.file : reason == right.generatedReason
			&& left.file.path == right.file.path;
	}

	/** The helpers the last build made that this one may keep (`keptHelper`). */
	public var keptHelpers:Null<Map<String, compiler.types.TypedAst.TypedFunction>> = null;

	/** The structures attributed to units so far, which typing a helper can add to (`madeBesidesRequests`). */
	var anonymousUses = 0;

	/** How much typing has made that the program types or lists besides helper requests: what a standalone helper adds nothing to. */
	function madeBesidesRequests():Int
		return programOutput.closureConversion.generatedFunctionCount() + representation.genericOwnerRequestCount()
			+ enumRepresentations.count() + Lambda.count(keyPaths.definitions) + anonymousUses;

	/** Makes generated helper `helper` with `make`, recording what it reads as the helper's unit (`requestHelper`). */
	public function typeHelper<T>(helper:String, make:() -> T):T {
		var recording = beginHelperReads(helper);
		try {
			var made = make();
			if (recording)
				reads().end();
			return made;
		} catch (error:haxe.Exception) {
			if (recording)
				reads().end();
			throw error;
		}
	}

	function beginHelperReads(helper:String):Bool {
		var recorder = reads();
		if (recorder == null)
			return false;
		recorder.begin(helper, false);
		return true;
	}

	/** A new temporary of the body being typed. */
	public function temporary(name:String):compiler.syntax.Ast.TemporaryLocal
		return currentContext.temporaries.make(name);

	function enter(name:String, typeSubstitutions:Null<Map<String, CompilerType>>, ownerOverride:Null<String>,
			sourceFunctionName:Null<String>, unit:Bool):TypingContext {
		var isLambda = LambdaName.is(name),
			owner = codeOwner(ownerOverride != null ? ownerOverride : isLambda
				? currentContext.lexicalOwner : parentPath(name)),
			source = sourceFunctionName != null ? sourceFunctionName : isLambda
				? currentContext.sourceFunctionName : null,
			body = new TypingContext(name, typeSubstitutions, owner, source);
		nullSafety.enter(body, bodyContexts.length == 0 ? null : currentContext);
		if (isLambda) {
			body.privateAccessDepth = currentContext.privateAccessDepth;
			body.memberInitializer = currentContext.memberInitializer;
			body.resolution = currentContext.resolution;
			body.temporaries = currentContext.temporaries;
			body.parameters = currentContext.parameters;
		}
		// A unit's outermost body: a top-level one, or a declaration's unit typed on demand inside another body.
		if (unit && (bodyContexts.length == 1 || !output.shared && bodyContexts.length == output.baseDepth)) {
			programOutput.records.typedUnits.set(name, true);
			if (addedTypedUnits != null)
				addedTypedUnits.push(name);
			if (sharedReadDepths.length == 0 || sharedReadDepths[sharedReadDepths.length - 1] != bodyContexts.length)
				body.recordsReads = beginReads(name, output.checkOnly);
		}
		if (StringTools.startsWith(name, DEFAULT_ARGUMENT_PREFIX))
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
		} catch (error:haxe.Exception) {
			bodyContexts.truncate(depth);
			throw error;
		}
	}

	public function leaveBody(body:TypingContext):Void {
		if (currentContext != body)
			throw new InternalError("Body typing contexts must be left in stack order");
		bodyContexts.pop();
		var recorder = reads();
		if (body.recordsReads && recorder != null) {
			var helper = body.helper;
			if (helper != null && madeBesidesRequests() == body.madeAtEntry)
				recorder.standalone.set(helper, true);
			recorder.end();
		}
		if (StringTools.startsWith(body.name, DEFAULT_ARGUMENT_PREFIX))
			defaultArgumentDepth--;
	}

	/** The declaration whose code a body of `owner` is: an abstract's, for its statics' storage class (`TypeStatics`). */
	static function codeOwner(owner:Null<String>):Null<String>
		return compiler.semantic.TypeStatics.ownerOf(owner) ?? owner;

	static inline function parentPath(path:String):Null<String>
		return compiler.core.QualifiedName.parent(path);
}
