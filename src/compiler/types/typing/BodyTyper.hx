package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.LambdaName;
import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.semantic.SemanticSignature;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstArgument;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.TypeRelations;
import compiler.types.typing.MonomorphFrames.MonomorphFrame;

import compiler.types.TypedAst.TypedFunctionRole;
import compiler.syntax.Ast;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.Type.AnonymousField;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.types.typing.calls.EnumCalls.EnumConstructorInfo;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.ClosureEscapes;
import compiler.types.analysis.ClosureEscapes.CheckedParameter;
import compiler.types.analysis.ScopedSpans;
import compiler.types.analysis.MapEscapeAnalysis;
import compiler.types.analysis.ControlFlow;
import compiler.types.analysis.Scope;
import compiler.types.analysis.ScopePool;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.StdlibNames;
import compiler.types.typing.calls.CallResolver;
import compiler.types.typing.switches.ExtractorPatterns;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArmId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArrayPatternId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCasePattern;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCoverageCaseId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchPredicateId;
import compiler.types.typing.calls.DefaultArguments;
import compiler.types.typing.switches.StructurePatterns;
import compiler.types.typing.enums.EnumReflection;

/** Types function and expression bodies using the current compilation session. */
@:allow(compiler.types.typing.ProgramTyper)
@:allow(compiler.types.typing.ProgramDeclarationValidator)
@:allow(compiler.types.typing.ProgramNativeLayouts)
@:allow(compiler.types.typing.ProgramOwnerSpecializer)
@:allow(compiler.types.typing.ProgramBodyTyping)
@:allow(compiler.types.typing.generators.WireCodecGenerator)
@:allow(compiler.types.typing.generators.ValueEqualityGenerator)
@:allow(compiler.types.typing.generators.HashGenerator)
@:allow(compiler.types.typing.generators.CompareGenerator)
@:allow(compiler.types.typing.DiffIntrinsics)
@:allow(compiler.types.typing.DeclaredConformance)
@:allow(compiler.types.typing.enums.EnumEqualityGenerator)
@:allow(compiler.types.typing.enums.EnumConformanceMethods)
@:allow(compiler.types.typing.BodySwitchPatterns)
@:allow(compiler.types.typing.BodyMemberTyper)
@:allow(compiler.types.typing.BodyCallTyper)
@:allow(compiler.types.typing.calls.IteratorChainFusion)
class BodyTyper implements BodyTyping {
	final session:TypingSession;

	/** The check of functions declared `@:noGc`. */
	final noGcIslands:compiler.types.analysis.NoGcIslands;
	/** Encoding finishes before typing can recurse. Each finished body owns its columns. */
	final syntaxBuilder = new AstBodyBuilder();
	var _expressionTyper:Null<ExpressionTyper> = null;
	var _closureTyper:Null<ClosureTyper> = null;
	var _statementTyper:Null<StatementTyper> = null;
	var _conversionResolver:Null<ConversionResolver> = null;
	var _callResolver:Null<CallResolver> = null;
	var _genericInstantiation:Null<GenericInstantiation> = null;
	var _inlineConstantResolver:Null<InlineConstantResolver> = null;
	final anonymousTypeRegistry:AnonymousTypeRegistry;
	var expressionTyper(get, never):ExpressionTyper;
	var closureTyper(get, never):ClosureTyper;
	var statementTyper(get, never):StatementTyper;
	var conversionResolver(get, never):ConversionResolver;
	var callResolver(get, never):CallResolver;
	public var genericInstantiation(get, never):GenericInstantiation;
	var inlineConstantResolver(get, never):InlineConstantResolver;

	static inline function requiredComponent<T>(value:Null<T>):T {
		if (value == null)
			throw new InternalError("BodyTyper component not initialized");
		return value;
	}

	inline function get_expressionTyper():ExpressionTyper
		return requiredComponent(_expressionTyper);

	inline function get_closureTyper():ClosureTyper
		return requiredComponent(_closureTyper);

	inline function get_statementTyper():StatementTyper
		return requiredComponent(_statementTyper);

	inline function get_conversionResolver():ConversionResolver
		return requiredComponent(_conversionResolver);

	inline function get_callResolver():CallResolver
		return requiredComponent(_callResolver);

	inline function get_genericInstantiation():GenericInstantiation
		return requiredComponent(_genericInstantiation);

	inline function get_inlineConstantResolver():InlineConstantResolver
		return requiredComponent(_inlineConstantResolver);
	public final bodyBuilder:compiler.types.TypedBody.TypedBodyBuilder =
		new compiler.types.TypedBody.TypedBodyBuilder();
	final builderPool:Array<compiler.types.TypedBody.TypedBodyBuilder> = [
		new compiler.types.TypedBody.TypedBodyBuilder()
	];
	var builderDepth = 0;

	public var activeBuilder(get, never):compiler.types.TypedBody.TypedBodyBuilder;

	inline function get_activeBuilder():compiler.types.TypedBody.TypedBodyBuilder
		return builderPool[builderDepth - 1];

	public function pushBuilder(?borrowed:runtime.ObjectMap<TypedExpression, Bool>):compiler.types.TypedBody.TypedBodyBuilder {
		var index = builderDepth;
		builderDepth++;
		if (index >= builderPool.length)
			builderPool.push(new compiler.types.TypedBody.TypedBodyBuilder());
		var b = builderPool[index];
		b.begin(borrowed);
		return b;
	}

	public function finishBuilder(rootStart:Int, rootCount:Int):compiler.types.TypedBody {
		var b = builderPool[builderDepth - 1];
		builderDepth--;
		return b.finishDirect(rootStart, rootCount);
	}

	public function abortBuilder():Void {
		var b = builderPool[builderDepth - 1];
		builderDepth--;
		b.abort();
	}

	public function withBuilder(b:compiler.types.TypedBody.TypedBodyBuilder,
			run:() -> compiler.types.TypedBody.TypedExprId):compiler.types.TypedBody.TypedExprId {
		var index = builderDepth;
		builderDepth++;
		var previous:Null<compiler.types.TypedBody.TypedBodyBuilder> = null;
		if (index >= builderPool.length)
			builderPool.push(b);
		else {
			previous = builderPool[index];
			builderPool[index] = b;
		}
		try {
			var id = run();
			if (previous != null)
				builderPool[index] = previous;
			else
				builderPool.pop();
			builderDepth--;
			return id;
		} catch (error:Exception) {
			if (previous != null)
				builderPool[index] = previous;
			else
				builderPool.pop();
			builderDepth--;
			throw error;
		}
	}

	var _exhaustiveSwitchFn:Null<(CompilerType, Array<TypedSwitchCase>) -> Bool> = null;
	var exhaustiveSwitchFn(get, never):(CompilerType, Array<TypedSwitchCase>) -> Bool;

	inline function get_exhaustiveSwitchFn():(CompilerType, Array<TypedSwitchCase>) -> Bool
		return requiredComponent(_exhaustiveSwitchFn);
	var defaultArgumentCaller:Null<String>;
	var context(get, never):TypingContext;

	inline function get_context():TypingContext
		return session.currentContext;

	public inline function enterBody(name:String, ?typeSubstitutions:Map<String, CompilerType>, ?ownerOverride:String,
			?sourceFunctionName:String):TypingContext
		return session.enterBody(name, typeSubstitutions, ownerOverride, sourceFunctionName);

	public inline function leaveBody(body:TypingContext):Void
		session.leaveBody(body);

	public function new(externals:Null<Map<String, {arguments:Array<CompilerType>, result:CompilerType}>>,
			specializations:Null<GenericSpecializationRegistry>, ?nativeAbiTarget:String,
			?existingSession:TypingSession) {
		this.session = existingSession != null ? existingSession : new TypingSession(externals, specializations,
			nativeAbiTarget);
		noGcIslands = new compiler.types.analysis.NoGcIslands(this.session);
		this.anonymousTypeRegistry = new AnonymousTypeRegistry(session);
		// A `@:to` function is called as the abstract's other instance methods are, in the body being typed.
		var conversion = new ConversionResolver(session,
			(receiverId, method, span) -> callResolver.abstracts.typeAbstractAccessorCallId(receiverId, method, [],
			span, context.scope ?? new Scope()),
			(b, receiverId, method) -> callResolver.builtinMethods.typeCollectionProtocolMethodId(receiverId, method,
			context.scope ?? new Scope()),
			(b, run) -> withBuilder(b, run));
		this._conversionResolver = conversion;
		session.representation.useConversions(conversion);
		this._inlineConstantResolver = new InlineConstantResolver(session, this);
		this._exhaustiveSwitchFn = (type:CompilerType, cases:Array<TypedSwitchCase>) -> this.exhaustiveSwitch(type,
			cases);
		var closure = new ClosureTyper(session, this);
		this._closureTyper = closure;
		var generic = new GenericInstantiation(session, this);
		this._genericInstantiation = generic;
		var calls = new CallResolver(session, generic, this);
		this._callResolver = calls;
		this._expressionTyper = new ExpressionTyper(session, conversion, calls, closure, anonymousTypeRegistry, this);
		this._statementTyper = new StatementTyper(session, this, closure);
	}

	/** Creates a worker-local `BodyTyper` bound to an already-cloned worker `TypingSession`. */
	public static function fromSession(session:TypingSession):BodyTyper
		return new BodyTyper(null, null, null, session);

	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_STRING_MAP:Map<String, String> = [];
	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_CELLS:Map<compiler.types.TypedAst.TypedLocal, String> = [];
	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_WARNINGS:Array<compiler.core.Diagnostic> = [];
	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_STATEMENTS:Array<TypedStatement> = [];
	@:processWide("shared empty list for bodies with no borrowed closure or scoped parameters; never mutated")
	static final EMPTY_CHECKED_PARAMETERS:Array<CheckedParameter> = [];
	@:processWide("shared empty argument list for zero-argument functions; never mutated")
	static final EMPTY_TYPED_ARGUMENTS:Array<TypedArgument> = [];

	public static function declarationTypeSubstitutions(owner:String,
			parameters:Array<String>):Map<String, CompilerType> {
		if (parameters.length == 0)
			return TypingContext.EMPTY_SUBSTITUTIONS;
		var result:Map<String, CompilerType> = [];
		for (parameter in parameters)
			result.set(parameter, CompilerTypes.typeParameter(DeclarationId.of(owner), parameter));
		return result;
	}

	/**
	 * Each of `ownerParameters` (of `owner`) and of `fn`'s own type parameters (of `key`) as itself, the way a declaration's
	 * signature is resolved: a function's type parameter shadows its owner's of the same name, as in Haxe.
	 */
	public static function ownSubstitutions(owner:String, ownerParameters:Array<String>, key:String,
			fn:AstFunction):Map<String, CompilerType> {
		// A map of its own: `declarationTypeSubstitutions` shares one empty map between all owners without parameters.
		var substitutions:Map<String, CompilerType> = [
			for (parameter in ownerParameters) parameter => CompilerTypes.typeParameter(DeclarationId.of(owner),
				parameter)
		];
		for (parameter in functionTypeParameters(fn))
			substitutions.set(parameter, CompilerTypes.typeParameter(DeclarationId.of(key), parameter));
		return substitutions;
	}

	/** Delegates to the free-standing analysis so the same inference can also run, on plain
	 * canonical signatures, before typing to detect a purity/no-return answer that drifted.
	 */
	function useNoReturnFunctions(known:Map<String, Bool>):Void {
		for (name in known.keys())
			session.noReturnFunctions.set(name, true);
	}

	function declareNoReturnFunctions():Void {
		for (name in compiler.types.analysis.NoReturnDeclarations.declared(session.signatures.withoutReads()).keys())
			session.noReturnFunctions.set(name, true);
	}

	/** Every override of a `@:noReturn` method is declared too: a call through the base method must still never return. */
	function checkNoReturnOverrides():Void {
		var violation =
			compiler.types.analysis.NoReturnDeclarations.undeclaredOverride(session.classDecls.withoutReads(),
			session.interfaceDecls.withoutReads());
		if (violation != null)
			fail(DiagnosticCode.FUNCTION_COMPLETION,
				'Method ${violation.method.name} overrides or implements @:noReturn ${violation.base} and must be declared @:noReturn too',
				violation.method.span);
	}

	/** Every override of a `@:noGc` method is declared too: a call through the base method must still allocate nothing. */
	function checkNoGcOverrides():Void {
		var violation =
			compiler.types.analysis.NoGcIslands.undeclaredOverride(session.classDecls.withoutReads(),
			session.interfaceDecls.withoutReads());
		if (violation != null)
			fail(DiagnosticCode.NO_GC_ALLOCATION,
				'Method ${violation.method.name} overrides or implements @:noGc ${violation.base} and must be declared @:noGc too',
				violation.method.span);
	}

	static function hasFunctionMetadata(fn:AstFunction, name:String):Bool {
		if (fn.metadata != null)
			for (entry in fn.metadata)
				if (entry.name == name)
					return true;
		return false;
	}

	static function parentPath(path:String):Null<String> {
		return compiler.core.QualifiedName.parent(path);
	}

	static function lastPathSegment(path:String):String {
		return compiler.core.QualifiedName.last(path);
	}

	static function splitPath(path:String):Array<String> {
		return compiler.core.QualifiedName.split(path);
	}

	/** The first `count` of `parts`, the parts of `path` (`splitPath`), joined by dots: `path` or a part itself when it is one. */
	static function leadingParts(path:String, parts:Array<String>, count:Int):String {
		if (count == parts.length)
			return path;
		if (count == 1)
			return parts[0];
		var end = count - 1;
		for (index in 0...count)
			end += parts[index].byteLength();
		return path.utf8Bytes().take(end);
	}

	public static function enumId(type:Null<CompilerType>):Null<DeclarationId> {
		return switch enumInstance(type) {
			case TInstance(Enum, name, _): name;
			case _: null;
		};
	}

	public static function enumName(type:Null<CompilerType>):Null<String> {
		return switch enumInstance(type) {
			case TInstance(Enum, name, _): name.name;
			case _: null;
		};
	}

	static function enumInstance(type:Null<CompilerType>):Null<CompilerType>
		return switch type {
			case TInstance(Enum, _, _): type;
			case TNullable(element), TAbstract(_, _, element): enumInstance(element);
			case _: null;
		};

	static function expectedFunctionType(type:Null<CompilerType>):Null<{
		arguments:Array<CompilerType>,
		result:CompilerType
	}> {
		if (type == null)
			return null;
		return switch type {
			case TFunction(arguments, result, _): {arguments: arguments, result: result};
			case TNullable(inner): expectedFunctionType(inner);
			default: null;
		};
	}

	static function requiredString(value:Null<String>):String {
		if (value == null)
			throw new InternalError("Expected string");
		return value;
	}

	static function requiredType(value:Null<CompilerType>):CompilerType {
		if (value == null)
			throw new InternalError("Expected semantic type");
		return value;
	}

	/** `outer` (the class's substitutions) with the copied default's interface type parameters bound as the class implements it. */
	function defaultSubstitutions(copied:compiler.syntax.Ast.AstInterfaceDefault, outer:Null<Map<String, CompilerType>>,
			span:compiler.core.Source.SourceSpan):Map<String, CompilerType> {
		var result:Map<String, CompilerType> = outer == null ? [] : outer.copy();
		for (index in 0...copied.typeParameters.length)
			result.set(copied.typeParameters[index],
				session.declarations.resolve(copied.typeArguments[index], span, outer));
		return result;
	}

	/**
	 * Types `fn`'s body. With `inference`, `fn` is an unannotated function whose signature its body gives it
	 * (docs/design/LAZY_DECLARATION_TYPING.md): each unannotated argument without a default and an unannotated result are type
	 * variables of the body's own frame, which a read of the function from its own body gets too (`FunctionInference.provisional`);
	 * the body fixes them, and they are final when the frame is settled (`FunctionInference.settle`).
	 */
	public function typeFunction(fn:AstFunction, ?owner:String, isStatic:Bool = false,
			?substitutions:Map<String, CompilerType>, ?specializedName:String,
			?abstractReceiver:CompilerType, ?physicalOwner:String,
			?ownerTypeArguments:Array<CompilerType>,
			?inference:DeclarationTypeTable.FunctionInference):TypedFunction {
		if (fn.body.skipped)
			throw new compiler.syntax.AstBody.BodyRequired(fn.name, fn.span.file.path);
		var name = specializedName == null ? (owner == null ? fn.name : owner + "." + fn.name) : specializedName,
			declarations = session.declarations,
			enclosingFunction = declarations.typingFunction;
		declarations.typingFunction = name;
		var pool = ScopePool.worker(), around = pool.begin();
		try {
			var typed = typeFunctionBody(fn, owner, isStatic, substitutions, specializedName, abstractReceiver,
				physicalOwner, ownerTypeArguments, inference);
			pool.end(around);
			declarations.typingFunction = enclosingFunction;
			return typed;
		} catch (error:Exception) {
			pool.abandon(around);
			declarations.typingFunction = enclosingFunction;
			// The editor indexes what the body's statements that type give (`TypingSession.typePartialBodies`): a declared body, as
			// a specialization's is its generic function's. An unannotated one reads the signature the table settled then.
			if (specializedName == null && (error is CompileError))
				session.recordFailedBody(name, () -> typePartialFunction(() -> typeFunction(fn, owner, isStatic,
					substitutions, null, abstractReceiver, physicalOwner, ownerTypeArguments)));
			throw error;
		}
	}

	/**
	 * Whether the body `typeFunctionBody` or `typeGenericBody` types next is typed as far as it types, for the editor
	 * (`TypingContext.keepsPartial`): set by `typePartialFunction` alone and taken by the body it types, so nothing that body types
	 * on demand (another declaration's unit) is typed so.
	 */
	var partialBody = false;

	/** Set while a failed statement's callee or receiver is read by itself (`salvagedValue`). */
	var readingCallee = false;

	/** Types a body that failed again with `type`, as far as it types (`partialBody`). */
	function typePartialFunction(type:() -> TypedFunction):TypedFunction {
		partialBody = true;
		try {
			var typed = type();
			partialBody = false;
			return typed;
		} catch (error:Exception) {
			partialBody = false;
			throw error;
		}
	}

	/** Runs `type`, which types the function `name`: what an editor's analysis tolerates there is its (`DeclarationIndex.toleratedIn`). */
	function typingFunction<T>(name:String, type:() -> T):T {
		var declarations = session.declarations, enclosingFunction = declarations.typingFunction;
		declarations.typingFunction = name;
		try {
			var typed = type();
			declarations.typingFunction = enclosingFunction;
			return typed;
		} catch (error:Exception) {
			declarations.typingFunction = enclosingFunction;
			throw error;
		}
	}

	function typeFunctionBody(fn:AstFunction, ?owner:String, isStatic:Bool = false,
			?substitutions:Map<String, CompilerType>, ?specializedName:String,
			?abstractReceiver:CompilerType, ?physicalOwner:String,
			?ownerTypeArguments:Array<CompilerType>,
			?inference:DeclarationTypeTable.FunctionInference):TypedFunction {
		var functionName = specializedName == null
			? (owner == null ? fn.name : owner + "." + fn.name) : specializedName,
			partial = partialBody;
		partialBody = false;
		// An interface's default as a class was given it (`InterfaceDefaults`): the interface's type parameters are what the class
		// implements it with.
		var copied = fn.interfaceDefault;
		if (copied != null)
			substitutions = defaultSubstitutions(copied, substitutions, fn.span);
		// The declaration the query knows: the prologue below makes a copy of it.
		var declaration = fn;
		var functionContext:Null<TypingContext> = null, frame:Null<MonomorphFrame> = null;
		if (inference != null) {
			// The body's frame holds the signature's type variables, so it is begun before anything reads the signature.
			functionContext = enterBody(functionName, substitutions, null, null);
			frame = session.monomorphs.begin(session.closureConversion.mark());
			frame.declaration = functionName;
			inference.provisional(provisionalSignature(declaration, functionName, substitutions));
		}
		var signature = bodySignature(fn, substitutions);
		if (functionContext == null)
			functionContext = enterBody(functionName, substitutions, specializedName == null ? null : owner,
				specializedName == null ? null : owner == null ? fn.name : owner + "." + fn.name);
		functionContext.keepsPartial = partial;
		if (fn.isUnsafe == true)
			functionContext.unsafeDepth = 1;
		var isAsync = fn.isAsync == true;
		var bodyFn = fn;
		var monomorphs:Null<MonomorphFrame> = frame;
		if (isAsync) {
			var declaredResult:Null<AstType> = switch fn.result {
				case InferredType: null;
				default: fn.result;
			};
			if (declaredResult != null) {
				var settled = asyncResult(signature.result);
				if (settled == null) {
					leaveBody(functionContext);
					rejectAsyncResult(fn, signature.result);
				}
				bodyFn = lowerAsync(fn, settled ?? TVoid, false, functionContext);
			} else {
				var isVoid = AsyncLowerer.answersNothing(fn.body.decode()),
					innerType:CompilerType = TVoid;
				if (monomorphs == null)
					monomorphs = session.monomorphs.begin(session.closureConversion.mark());
				if (!isVoid)
					innerType = session.monomorphs.create("async return value", fn.span) ?? TDynamic;
				bodyFn = lowerAsync(fn, innerType, !isVoid, functionContext);
			}
		}
		if (monomorphs == null)
			monomorphs = session.monomorphs.begin(session.closureConversion.mark());
		// A specialization's body is the generic function's own, which its other specializations share.
		var opened = openBody(bodyFn, owner, isStatic, substitutions, functionName, abstractReceiver,
			!isAsync && (specializedName != null || (fn.typeParameters != null && fn.typeParameters.length > 0)),
			signature);
		var argumentTypes = opened.argumentTypes,
			result = opened.result,
			arguments = opened.arguments,
			closureParameters = opened.closureParameters,
			scopedParameters = opened.scopedParameters;
		var typedBody = typeOpenedBody(bodyFn, opened, specializedName == null);
		var compactBody = typedBody.compact;
		// Once per source function, on the body as typed (`ClosureEscapes`, `ScopedSpans`).
		if (specializedName == null && !partial && (closureParameters.length > 0 || scopedParameters.length > 0)) {
			var builder = typedBody.builder;
			if (compactBody != null && builder != null) {
				var borrowed = new runtime.ObjectMap<TypedExpression, Bool>();
				var checked = compactBody.decodeWithBorrowed(builder.lastBorrowedExprIds, borrowed);
				checkEscapes(checked, closureParameters, scopedParameters, borrowed, context.lambdaKeeps());
			}
		}
		if (specializedName == null && !partial && compactBody != null)
			session.borrowedViews.check(compactBody, arguments, result, typedBody.builder?.lastBorrowedExprIds,
				fn.span);
		if (inference != null) {
			closeSignature(declaration, functionName, argumentTypes, result);
			var map = settleFrame(monomorphs);
			if (map != null) {
				if (compactBody != null)
					compactBody = map.mapTypedBody(compactBody);
				arguments = [for (argument in arguments) {
					local: argument.local, type: map.type(argument.type), filledByCallee: argument.filledByCallee
				}];
			}
			result = session.monomorphs.settled(result);
			settleInference(inference, declaration, monomorphs, argumentTypes, arguments, result, fn);
		} else {
			var map = settleFrame(monomorphs);
			if (map != null && compactBody != null)
				compactBody = map.mapTypedBody(compactBody);
		}
		if (!partial) {
			checkCompletionBody(fn, compactBody, result);
			noGcIslands.check(fn, owner, compactBody, arguments, result);
		}
		if (specializedName == null && compactBody != null)
			compiler.types.analysis.LostStructChanges.checkBody(compactBody, arguments, session.relations,
				session.warn);
		if (specializedName == null && !partial && compactBody != null && context.generatedDepth == 0) {
			var lintFacts = session.output.records.lintFacts();
			compiler.types.analysis.UnclosedDisposables.inBody(session, compactBody, context,
				lintFacts.unclosedDisposables);
			compiler.types.analysis.MutexDeferReleases.inBody(session, compactBody, context.name,
				lintFacts.mutexDeferReleases, physicalOwner ?? owner, fn.name, isStatic);
		}
		var typeArguments:Null<Array<CompilerType>> = ownerTypeArguments,
			typeParameters = fn.typeParameters;
		if (specializedName != null && typeParameters != null) {
			var resolvedArguments:Array<CompilerType> = [];
			for (parameter in typeParameters) {
				if (!context.typeSubstitutions.exists(parameter))
					throw new InternalError('Missing specialization for type parameter "$parameter"');
				resolvedArguments.push(requiredMapValue(context.typeSubstitutions, parameter));
			}
			typeArguments = resolvedArguments;
		}
		if (context.fusedIteratorLambda && context.storage.hasCells()) {
			var usedCells:Map<String, Bool> = [];
			if (compactBody != null)
				compactBody.collectCapturedCellClasses(usedCells);
			context.storage.pruneUnusedMutableCaptures(usedCells);
		}
		var resultFunction = typedFunction(fn, functionName,
			specializedName == null ? null : owner == null ? fn.name : owner
			+ "." + fn.name, typeArguments, owner, physicalOwner, isStatic, opened.isConstructor,
			abstractReceiver != null,
			arguments, result, compactBody,
			context.storage.hasCells() ? context.storage.cellsCopy() : EMPTY_CELLS, functionContext.warnings,
			isNullSafeContext(functionContext));
		if (context.storage.hasCells())
			context.storage.forEachCell((cellClass, type, kind) -> session.closureConversion.addCell(cellClass,
				session.monomorphs.settled(type), kind));
		if (resultFunction.dispatchEntry != null)
			session.closureConversion.addFunction(dispatchEntry(resultFunction, fn,
				physicalOwner == null ? owner : physicalOwner, substitutions));
		leaveBody(functionContext);
		return resultFunction;
	}

	/** What the future that an `async` function of result type `result` returns settles with; null when `result` is no future. */
	static function asyncResult(result:CompilerType):Null<CompilerType>
		return switch compiler.types.Monomorphs.follow(result) {
			case TInstance(NominalKind.Class, decl, [settled]) if (decl.name == StdlibNames.FUTURE): settled;
			default: null;
		};

	static function rejectAsyncResult(fn:AstFunction, result:CompilerType):Void
		fail(DiagnosticCode.TYPE_CONSTRAINT,
			'An `async` function must return `std.async.Future<T>`, got `${SemanticSignature.type(compiler.types.Monomorphs.follow(result))}`',
			fn.span);

	/**
	 * The function whose body is that of `fn`, an `async` one, lowered (`AsyncLowerer`), to be typed in `functionContext`. Its future
	 * settles with `settled`, a type variable that the body closes when `isInferred`.
	 */
	function lowerAsync(fn:AstFunction, settled:CompilerType, isInferred:Bool,
			functionContext:TypingContext):AstFunction {
		var statements = AsyncLowerer.lower(fn.body.decode(), fn.span,
			compiler.types.Monomorphs.follow(settled).match(TVoid), isInferred, functionContext.temporaries),
			lowered = compiler.syntax.AstFunctions.withSignatureBody(fn, fn.name, fn.typeConstraints, fn.arguments,
				fn.result, AstBody.encode(statements)),
			table = session.types;
		if (table != null)
			table.alias(lowered, fn);
		functionContext.inAsyncLowering = true;
		functionContext.asyncTaskType = TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.ASYNC_TASK),
			[settled]);
		return lowered;
	}

	/**
	 * The argument and result types of `fn` under `substitutions`, and the prologue that fills its defaulted arguments: resolved
	 * where the body is typed from, before its own context is entered.
	 */
	function bodySignature(fn:AstFunction, substitutions:Null<Map<String, CompilerType>>):BodySignature {
		var argumentTypes = argumentTypesOf(fn, substitutions);
		for (index in 0...fn.arguments.length) {
			var argumentValueType = argumentTypes[index];
			if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(argumentValueType))
				fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Native-memory-only type "$argumentValueType" cannot be passed or stored as a Haxe runtime value',
					fn.arguments[index].span);
		}
		var result = substitutions == null ? functionResultType(fn,
			fn.span) : session.declarations.types.resultType(fn, substitutions);
		var prologue = DefaultArguments.prologue(fn.arguments, argumentTypes, session.relations);
		if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(result))
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Native-memory-only type "$result" cannot be returned as a Haxe runtime value', fn.span);
		return {argumentTypes: argumentTypes, result: result, prologue: prologue};
	}

	/** Sets up the body of `fn`, of `signature` (`bodySignature`), to be typed in the context entered for it. */
	function openBody(fn:AstFunction, owner:Null<String>, isStatic:Bool, substitutions:Null<Map<String, CompilerType>>,
			functionName:String, abstractReceiver:Null<CompilerType>, shared:Bool, signature:BodySignature):OpenedBody {
		var declaration = fn,
			argumentTypes = signature.argumentTypes,
			result = signature.result,
			prologue = signature.prologue;
		// A copy is typed again when its default's body changes.
		var copied = fn.interfaceDefault;
		if (copied != null)
			session.readMember(FactAspect.Body, copied.owner, fn.name);
		// The body's names, resolved once: the analyses below read them (docs/design/BODY_RESOLUTION.md). As a lambda's, it is
		// the body as declared, before the default-argument prologue, whose writes are added below; a generic function's is
		// shared with its other specializations and with `GenericInstantiation`.
		var resolution = shared
			? session.syntaxResolutions.ofFunction(declaration)
			: session.syntaxResolutions.resolveBody(declaration);
		context.resolution = resolution;
		context.parameters = fn.arguments;
		// Only a scoped binding can escape.
		if (resolution.declaresScoped)
			compiler.types.analysis.ScopedEscapeChecker.check(fn.arguments, fn.body.decode());
		var lexicalStorage = compiler.types.analysis.StorageRequirements.ofBody(resolution, fn.arguments,
			session.mayHoldValue, session.mayBeKeyPath);
		// Most bodies have none of these: walking an empty map still allocates its walk.
		if (!compiler.core.Maps.isEmpty(lexicalStorage.closureWrites))
			for (binding in lexicalStorage.closureWrites.keys())
				context.storage.addClosureWrite(binding);
		if (resolution.hasWrites())
			for (declaration in resolution.writes().keys())
				context.recordAssignedDeclaration(declaration);
		// A default-argument prologue's fill is no write a closure must share: it runs before the body can make one, so a parameter only it
		// writes is captured by value, and reads typed before a capture agree with the storage the capture leaves.
		if (!compiler.core.Maps.isEmpty(lexicalStorage.mutableCaptures))
			for (binding => name in lexicalStorage.mutableCaptures)
				context.storage.request(binding, '$' + 'cell:' + context.name + ':' + name, MutableCapture);
		if (!compiler.core.Maps.isEmpty(lexicalStorage.exceptionCells))
			for (binding => name in lexicalStorage.exceptionCells)
				context.storage.request(binding, '$' + 'cell:' + context.name + ':' + name, ExceptionEdge);
		var scope = Scope.open();
		scope.setMapPrivacy(MapEscapeAnalysis.fromResolution(resolution, fn.arguments));
		context.scope = scope;
		var isConstructor = owner != null && session.hasClass(owner) && fn.name == "new";
		if (abstractReceiver != null) {
			scope.defineReceiver(abstractReceiver, fn.span);
		} else if (owner != null && !isStatic) {
			scope.defineReceiver(session.representation.receiverType(owner, context.typeSubstitutions), fn.span);
		}
		context.receiver = scope.receiverType();
		var arguments:Array<TypedArgument> = (fn.arguments.length == 0 && abstractReceiver == null)
			? EMPTY_TYPED_ARGUMENTS : [];
		if (abstractReceiver != null) {
			var receiverType:CompilerType = abstractReceiver;
			arguments.push({local: TypedLocal.RECEIVER, type: receiverType});
		}
		// Resolved again inside the body only when no substitutions were given and the body's context supplies some.
		rejectDuplicateParameters(fn.arguments);
		var bodyArgumentTypes = (substitutions != null
			|| context.typeSubstitutions == TypingContext.EMPTY_SUBSTITUTIONS)
			? argumentTypes : argumentTypesOf(declaration, substitutions),
			closureParameters:Null<Array<CheckedParameter>> = null,
			scopedParameters:Null<Array<CheckedParameter>> = null,
			constants = fn.arguments.length == 0 ? null : session.keyPaths.constantsOf(functionName);
		for (index in 0...fn.arguments.length) {
			var argument = fn.arguments[index], type = bodyArgumentTypes[index];
			var parameter = scope.define(argument.name, type, argument.span, true, null, false, null, argument.local);
			switch argument.type {
				case NamedType(name) if (name.startsWith(GenericInstantiation.ITERATION_ARGUMENT)):
					parameter.iterationParameter = true;
				default:
			}
			if (compiler.syntax.AstPredicates.isScopedArgument(argument)) {
				rejectUnscopable(argument.name, type, argument.span);
				if (scopedParameters == null)
					scopedParameters = [];
				scopedParameters.push({local: parameter.local, name: argument.name, span: argument.span});
			}
			if (ClosureEscapes.isBorrowedParameter(type, ArgumentFlags.ofArgument(argument))) {
				if (closureParameters == null)
					closureParameters = [];
				closureParameters.push({local: parameter.local, name: argument.name, span: argument.span});
			} else if (owner != null && !isStatic && compiler.syntax.AstPredicates.escapesOnlyByDefault(argument)
				&& ClosureEscapes.isBorrowedParameter(type, ArgumentFlags.NONE)) {
				// Kept by its package's default, but standing for a method whose callers may pass a closure that lives only as long
				// as the call (ADR 0015).
				var contract = session.declarations.contractBorrowed(owner, fn.name, index);
				if (contract != null) {
					if (closureParameters == null)
						closureParameters = [];
					closureParameters.push({
						local: parameter.local,
						name: argument.name,
						span: argument.span,
						contract: contract
					});
				}
			}
			if (constants != null && constants.exists(argument.name)) {
				parameter.keyPathConstant = constants.get(argument.name);
				continue;
			}
			bindCell(parameter, type);
			var filledByCallee = DefaultArguments.filledByCallee(argument, type, session.relations);
			arguments.push({local: parameter.local, type: type, filledByCallee: filledByCallee ? true : null});
		}
		context.expectedReturnType = result;
		return {
			argumentTypes: argumentTypes,
			result: result,
			prologue: prologue,
			arguments: arguments,
			closureParameters: closureParameters == null ? EMPTY_CHECKED_PARAMETERS : closureParameters,
			scopedParameters: scopedParameters == null ? EMPTY_CHECKED_PARAMETERS : scopedParameters,
			isConstructor: isConstructor
		};
	}

	/**
	 * Types the statements of `fn`'s body, `opened`, into a compact `TypedBody`. `borrows` records the closures passed to
	 * parameters that do not keep them, for the escape checks.
	 */
	function typeOpenedBody(fn:AstFunction, opened:OpenedBody, borrows:Bool):{
		compact:Null<compiler.types.TypedBody>,
		builder:Null<compiler.types.TypedBody.TypedBodyBuilder>
	} {
		var compactBody:Null<compiler.types.TypedBody> = null,
			usedBuilder:Null<compiler.types.TypedBody.TypedBodyBuilder> = null;
		if (!fn.body.isEmpty() || opened.prologue != null) {
			var b = pushBuilder(borrows && (opened.closureParameters.length > 0 || opened.scopedParameters.length > 0)
				? context.borrowedArguments() : null);
			usedBuilder = b;
			try {
				var mark = b.markStmts();
				typeColumnarBlock(fn.body, fn.body.rootStart, fn.body.rootCount, context.scope ?? new Scope(),
					opened.result, opened.prologue);
				var count = b.stmtStack.length - mark;
				var start = b.commitStmts(mark);
				compactBody = finishBuilder(start, count);
			} catch (error:Exception) {
				abortBuilder();
				throw error;
			}
			if (compactBody != null && compactBody.rootCount == 0) {
				compactBody.release();
				compactBody = null;
			}
		}
		return {compact: compactBody, builder: usedBuilder};
	}

	/** Fails where `checked`, a body typed from its source, lets a closure or a `@:scoped` span outlive the call it is lent to. */
	function checkEscapes(checked:Array<TypedStatement>, closureParameters:Array<CheckedParameter>,
			scopedParameters:Array<CheckedParameter>, borrowed:runtime.ObjectMap<TypedExpression, Bool>,
			keeps:Map<String, Map<String, compiler.types.analysis.ClosureEscapes.ClosureEscape>>):Void {
		if (closureParameters.length > 0)
			ClosureEscapes.check(checked, closureParameters, [], borrowed, keeps, true);
		if (scopedParameters.length > 0)
			ScopedSpans.check(checked, scopedParameters, [], borrowed, keeps, isSpanType);
	}

	/** Fails where `fn`'s columnar `compactBody` does not end as declared: returning on every path, or never for `@:noReturn`. */
	function checkCompletionBody(fn:AstFunction, compactBody:Null<compiler.types.TypedBody>,
			result:CompilerType):Void {
		if (compactBody != null) {
			if (compiler.types.analysis.NoReturnDeclarations.has(fn)) {
				if (compiler.types.analysis.AstScan.returnsBody(fn.body))
					fail(DiagnosticCode.FUNCTION_COMPLETION, 'Function ${fn.name} is declared @:noReturn but returns',
						fn.span);
				if (!ControlFlow.alwaysExitsBody(compactBody, (type, cases) -> this.exhaustiveSwitch(type, cases)))
					fail(DiagnosticCode.FUNCTION_COMPLETION,
						'Function ${fn.name} is declared @:noReturn but can finish without throwing', fn.span);
			}
			if ((switch (result) {
				case TVoid: false;
				default: true;
			}) && !ControlFlow.returnsOnEveryPathBody(compactBody,
				(type, cases) -> this.exhaustiveSwitch(type, cases)))
				fail(DiagnosticCode.FUNCTION_COMPLETION, 'Function ${fn.name} does not return on every path', fn.span);
		} else {
			checkCompletion(fn, EMPTY_STATEMENTS, result);
		}
	}

	/** Fails where `fn`'s body, `statements`, does not end as declared: returning on every path, or never for `@:noReturn`. */
	function checkCompletion(fn:AstFunction, statements:Array<TypedStatement>, result:CompilerType):Void {
		if (compiler.types.analysis.NoReturnDeclarations.has(fn)) {
			if (compiler.types.analysis.AstScan.returnsBody(fn.body))
				fail(DiagnosticCode.FUNCTION_COMPLETION, 'Function ${fn.name} is declared @:noReturn but returns',
					fn.span);
			if (!ControlFlow.alwaysExits(statements, (type, cases) -> this.exhaustiveSwitch(type, cases)))
				fail(DiagnosticCode.FUNCTION_COMPLETION,
					'Function ${fn.name} is declared @:noReturn but can finish without throwing', fn.span);
		}
		if ((switch (result) {
			case TVoid: false;
			default: true;
		}) && !ControlFlow.returnsOnEveryPath(statements, (type, cases) -> this.exhaustiveSwitch(type, cases)))
			fail(DiagnosticCode.FUNCTION_COMPLETION, 'Function ${fn.name} does not return on every path', fn.span);
	}

	/** Settles an unannotated function's signature, `inference`, as its body fixed it. */
	function settleInference(inference:DeclarationTypeTable.FunctionInference, declaration:AstFunction,
			monomorphs:MonomorphFrame, argumentTypes:Array<CompilerType>, arguments:Array<TypedArgument>,
			result:CompilerType, fn:AstFunction):Void {
		var signature = settledSignature(declaration, argumentTypes, result);
		for (argument in signature.arguments)
			if (argument != null)
				session.monomorphs.recordDeclarationType(monomorphs, argument);
		var settledResult = signature.result;
		if (settledResult != null)
			session.monomorphs.recordDeclarationType(monomorphs, settledResult);
		inference.settle(signature);
		for (index in 0...arguments.length)
			if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(arguments[index].type))
				fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Native-memory-only type "${arguments[index].type}" cannot be passed or stored as a Haxe runtime value',
					fn.span);
		if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(result))
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Native-memory-only type "$result" cannot be returned as a Haxe runtime value', fn.span);
	}

	static function isNullSafeContext(context:TypingContext):Bool
		return context.nullSafetyMode == Strict || context.nullSafetyMode == StrictThreaded;

	/** The typed function `name` of `fn`, made of what typing gave it. */
	function typedFunction(fn:AstFunction, name:String, origin:Null<String>, typeArguments:Null<Array<CompilerType>>,
			owner:Null<String>, physicalOwner:Null<String>, isStatic:Bool, isConstructor:Bool, takesReceiver:Bool,
			arguments:Array<TypedArgument>, result:CompilerType,
			body:Null<compiler.types.TypedBody>, cells:Map<TypedLocal, String>,
			warnings:Array<compiler.core.Diagnostic>, isNullSafe:Bool):TypedFunction {
		var isInline = hasFunctionMetadata(fn, "noInline")
			? compiler.types.TypedAst.InlineRequest.Never : fn.isInline == true
			? compiler.types.TypedAst.InlineRequest.Inline : compiler.types.TypedAst.InlineRequest.Unspecified,
			isKept = hasFunctionMetadata(fn, "keep"),
			isExposed = hasFunctionMetadata(fn, "expose"),
			isNoGc = noGcIslands.isChecked(fn, owner),
			dispatchEntry = (!isConstructor && !takesReceiver && arguments.length == fn.arguments.length
				&& DefaultArguments.hasDispatchEntryForTyped(fn.arguments, arguments,
				session.relations)) ? DefaultArguments.dispatchName(name) : null,
			// A constructor's own array: the class's initialization check adds its findings to it after it is typed
			// (`NullSafetyInitialization.check`), and the array every other function without warnings shares must stay empty.
			keptWarnings = warnings.length == 0 && !isConstructor ? EMPTY_WARNINGS : warnings.copy();
		if (origin == null)
			return {
				name: name,
				role: UserFunction,
				origin: null,
				typeArguments: typeArguments,
				owner: owner,
				physicalOwner: physicalOwner,
				isStatic: isStatic,
				isConstructor: isConstructor,
				isInline: isInline,
				isKept: isKept,
				isExposed: isExposed,
				isNullSafe: isNullSafe,
				isNoGc: isNoGc,
				arguments: arguments,
				result: result,
				dispatchEntry: dispatchEntry,
				body: body,
				cells: cells,
				cellCaptures: EMPTY_STRING_MAP,
				span: fn.span,
				warnings: keptWarnings
			};
		return {
			name: name,
			role: GenericFunction,
			origin: origin,
			originKind: compiler.types.TypedAst.FunctionOriginKind.Specialization,
			typeArguments: typeArguments,
			owner: owner,
			physicalOwner: physicalOwner,
			isStatic: isStatic,
			isConstructor: isConstructor,
			isInline: isInline,
			isKept: isKept,
			isExposed: isExposed,
			isNullSafe: isNullSafe,
			isNoGc: isNoGc,
			arguments: arguments,
			result: result,
			dispatchEntry: dispatchEntry,
			body: body,
			cells: cells,
			cellCaptures: EMPTY_STRING_MAP,
			span: fn.span,
			warnings: keptWarnings
		};
	}

	/**
	 * Types the body of `fn`, a generic body (`GenericBody`), once: under its declaration's name, with its own and its owner's type
	 * parameters as themselves, into an output of its own that no unit merges. `terms` gives those parameters' substitutions and
	 * the receiver the body takes as its first argument, if any, as what the body's typing reads. Every representation of it is
	 * made from this typing by the elaboration pass (`elaborateFunction`), and it is the body's check. An error is kept with it,
	 * and every function made from it fails with it.
	 */
	public function typeGenericBody(fn:AstFunction, owner:Null<String>, isStatic:Bool,
			terms:() -> {substitutions:Map<String, CompilerType>, receiver:Null<CompilerType>}):GenericBody {
		if (fn.body.skipped)
			throw new compiler.syntax.AstBody.BodyRequired(fn.name, fn.span.file.path);
		var name = owner == null ? fn.name : owner + "." + fn.name,
			partial = partialBody,
			mark = session.checkpoint(),
			begun = session.beginGenericBody(),
			typing = session.checkpoint(),
			substitutions:Map<String, CompilerType> = [],
			receiver:Null<CompilerType> = null,
			given:Null<{substitutions:Map<String, CompilerType>, receiver:Null<CompilerType>}> = null;
		partialBody = false;
		var pool = ScopePool.worker(), around = pool.suspend();
		try {
			given = terms();
			substitutions = given.substitutions;
			receiver = given.receiver;
			// An interface's default as a class was given it (`InterfaceDefaults`): the interface's type parameters are what the
			// class implements it with.
			var copied = fn.interfaceDefault;
			if (copied != null)
				substitutions = defaultSubstitutions(copied, substitutions, fn.span);
			var typed = typingFunction(name, () -> {
				var signature = bodySignature(fn, substitutions),
					functionContext = session.enterGenericBody(name, substitutions);
				functionContext.keepsPartial = partial;
				if (fn.isUnsafe == true)
					functionContext.unsafeDepth = 1;
				var bodyFn = fn;
				if (fn.isAsync == true) {
					// Unannotated, its result is what the declaration's own typing inferred.
					var settled = asyncResult(signature.result);
					if (settled == null)
						rejectAsyncResult(fn, signature.result);
					bodyFn = lowerAsync(fn, settled ?? TVoid, false, functionContext);
				}
				var opened = openBody(bodyFn, owner, isStatic, substitutions, name, receiver, bodyFn == fn, signature),
					monomorphs = session.monomorphs.begin(session.closureConversion.mark()),
					typedBody = typeOpenedBody(bodyFn, opened, true),
					borrowedIds = typedBody.builder != null && typedBody.builder.lastBorrowedExprIds.length > 0
						? typedBody.builder.lastBorrowedExprIds.copy() : null,
					map = settleFrame(monomorphs),
					compactBody = typedBody.compact != null && map != null ? map.mapTypedBody(typedBody.compact)
						: typedBody.compact;
				if (!partial)
					checkCompletionBody(fn, compactBody, opened.result);
				var cells = [];
				functionContext.storage.forEachBoundCell((local, cellClass, type, kind) -> cells.push({
					local: local,
					cellClass: cellClass,
					type: session.monomorphs.settled(type),
					kind: kind
				}));
				leaveBody(functionContext);
				{
					arguments: opened.arguments,
					result: opened.result,
					body: compactBody,
					borrowedExprIds: borrowedIds,
					isConstructor: opened.isConstructor,
					context: functionContext,
					cells: cells,
					closureParameters: opened.closureParameters,
					scopedParameters: opened.scopedParameters
				};
			});
			pool.resume(around);
			var made = session.endGenericBody(begun);
			return new GenericBody(name, fn, owner, isStatic, receiver, substitutions, made.reads, {
				arguments: typed.arguments,
				result: typed.result,
				body: typed.body,
				borrowedExprIds: typed.borrowedExprIds,
				isConstructor: typed.isConstructor,
				output: made.output,
				context: typed.context,
				cells: typed.cells,
				closureParameters: typed.closureParameters,
				scopedParameters: typed.scopedParameters
			}, null);
		} catch (error:CompileError) {
			pool.resume(around);
			// What it read before it failed is read by what fails with it, as an edit there may fix it.
			session.rewind(typing);
			var made = session.endGenericBody(begun);
			session.rewind(mark);
			// The editor indexes what its statements that type give, as of a declared body (`typeFunction`).
			var known = given;
			if (!partial && known != null) {
				var captured = known;
				session.recordFailedBody(name, () -> typePartialFunction(() -> checkedFunction(typeGenericBody(fn,
					owner, isStatic, () -> captured))));
			}
			return new GenericBody(name, fn, owner, isStatic, receiver, substitutions, made.reads, null, error);
		} catch (error:Exception) {
			pool.resume(around);
			throw error;
		}
	}

	/** Runs `GenericBody.check`'s checks on `body`, in its context. */
	public function checkOnce(body:GenericBody, closureParameters:Array<CheckedParameter>,
			scopedParameters:Array<CheckedParameter>):Void {
		var compactBody = body.body;
		if (compactBody == null)
			return;
		if (closureParameters.length > 0 || scopedParameters.length > 0) {
			var borrowed = new runtime.ObjectMap<TypedExpression, Bool>();
			var checked = body.borrowedExprIds != null ? compactBody.decodeWithBorrowed(body.borrowedExprIds,
				borrowed) : compactBody.decode();
			checkEscapes(checked, closureParameters, scopedParameters, borrowed, context.lambdaKeeps());
		}
		session.borrowedViews.check(compactBody, body.arguments, body.result, body.borrowedExprIds,
			body.declaration.span);
		noGcIslands.check(body.declaration, body.owner, compactBody, body.arguments, body.result);
		compiler.types.analysis.LostStructChanges.checkBody(compactBody, body.arguments, session.relations,
			session.warn);
	}

	/**
	 * Makes the function of `body` that `elaboration` elaborates (`GenericElaboration`): `specializedName`, the specialization of
	 * `physicalOwner` with `ownerTypeArguments`, or the declaration itself where it is null. It is made in a context of its own name,
	 * as typing it there would make it: what the body's typing made and read is made and read again under that name, then the
	 * pass makes its code. The declaration itself is checked once as its source is (`GenericBody.check`).
	 */
	public function elaborateFunction(body:GenericBody, specializedName:Null<String>, physicalOwner:Null<String>,
			ownerTypeArguments:Null<Array<CompilerType>>, elaboration:GenericElaboration):TypedFunction {
		if (body.error != null) {
			// The function fails as its body did, reading what it read until then.
			session.replayReads(body.reads);
			body.requireTyped();
		}
		var typed = requiredBodyContext(body.context),
			made = requiredOutput(body.output),
			checkWarnings = specializedName == null ? body.check(this, session) : EMPTY_WARNINGS,
			fn = body.declaration,
			owner = body.owner,
			functionName = specializedName ?? body.name;
		return typingFunction(functionName, () -> {
			var functionContext = enterBody(functionName, body.substitutions, specializedName == null ? null : owner,
				specializedName == null ? null : body.name);
			var rename = new BodyRename(body.name, functionName),
				temporaries =
					new runtime.ObjectMap<compiler.syntax.Ast.TemporaryNumbers, compiler.syntax.Ast.TemporaryNumbers>(),
				contexts = new runtime.ObjectMap<TypingContext, TypingContext>();
			function numbers(typedNumbers:compiler.syntax.Ast.TemporaryNumbers):compiler.syntax.Ast.TemporaryNumbers {
				var copy = temporaries.get(typedNumbers);
				if (copy == null)
					temporaries.set(typedNumbers, copy = typedNumbers.copy());
				return copy;
			}
			functionContext.adoptState(typed, numbers(typed.temporaries));
			contexts.set(typed, functionContext);
			for (warning in body.warnings)
				functionContext.warnings.push(warning);
			for (warning in checkWarnings)
				functionContext.warnings.push(warning);
			// A decision left in a lambda's context is made in the same lambda of this function.
			elaboration.forFunction(rename, decisionContext -> {
				var mapped = contexts.get(decisionContext);
				if (mapped == null) {
					mapped = new TypingContext(rename.name(decisionContext.name), decisionContext.typeSubstitutions,
						decisionContext.lexicalOwner, decisionContext.sourceFunctionName);
					mapped.adoptState(decisionContext, numbers(decisionContext.temporaries));
					contexts.set(decisionContext, mapped);
				}
				mapped;
			});
			var elaborationMark = session.closureConversion.mark(),
				usesMark = session.output.parameterUseCount();
			session.replayReads(body.reads);
			made.replayInto(session, new GenericBody.GenericBodyCopy(rename));
			var compactBody = body.body != null ? elaboration.mapTypedBody(body.body, false) : null,
				arguments = [for (argument in body.arguments) {
					local: elaboration.local(argument.local),
					type: elaboration.type(argument.type),
					filledByCallee: argument.filledByCallee
				}],
				result = elaboration.type(body.result);
			// How a specialization holds its values, a box included, is known only here.
			if (specializedName != null)
				noGcIslands.check(fn, owner, compactBody, arguments, result);
			session.closureConversion.mapTypesSince(elaborationMark, elaboration);
			session.elaborateParameterUses(usesMark, elaboration.type);
			var typeArguments:Null<Array<CompilerType>> = ownerTypeArguments,
				typeParameters = fn.typeParameters;
			if (specializedName != null && typeParameters != null) {
				var resolvedArguments:Array<CompilerType> = [];
				for (parameter in typeParameters) {
					if (!body.substitutions.exists(parameter))
						throw new InternalError('Missing specialization for type parameter "$parameter"');
					// An elaborated body is typed with its parameters as themselves: its type arguments are what they represent.
					resolvedArguments.push(elaboration.type(requiredMapValue(body.substitutions, parameter)));
				}
				typeArguments = resolvedArguments;
			}
			var cells:Map<TypedLocal, String> = EMPTY_CELLS;
			if (body.cells.length > 0 || functionContext.storage.hasCells()) {
				cells = functionContext.storage.cellsCopy();
				for (cell in body.cells)
					cells.set(elaboration.local(cell.local), rename.name(cell.cellClass));
			}
			var resultFunction = typedFunction(fn, functionName, specializedName == null ? null : body.name,
				typeArguments, owner, physicalOwner, body.isStatic, body.isConstructor, body.receiver != null,
				arguments,
				result, compactBody, cells,
				functionContext.warnings, isNullSafeContext(functionContext));
			for (cell in body.cells)
				session.closureConversion.addCell(rename.name(cell.cellClass), elaboration.type(cell.type), cell.kind);
			if (functionContext.storage.hasCells())
				functionContext.storage.forEachCell((cellClass, type,
					kind) -> session.closureConversion.addCell(cellClass,
					elaboration.type(session.monomorphs.settled(type)), kind));
			if (resultFunction.dispatchEntry != null)
				session.closureConversion.addFunction(elaboration.typedFunction(dispatchEntry(resultFunction, fn,
					physicalOwner == null ? owner : physicalOwner, body.substitutions)));
			leaveBody(functionContext);
			resultFunction;
		});
	}

	/** The function of `body` as it typed once, under its declaration's name: what the editor keeps of its check (`keepChecked`). */
	public function checkedFunction(body:GenericBody):TypedFunction {
		body.requireTyped();
		var cells:Map<TypedLocal, String> = body.cells.length == 0 ? EMPTY_CELLS : [];
		for (cell in body.cells)
			cells.set(cell.local, cell.cellClass);
		return typedFunction(body.declaration, body.name, null, null, body.owner, null, body.isStatic,
			body.isConstructor,
			body.receiver != null, body.arguments, body.result, body.body, cells, body.warnings, false);
	}

	static function requiredBodyContext(context:Null<TypingContext>):TypingContext {
		if (context == null)
			throw new InternalError("A generic body that typed has no context");
		return context;
	}

	static function requiredOutput(output:Null<TypingOutput>):TypingOutput {
		if (output == null)
			throw new InternalError("A generic body that typed has no output");
		return output;
	}

	/** `valueId` crossing to `target`, of substituted types, as `TypeRepresentation.boundaryCastId` makes it (`GenericElaboration`). */
	public function elaborateBoundaryId(valueId:compiler.types.TypedBody.TypedExprId,
			target:CompilerType):compiler.types.TypedBody.TypedExprId
		return session.representation.boundaryCastId(activeBuilder, valueId, target);

	/** `valueId` cast to `target` at `span`, of substituted types, as an unsafe `cast` makes it (`GenericElaboration`). */
	public function elaborateCastId(valueId:compiler.types.TypedBody.TypedExprId, target:CompilerType, span:SourceSpan,
			fromDynamic:Bool):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder,
			castsNull = ConversionResolver.isNullValueId(b, valueId);
		if (!castsNull)
			conversionResolver.recordStructureOpenings(b.exprTypeAt(valueId), target);
		return conversionResolver.adaptFunctionId(b, valueId, target, span, fromDynamic && !castsNull);
	}

	/** `valueId` bound to a new location of `target`, a substituted type, as `ValueCopy.bindId` makes it (`GenericElaboration`). */
	public function elaborateBindingId(valueId:compiler.types.TypedBody.TypedExprId,
			target:CompilerType):compiler.types.TypedBody.TypedExprId
		return ValueCopy.bindId(session, activeBuilder, valueId, target);

	/** `operation` on `argIds`, of substituted types, with the helper the types ask for (`GenericElaboration`). */
	public function elaborateOperationId(operation:compiler.types.TypedAst.ParameterOperation,
			argIds:Array<compiler.types.TypedBody.TypedExprId>,
			span:SourceSpan):compiler.types.TypedBody.TypedExprId
		return switch operation {
			case Equality(name): callResolver.builtinFunctions.equalityCallId(name, argIds[0], argIds[1], span);
			case ArraySearch(name): callResolver.builtinMethods.arraySearchId(name, argIds[0], argIds[1], span, true);
			case Hash: callResolver.builtinFunctions.hashCallId(argIds[0], span);
			case Compare: callResolver.builtinFunctions.compareCallId(argIds[0], argIds[1], span);
			case ToString: StringConversion.convertValueId(session, argIds[0], this);
			case RawPointer(name): callResolver.rawMemory.rawPointerOperationId(name, argIds, span);
			case SpanElement: callResolver.rawMemory.spanElementOperationId(argIds, span);
			case EnumReflection(name): callResolver.enums.enumValueOperationId(name, argIds[0], argIds.slice(1),
				new Scope(), span);
			case LayoutQuery(kind, type, field): expressionTyper.layoutQueryId(kind, type, field, span);
			case BytesStruct(name, type): callResolver.bytesStructs.operationId(name, type, argIds, span);
			case NullComparison: expressionTyper.nullComparisonId(argIds[0], argIds[1], span);
			case NumericBinary(op): expressionTyper.elaborateNumericBinaryId(op, argIds[0], argIds[1], span);
			case NumericUnary(op): expressionTyper.elaborateNumericUnaryId(op, argIds[0], span);
			case NumericIntLiteral(value, target): expressionTyper.elaborateNumericIntLiteralId(value, target, span);
			case NumericFloatLiteral(value, target): expressionTyper.elaborateNumericFloatLiteralId(value, target,
				span);
			case GenericCall(_),
				Represented(_): throw new InternalError("The elaboration pass makes this operation itself");
		};

	/** What `decision` makes of `valueIds` where `map` substitutes the body's type parameters (`GenericElaboration`). */
	public function elaborateDecisionId(decision:compiler.types.TypedAst.ParameterDecision,
			valueIds:Array<compiler.types.TypedBody.TypedExprId>,
			@:escaping map:(CompilerType) -> CompilerType):compiler.types.TypedBody.TypedExprId
		return session.elaborateDecisionId(activeBuilder, decision, valueIds, map);

	/** The name the provisional `provisional` stands for where `map` substitutes the body's type parameters (`GenericElaboration`). */
	public function elaborateName(provisional:String, map:(CompilerType) -> CompilerType):String
		return session.elaborateParameterName(provisional, map);

	/**
	 * The generic call `call` on `argIds`, as the body typed them, made for the types `represent` gives the body's own: its
	 * callee's specialization requested and typed (`GenericElaboration`).
	 */
	public function elaborateGenericCallId(call:compiler.types.TypedAst.ParameterGenericCall,
			argIds:Array<compiler.types.TypedBody.TypedExprId>, span:SourceSpan,
			@:escaping represent:(CompilerType) -> CompilerType):compiler.types.TypedBody.TypedExprId {
		// The callee's owner layout is the representation's too (`TypeRepresentation.ownerLayout`).
		var context = session.currentContext, previous = context.localTypeRepresentation;
		context.localTypeRepresentation = represent;
		try {
			var made = genericInstantiation.makeCallId(call, argIds, span, represent);
			context.localTypeRepresentation = previous;
			return made;
		} catch (error:Exception) {
			context.localTypeRepresentation = previous;
			throw error;
		}
	}

	/**
	 * The signature a read of the unannotated function `fn` gets while its body is typed: a type variable for each unannotated
	 * argument without a default (nullable when the argument is optional) and for an unannotated result, made in the body's own
	 * frame; an unannotated argument with a default has the default's type.
	 */
	function provisionalSignature(fn:AstFunction, name:String,
			substitutions:Null<Map<String, CompilerType>>):compiler.types.DeclarationTypes.InferredSignature {
		var arguments:Array<Null<CompilerType>> = [];
		for (argument in fn.arguments) {
			var defaultValue = argument.defaultValue;
			if (!compiler.syntax.AstFunctions.isInferred(argument.type))
				arguments.push(null);
			else if (defaultValue != null)
				arguments.push(session.declarations.declaredTypes.argumentType(argument, substitutions,
					defaultValueType(defaultValue, context.lexicalOwner)));
			else {
				var variable = requiredType(session.monomorphs.create(argumentOrigin(argument.name, name),
					argument.span));
				arguments.push(AstPredicates.isNullableArgument(argument) ? TNullable(variable) : variable);
			}
		}
		return {
			arguments: arguments,
			result: compiler.syntax.AstFunctions.isInferred(fn.result)
				? requiredType(session.monomorphs.create('the return type of function "$name"',
				fn.span)) : null
		};
	}

	/**
	 * Closes the signature of the unannotated function `fn` once its body is typed, before its frame is settled: a result no value
	 * return fixed is Void, as in Haxe, and a type variable of the signature that nothing in the body fixed is an error asking for an
	 * annotation, since only a caller, in another unit, could fix it (docs/design/LAZY_DECLARATION_TYPING.md, decision 1).
	 */
	function closeSignature(fn:AstFunction, name:String, argumentTypes:Array<CompilerType>, result:CompilerType):Void {
		if (compiler.syntax.AstFunctions.isInferred(fn.result)) {
			if (compiler.types.Monomorphs.isUnbound(result))
				compiler.types.Monomorphs.close(result, TVoid);
			var unfixed = compiler.types.Monomorphs.firstUnfixed(result);
			if (unfixed != null)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Cannot infer the return type of function "$name": nothing in its body fixes ${unfixed.origin}; annotate it',
					fn.span);
		}
		for (index in 0...fn.arguments.length) {
			var argument = fn.arguments[index];
			if (!compiler.syntax.AstFunctions.isInferred(argument.type) || argument.defaultValue != null)
				continue;
			var unfixed = compiler.types.Monomorphs.firstUnfixed(argumentTypes[index]);
			if (unfixed != null)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Cannot infer the type of argument "${argument.name}" of function "$name": nothing in its body fixes '
					+ (unfixed.origin == argumentOrigin(argument.name, name) ? "it" : unfixed.origin) + "; annotate it",
					argument.span);
		}
	}

	static function argumentOrigin(argument:String, functionName:String):String
		return 'the type of argument "$argument" of function "$functionName"';

	/** The settled signature of the unannotated function `fn`: its unannotated parts, with their type variables replaced. */
	function settledSignature(fn:AstFunction, argumentTypes:Array<CompilerType>,
			result:CompilerType):compiler.types.DeclarationTypes.InferredSignature
		return {
			arguments: [
				for (index in 0...fn.arguments.length)
					compiler.syntax.AstFunctions.isInferred(fn.arguments[index].type)
					? session.monomorphs.settled(argumentTypes[index]) : null
			],
			result: compiler.syntax.AstFunctions.isInferred(fn.result)
				? session.monomorphs.settled(result) : null
		};

	/**
	 * The dispatch entry of `body`, typed from `fn`, when it has one (`DefaultArguments`): it takes `Null<T>` for each
	 * argument with a value default, replaces null with the default and calls `body`. Its defaults are typed here, once,
	 * in the function's own unit.
	 */
	function dispatchEntry(body:TypedFunction, fn:AstFunction, receiverOwner:Null<String>,
			substitutions:Null<Map<String, CompilerType>>):TypedFunction {
		var span = fn.span,
			arguments:Array<TypedArgument> = [],
			db = pushBuilder();
		try {
			var defaultIds:Array<TypedExprId> = [];
			for (index in 0...fn.arguments.length) {
				var argument = fn.arguments[index],
					parameter = body.arguments[index];
				defaultIds.push(DefaultArguments.valueDefault(argument, parameter.type, session.relations)
					? coerceId(typeDefaultExpressionId(argument, parameter.type, body.name), parameter.type,
					'default argument ${index + 1} to "${body.name}"')
					: TypedExprId.NONE);
			}
			var rootMark = db.markStmts(),
				argMark = db.markExprs();
			if (!body.isStatic && receiverOwner != null) {
				// A generic owner's shared body takes its receiver as the erased class, as its method slot does.
				var declaration = session.classDecls.header(requiredString(body.owner));
				db.pushExpr(db.emitLocal(TypedLocal.RECEIVER,
					(declaration != null
					&& declaration.typeParameters.length > 0) ? CompilerTypes.bareInstance(NominalKind.Class,
					DeclarationId.of(receiverOwner)) : session.representation.receiverType(requiredString(body.owner),
					context.typeSubstitutions), span));
			}
			for (index in 0...fn.arguments.length) {
				// The entry is a function of its own, so its arguments are locals of its own, spelt as the body's.
				var argument = fn.arguments[index],
					parameter = body.arguments[index],
					local = new TypedLocal(parameter.local.text, parameter.local.sourceName),
					defaultId = defaultIds[index];
				if (defaultId == TypedExprId.NONE) {
					arguments.push({local: local, type: parameter.type});
					db.pushExpr(db.emitLocal(local, parameter.type, argument.span));
					continue;
				}
				var boxedType = CompilerTypes.nullable(parameter.type),
					boxedId = db.emitLocal(local, boxedType, argument.span),
					absentId = db.emitBinary(KEqual, boxedId,
						db.emitNullableWrapId(db.emitNullLiteral(TNull, argument.span), boxedType, argument.span),
						TBool, argument.span);
				arguments.push({local: local, type: boxedType});
				db.pushExpr(db.emitConditional(absentId, defaultId,
					db.emitCastId(boxedId, parameter.type, argument.span), parameter.type, argument.span));
			}
			var argCount = db.exprStack.length - argMark,
				callId = db.emitCallIds(body.name, db.commitExprs(argMark), argCount, body.result, span);
			switch body.result {
				case TVoid:
					db.pushStmt(db.emitExpressionStmtId(callId, span));
					db.pushStmt(db.emitReturnVoid(span));
				default:
					db.pushStmt(db.emitReturnId(callId, span));
			}
			var rootCount = db.stmtStack.length - rootMark,
				compactBody = finishBuilder(db.commitStmts(rootMark), rootCount);
			// The dispatch entry is the function's own second entry, not a boundary helper: the scalar call ABI applies to it.
			return {
				name: requiredString(body.dispatchEntry),
				role: DefaultArgumentsFunction,
				origin: body.name,
				originKind: compiler.types.TypedAst.FunctionOriginKind.Helper,
				typeArguments: body.typeArguments,
				owner: body.owner,
				physicalOwner: body.physicalOwner,
				isStatic: body.isStatic,
				isConstructor: false,
				arguments: arguments,
				result: body.result,
				body: compactBody,
				cells: [],
				cellCaptures: [],
				span: span
			};
		} catch (error:Exception) {
			abortBuilder();
			throw error;
		}
	}

	/**
	 * Ends a body's type variables (`Monomorphs`): one nothing filled is Dynamic (or an error, for a `new Map()`), and every
	 * one is replaced by its type in the body's statements, its lambdas and their cache entries, and its closure cells, so none leaves the typer.
	 */
	public function settleMonomorphsEmpty(frame:MonomorphFrame):Void {
		settleFrame(frame);
	}

	public function settleMonomorphsBody(frame:MonomorphFrame,
			body:compiler.types.TypedBody):compiler.types.TypedBody {
		var map = settleFrame(frame);
		return map == null ? body : map.mapTypedBody(body);
	}

	/**
	 * A function or lambda may not name two parameters alike. Haxe lets the last one win; that is almost always a mistake,
	 * so Haxeon reports it, as Rust does.
	 */
	public static function rejectDuplicateParameters(arguments:Array<AstArgument>):Void {
		if (arguments.length < 2)
			return;
		var seen:Map<String, Bool> = [];
		for (argument in arguments) {
			if (argument.name == "_")
				continue;
			if (seen.exists(argument.name))
				fail(DiagnosticCode.DUPLICATE_PARAMETER_OR_FIELD, 'Duplicate parameter "${argument.name}"',
					argument.span);
			seen.set(argument.name, true);
		}
	}

	static function requiredInitializer(field:compiler.syntax.Ast.AstField):AstExpression {
		var initializer = field.initializer;
		if (initializer == null)
			throw new InternalError('Field "${field.name}" has no initializer');
		return initializer;
	}

	/**
	 * A field initializer, typed as a body is: in a type-variable frame of its own, so an empty `[]`, `new Map()` or `null` inside it
	 * (in a comprehension, a nested literal, a lambda's locals) is settled by what follows it there, as in a function body.
	 */
	public function typeFieldInitializer(field:compiler.syntax.Ast.AstField, scope:Scope, type:CompilerType,
			label:String):TypedBody {
		// What it tolerates belongs to this initializer unit (`UnitKind.Initializer`), not the body that read the field first.
		var declarations = session.declarations, enclosingFunction = declarations.typingFunction;
		declarations.typingFunction = session.currentContext.functionName;
		try {
			var typed = typeFieldInitializerExpression(field, scope, type, label);
			declarations.typingFunction = enclosingFunction;
			return typed;
		} catch (error:Exception) {
			declarations.typingFunction = enclosingFunction;
			throw error;
		}
	}

	function typeFieldInitializerExpression(field:compiler.syntax.Ast.AstField, scope:Scope, type:CompilerType,
			label:String):TypedBody {
		var expression = requiredInitializer(field);
		context.resolution = session.syntaxResolutions.ofInitializer(field);
		var frame = session.monomorphs.begin(session.closureConversion.mark()),
			b = pushBuilder(),
			typed:TypedBody;
		try {
			var exprId = coerceId(expressionTyper.typedValueId(typeExpressionId(expression, scope, type)), type, label,
				DiagnosticCode.ASSIGNMENT_OR_BINDING,
				FieldInitializer(field.name, field.declarationSpan == null ? field.span : field.declarationSpan));
			var rootMark = b.markStmts();
			b.pushStmt(b.emitExpressionStmtId(exprId, b.exprSpanAt(exprId)));
			typed = finishBuilder(b.commitStmts(rootMark), 1);
		} catch (error:Exception) {
			abortBuilder();
			session.monomorphs.discard(frame);
			throw error;
		}
		var map = settleFrame(frame);
		return map == null ? typed : map.mapTypedBody(typed);
	}

	/**
	 * The initializer of the unannotated field `name` of `owner`, whose type is the field's (docs/design/LAZY_DECLARATION_TYPING.md).
	 * It is typed in a frame of its own, and the field's type is final when the frame is settled: a type variable of that type that
	 * nothing in the initializer fixes (`[]`, `new Map()`, a lone `null`) is an error asking for an annotation, since only a later
	 * use, in another unit, could fix it. While it is typed, a read of the field itself gets `provisional`'s argument, a type
	 * variable of this frame that the initializer's type then fills, as a self-reference reads its own field in Haxe.
	 */
	public function typeInferredFieldInitializer(declared:compiler.syntax.Ast.AstField, scope:Scope, owner:String,
			provisional:(CompilerType) -> Void):TypedBody {
		var declarations = session.declarations, enclosingFunction = declarations.typingFunction;
		declarations.typingFunction = session.currentContext.functionName;
		try {
			var typed = typeInferredFieldInitializerExpression(declared, scope, owner, provisional);
			declarations.typingFunction = enclosingFunction;
			return typed;
		} catch (error:Exception) {
			declarations.typingFunction = enclosingFunction;
			throw error;
		}
	}

	function typeInferredFieldInitializerExpression(declared:compiler.syntax.Ast.AstField, scope:Scope, owner:String,
			provisional:(CompilerType) -> Void):TypedBody {
		var expression = requiredInitializer(declared),
			name = declared.name,
			isStatic = declared.isStatic,
			span = declared.span;
		context.resolution = session.syntaxResolutions.ofInitializer(declared);
		var frame = session.monomorphs.begin(session.closureConversion.mark()),
			field = 'field "$owner.$name"',
			b = pushBuilder(),
			typed:TypedBody;
		frame.declaration = '$owner.$name';
		frame.declarationIsField = true;
		try {
			var self = requiredType(session.monomorphs.create('the type of $field', span));
			provisional(self);
			var valueId = expressionTyper.typedValueId(typeExpressionId(expression, scope, null)),
				valueType = b.exprTypeAt(valueId);
			if (TypeRelations.equals(valueType, TNull))
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Cannot infer the type of $field: nothing in its initializer fixes the type of its null value; annotate the field\'s type',
					span);
			compiler.types.Monomorphs.unify(self, valueType);
			var unfixed = compiler.types.Monomorphs.firstUnfixed(valueType);
			if (unfixed != null)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Cannot infer the type of $field: nothing in its initializer fixes ${unfixed.origin}; annotate the field\'s type',
					span);
			var exprId = coerceId(valueId, valueType, isStatic ? 'static $field' : field,
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			var rootMark = b.markStmts();
			b.pushStmt(b.emitExpressionStmtId(exprId, b.exprSpanAt(exprId)));
			typed = finishBuilder(b.commitStmts(rootMark), 1);
		} catch (error:Exception) {
			abortBuilder();
			session.monomorphs.discard(frame);
			throw error;
		}
		var map = settleFrame(frame), settled = map == null ? typed : map.mapTypedBody(typed);
		session.monomorphs.recordDeclarationType(frame, TypedBody.initializerType(settled));
		return settled;
	}

	/**
	 * Ends `frame` and settles its type variables: an unbound one is Dynamic, as in Haxe, except a `new Map()`'s key and value,
	 * which are an error (`MonomorphCell.mustBeFixed`); then closes its literals' structures. Returns the map that writes the
	 * settled types into what was typed in the frame (closure conversions and lambdas are mapped here), or null when the frame
	 * made neither.
	 */
	function settleFrame(frame:MonomorphFrame):Null<compiler.types.TypedTypeMap> {
		session.monomorphs.end(frame);
		var added = frame.added();
		if (added == null || (added.cells.length == 0 && added.literals.length == 0 && added.uses.length == 0
			&& added.settledValues.length == 0))
			return null;
		var unfixed:Null<compiler.types.Type.MonomorphCell> = null;
		for (cell in added.cells) {
			if (!compiler.types.Monomorphs.isUnbound(TMonomorph(cell)))
				continue;
			// Otherwise it is Dynamic, as an unbound monomorph is in Haxe, which says nothing of it. Every one is settled before an
			// error is reported, so that none is left open after the body fails.
			if (cell.mustBeFixed && unfixed == null)
				unfixed = cell;
			var localName = cell.localName, localSpan = cell.localSpan;
			if (localName != null && localSpan != null && !cell.mustBeFixed) {
				var unboundName:String = localName, unboundSpan:SourceSpan = localSpan;
				session.output.records.lintFacts().unboundLocals.push({
					name: unboundName,
					span: unboundSpan,
					what: cell.origin,
					unit: session.currentContext.name
				});
			}
			compiler.types.Monomorphs.unify(TMonomorph(cell), TDynamic);
		}
		// The literals' structures close once their fields' type variables are settled: each is named after its final fields.
		session.monomorphs.closeFrame(frame);
		if (unfixed != null)
			fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Cannot infer ${unfixed.origin}: nothing after it fixes it; give it a type', unfixed.span);
		var settlement = session.monomorphs.settleUses(frame);
		var map = new compiler.types.TypedTypeMap(added.literals.length == 0
			? compiler.types.Monomorphs.resolve : session.monomorphs.settled, settlement);
		session.closureConversion.mapTypesSince(frame.conversionMark, map);
		for (key in added.lambdaKeys)
			session.mapCachedLambda(key, map);
		return map;
	}

	public function bindCell(binding:compiler.types.analysis.Scope.LocalBinding, type:CompilerType):Void {
		var declaration = binding.declaration;
		// Refine conservative receiver writes once their type is known. Whole assignments keep their storage and flow effects.
		if (context.storage.candidateKind(declaration) == MutableCapture
			&& !context.assignsDeclaration(declaration)) {
			if (referenceCapture(type)) {
				context.storage.removeClosureWrite(declaration);
				return;
			}
			if (valueCapture(type))
				context.storage.removeClosureWrite(declaration);
		}
		context.storage.bind(declaration, binding.local, type);
	}

	function referenceCapture(type:CompilerType):Bool
		return switch type {
			case TNullable(element): referenceCapture(element);
			case TInstance(NominalKind.Class, name, _): session.classDecls.existsById(name.symbol)
				&& !session.relations.isValueClass(type);
			case TFunction(_, _, _), TAbstract(_, _, _), TDynamic, TNativeAbstract(_): false;
			default: TypeRelations.isReference(type);
		};

	function valueCapture(type:CompilerType):Bool
		return switch type {
			case TNullable(element): valueCapture(element);
			default: session.relations.isValueClass(type);
		};

	/** A cleanup cannot replace a pending exit with a transfer out of its own body. */
	/**
	 * Rejects a `return`, and a `break` or `continue` that leaves the deferred block, in the block of `body` at
	 * `[start, start + count)`; `loopDepth` counts the loops inside the deferred block around it.
	 */
	function validateDeferredBlock(body:AstBody, start:Int, count:Int, loopDepth:Int):Void {
		for (index in 0...count) {
			var id:AstStmtId = body.poolAt(start + index);
			while (body.stmtKindAt(id) == SAnnotatedStatement)
				id = body.stmtArg1At(id);
			body.forEachStmtChild(id, expression -> validateDeferredExpression(body, expression, loopDepth),
				(_, _) -> {});
			switch body.stmtKindAt(id) {
				case SReturn | SReturnVoid:
					fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot return from a deferred statement",
						body.stmtSpanAt(id));
				case SBreak | SContinue if (loopDepth == 0):
					fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot leave a deferred statement with break or continue",
						body.stmtSpanAt(id));
				case SIf | STry | SSwitch:
					body.forEachStmtChild(id, _ -> {}, (blockStart, blockCount) -> validateDeferredBlock(body,
						blockStart, blockCount, loopDepth));
				case SWhile | SDoWhile | SForIn:
					body.forEachStmtChild(id, _ -> {}, (blockStart, blockCount) -> validateDeferredBlock(body,
						blockStart, blockCount, loopDepth + 1));
				case SDefer:
					validateDeferredBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), 0);
				default:
			}
		}
	}

	function validateDeferredExpression(body:AstBody, id:AstExprId, loopDepth:Int):Void {
		switch body.exprKindAt(id) {
			// A lambda has its own return and loop targets; its body is checked when it is typed.
			case KLambda:
				return;
			case KBlockExpression:
				validateDeferredBlock(body, body.exprArg0At(id), body.exprArg1At(id), loopDepth);
				validateDeferredExpression(body, body.exprAuxAt(id), loopDepth);
				return;
			case KBreakExpression | KContinueExpression if (loopDepth == 0):
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot leave a deferred statement with break or continue",
					body.exprSpanAt(id));
			// A comprehension's body is a loop's: its own jumps stay inside it.
			case KArrayComprehension | KMapComprehension:
				var first = true;
				body.forEachExprChild(id, inner -> {
					validateDeferredExpression(body, inner, first ? loopDepth : loopDepth + 1);
					first = false;
				}, (_, _) -> {});
				return;
			default:
		}
		body.forEachExprChild(id, child -> validateDeferredExpression(body, child, loopDepth), (_, _) -> {});
	}

	/**
	 * Types statements the typer built as syntax (a rewrite of a switch, a scoped binding's cleanup) onto
	 * `activeBuilder.stmtStack`, as a block of their own encoding.
	 */
	public function typeBuiltStatements(statements:Array<AstStatement>, scope:Scope, result:Null<CompilerType>):Void {
		var body = AstBody.encode(statements, syntaxBuilder);
		typeColumnarBlock(body, body.rootStart, body.rootCount, scope, result);
	}

	/** Types the statement the typer built as syntax `statement` (a loop's rewrite) as one statement, of its own encoding. */
	public function typeBuiltStatement(statement:AstStatement, scope:Scope,
			result:Null<CompilerType>):compiler.types.TypedBody.TypedStmtId {
		var body = AstBody.encode([statement], syntaxBuilder), b = activeBuilder, before = b.stmtStack.length;
		typeColumnarStatement(body, body.rootStmtId(0), scope, result);
		if (b.stmtStack.length != before + 1)
			throw new InternalError("A built statement was not typed as one statement", statementSpan(statement));
		var typed = b.stmtStack[before];
		b.truncateStmts(before);
		return typed;
	}

	/**
	 * Types the block of `body` at `[start, start + count)` onto `activeBuilder.stmtStack`, after the root statements of
	 * `prologue` (`DefaultArguments.prologue`) when given, as one block. It goes on past a statement that fails, as Haxe reports
	 * every error of a body: the failed statement's typing is undone (`TypingSession.rewind`), a local it declares is declared
	 * with its declared type, or Dynamic, so the statements after it see it as Haxe does, and the block fails at its end with
	 * every error, in source order. A failure no statement can be skipped past (a declaration cycle, a statement that leaves
	 * the scope incomplete) stops the block at once, with the errors before it.
	 */
	public function typeColumnarBlock(body:AstBody, start:Int, count:Int, scope:Scope, result:Null<CompilerType>,
			?prologue:AstBody):Void {
		var prologueCount = prologue == null ? 0 : prologue.rootCount;
		if (count + prologueCount == 0)
			return;
		var b = activeBuilder,
			baseMark = b.markStmts(),
			failed:Null<Array<Diagnostic>> = null,
			// Typing a statement leaves the session as it found it: a failed one is rewound to it.
			mark = session.checkpoint(),
			// Past a `try` whose every branch returns: the rest of the block is unreachable, warned once and typed, as Haxe types it.
			pastReturningTry = false,
			exhaustive = exhaustiveSwitchFn;
		for (index in 0...prologueCount + count) {
			var block = body, position = start + index - prologueCount;
			if (prologue != null && index < prologueCount) {
				block = prologue;
				position = prologue.rootStart + index;
			}
			var stmtId:AstStmtId = block.poolAt(position);
			var typedBefore = b.stmtStack.length;
			var typedCount = typedBefore - baseMark;
			if (!pastReturningTry && typedCount > 0
				&& ControlFlow.alwaysReturnsBuilderStack(b, baseMark, typedCount, exhaustive)) {
				if (isNoReturnPlaceholderColumnar(b, baseMark, typedCount, block, stmtId))
					continue;
				if (ControlFlow.alwaysReturnsOutsideTryBuilderStack(b, baseMark, typedCount, exhaustive)) {
					var unreachable = new Diagnostic(DiagnosticCode.UNREACHABLE_STATEMENT, "Unreachable statement",
						block.stmtSpanAt(stmtId));
					throw failed == null ? new CompileError(unreachable) : new CompileError(failed[0],
						failed.slice(1).concat([unreachable]));
				}
				pastReturningTry = true;
				session.warn(new Diagnostic(DiagnosticCode.UNREACHABLE_AFTER_TRY,
					"Unreachable statement: every branch of the try before it returns or throws",
					block.stmtSpanAt(stmtId), Warning));
			}
			try
				typeColumnarStatement(block, stmtId, scope, result)
			catch (error:CompileError) {
				var cycle = (error is DeclarationTypeTable.DeclarationCycle);
				// Typed for the editor, the block goes on past any statement: nothing is generated from what it left out.
				if (cycle || (!session.currentContext.keepsPartial && !continuesAfterFailure(block, stmtId)))
					throw failed == null || cycle ? error : new CompileError(failed[0],
						failed.slice(1).concat(error.diagnostics));
				session.rewind(mark);
				b.truncateStmts(typedBefore);
				if (session.currentContext.keepsPartial)
					salvageFailedStatement(block, stmtId, scope, result);
				declareFailedLocal(block, stmtId, scope);
				if (failed == null)
					failed = [];
				for (diagnostic in error.diagnostics)
					failed.push(diagnostic);
			}
		}
		// Typed for the editor, the block is the statements that typed.
		if (failed != null && !session.currentContext.keepsPartial)
			throw new CompileError(failed[0], failed.slice(1));
	}

	static function isNoReturnPlaceholderColumnar(b:compiler.types.TypedBody.TypedBodyBuilder, baseMark:Int, count:Int,
			body:AstBody, stmtId:AstStmtId):Bool {
		if (count <= 0)
			return false;
		var lastId = b.stmtStack[baseMark + count - 1];
		var previousIsNoReturn = switch b.stmtKindAt(lastId) {
			case SExpression: b.exprTypeAt(b.stmtArg0At(lastId)).match(TNever);
			default: false;
		};
		return previousIsNoReturn && switch body.stmtKindAt(stmtId) {
			case SReturn: body.exprKindAt(body.stmtArg0At(stmtId)) == KNullLiteral;
			case SReturnVoid: true;
			default: false;
		};
	}

	function typeColumnarStatement(body:AstBody, stmtId:AstStmtId, scope:Scope, result:Null<CompilerType>):Void {
		var kind = body.stmtKindAt(stmtId);
		if (kind != STemporaryAssignment && kind != SDeclaredAssignment) {
			if (statementTyper.typeColumnarSimpleStatement(body, stmtId, scope, result))
				return;
		}
		switch kind {
			case SAnnotatedStatement:
				var meta = AstBody.decodeScopeMetadata(body.stmtArg0At(stmtId));
				var innerId:AstStmtId = body.stmtArg1At(stmtId);
				if (meta == NullableOnly && body.stmtKindAt(innerId) == SIf) {
					var condId:AstExprId = body.stmtArg0At(innerId);
					if (body.exprKindAt(condId) == KEqual && body.exprKindAt(body.exprArg1At(condId)) == KNullLiteral
						&& !StructurePatterns.keepsNullBranch(activeBuilder.exprTypeAt(typeColumnarExpressionId(body,
						body.exprArg0At(condId), scope)))) {
						var arg2 = body.stmtArg2At(innerId);
						if (arg2 < 0) {
							var metaIdx = body.stmtArg1At(innerId);
							typeColumnarBlock(body, body.poolAt(metaIdx + 2), body.poolAt(metaIdx + 3), scope, result);
						}
						return;
					}
				}
				if (meta == Borrowed) {
					// Other metadata may stand between the marker and the declaration.
					var declarationId = innerId;
					while (body.stmtKindAt(declarationId) == SAnnotatedStatement)
						declarationId = body.stmtArg1At(declarationId);
					session.currentContext.recordBorrowedLocal(body.stmtSpanAt(declarationId).start);
				}
				session.currentContext.scopeMetadata(meta, 1);
				try {
					typeColumnarStatement(body, innerId, scope, result);
				} catch (error:Exception) {
					session.currentContext.scopeMetadata(meta, -1);
					throw error;
				}
				session.currentContext.scopeMetadata(meta, -1);
			case SIncrement:
				activeBuilder.pushStmt(statementTyper.typeIncrement(body.strings[body.stmtArg0At(stmtId)],
					body.stmtArg1At(stmtId), body.stmtSpanAt(stmtId), body.decodeReference(body.stmtArg2At(stmtId)),
					scope));
			case SAssignment:
				activeBuilder.pushStmt(statementTyper.typeColumnarAssignment(body, stmtId, scope));
			case SFieldAssignment:
				activeBuilder.pushStmt(statementTyper.typeColumnarFieldAssignment(body, stmtId, scope));
			case SIndexAssignment:
				activeBuilder.pushStmt(statementTyper.typeColumnarIndexAssignment(body, stmtId, scope));
			case STemporaryAssignment | SDeclaredAssignment:
				activeBuilder.pushStmt(statementTyper.typeGeneratedAssignment(body, stmtId, scope));
			case SIf:
				activeBuilder.pushStmt(statementTyper.typeColumnarIf(body, stmtId, scope, result));
			case SWhile:
				activeBuilder.pushStmt(statementTyper.typeColumnarWhile(body, stmtId, scope, result));
			case SDoWhile:
				activeBuilder.pushStmt(statementTyper.typeColumnarDoWhile(body, stmtId, scope, result));
			case SForIn:
				activeBuilder.pushStmt(statementTyper.typeColumnarForIn(body, stmtId, scope, result));
			case STry:
				activeBuilder.pushStmt(statementTyper.typeColumnarTry(body, stmtId, scope, result));
			case SSwitch:
				if (!StatementTyper.hasSpecialPatterns(body, stmtId)
					|| !typeRewrittenSwitch(body.decodeStatement(stmtId), scope, result))
					activeBuilder.pushStmt(statementTyper.typeColumnarSwitch(body, stmtId, scope, result));
			case SScopedDeclaration:
				typeColumnarScopedDeclaration(body, stmtId, scope, result);
			case SDefer:
				var b = activeBuilder, start = body.stmtArg0At(stmtId), count = body.stmtArg1At(stmtId);
				validateDeferredBlock(body, start, count, 0);
				var mark = b.markStmts();
				typeColumnarBlock(body, start, count, Scope.open(scope), result);
				var typedCount = b.stmtStack.length - mark;
				var typedStart = b.commitStmts(mark);
				b.pushStmt(b.emitDefer(typedStart, typedCount, body.stmtSpanAt(stmtId), false));
			default:
				throw new InternalError('Statement kind ${(kind : Int)} was not typed', body.stmtSpanAt(stmtId));
		}
	}

	/**
	 * Types a switch whose cases have extractor or structure patterns as the switches it is rewritten to: extractor cases
	 * match as nested switches (`ExtractorPatterns`), structure patterns as the tuple switch of the fields they name
	 * (`StructurePatterns`). False when it has neither, for `StatementTyper.typeColumnarSwitch` to type.
	 */
	function typeRewrittenSwitch(statement:AstStatement, scope:Scope, result:Null<CompilerType>):Bool {
		switch statement {
			case Switch(expression, cases, defaultBranch, hasDefault, span)
				if (ExtractorPatterns.present(compiler.syntax.SwitchCases.patterns(cases))):
				for (capture in ExtractorPatterns.captures(compiler.syntax.SwitchCases.patterns(cases)))
					rejectMatchPatternVariable(capture);
				typeBuiltStatements(ExtractorPatterns.rewriteStatement(expression,
					compiler.syntax.SwitchCases.perPattern(cases), defaultBranch, hasDefault, span,
					context.temporaries),
					scope, result);
				return true;
			case Switch(expression, cases, defaultBranch, hasDefault, span)
				if (StructurePatterns.present(compiler.syntax.SwitchCases.patterns(cases))):
				var rewrite = StructurePatterns.rewriteStatement(expression,
					compiler.syntax.SwitchCases.perPattern(cases),
					defaultBranch, hasDefault, span, context.temporaries);
				enterStructureSwitch(span, rewrite.columns);
				try
					typeBuiltStatements(rewrite.rewritten, scope, result)
				catch (error:Exception) {
					leaveStructureSwitch();
					throw error;
				}
				leaveStructureSwitch();
				return true;
			default:
				return false;
		}
	}

	/**
	 * A scoped binding (`scope var name = value`): declared as a local, which must conform to Disposable, and disposed of when
	 * its block exits.
	 */
	function typeColumnarScopedDeclaration(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):Void {
		var b = activeBuilder,
			name = body.strings[body.stmtArg0At(id)],
			span = body.stmtSpanAt(id),
			arg2 = body.stmtArg2At(id),
			declared:Null<AstType> = null,
			nameSpan:SourceSpan;
		if (arg2 >= 0)
			nameSpan = body.extraSpanAt(arg2);
		else {
			declared = body.typeAt(body.poolAt(~arg2));
			nameSpan = body.extraSpanAt(body.poolAt(~arg2 + 1));
		}
		statementTyper.typeLocalDeclaration(name, declared, body, body.stmtArg1At(id), span, nameSpan.start, scope);
		var bound = scope.bindingOf(nameSpan.start);
		if (bound == null)
			throw new InternalError("Scoped binding was not declared");
		var boundType = scope.declaredTypeOf(bound);
		// A no-return initializer never registers cleanup and has no value to dispatch on.
		if (boundType.match(TNever))
			return;
		var element = switch boundType {
			case TNullable(inner): inner;
			default: boundType;
		};
		var contract = lowerType(NamedType(StdlibNames.DISPOSABLE), span);
		if (!satisfiesDisposable(element, contract))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Scoped binding "$name" requires Disposable conformance', span);
		bound.scoped = true;
		context.ensureScopedBindings().set(bound.local, name);
		// The cleanup reads the binding this statement declares, by its declaration.
		var call = Expression(MethodCall(DeclaredVariable(name, nameSpan.start, span), "dispose", [], span), span);
		var cleanup:Array<AstStatement> = switch boundType {
			case TNullable(_): [If(NotEqual(DeclaredVariable(name, nameSpan.start, span), NullLiteral(span), span),
				[call], [], span)];
			default: [call];
		};
		var mark = b.markStmts();
		typeBuiltStatements(cleanup, Scope.open(scope), result);
		var count = b.stmtStack.length - mark;
		var start = b.commitStmts(mark);
		b.pushStmt(b.emitDefer(start, count, span, true));
	}

	/**
	 * Whether the statements after the statement `id` of `body` can be typed when it failed: it declares nothing in its block,
	 * or only a local `declareFailedLocal` declares in its place. A scoped binding, whose cleanup the block registers, stops it.
	 */
	static function continuesAfterFailure(body:AstBody, id:AstStmtId):Bool {
		while (body.stmtKindAt(id) == SAnnotatedStatement)
			id = body.stmtArg1At(id);
		return body.stmtKindAt(id) != SScopedDeclaration;
	}

	/**
	 * Types what of the failed statement `id` of `body` types on its own, for the editor (`TypingContext.keepsPartial`): each of
	 * its expressions, else the parts of one, and each block it holds, so a receiver, a lambda or a local written in it is
	 * indexed although the statement is not typed.
	 */
	function salvageFailedStatement(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):Void {
		// A statement of what reading a callee wrote: salvaging it could read that callee again, without end.
		if (readingCallee)
			return;
		while (body.stmtKindAt(id) == SAnnotatedStatement)
			id = body.stmtArg1At(id);
		var span = body.stmtSpanAt(id), inner = scope;
		// The loop's variables are read in its body although what it iterates did not type.
		if (body.stmtKindAt(id) == SForIn) {
			var meta = body.stmtArg1At(id), valueName = body.poolAt(meta + 1);
			inner = Scope.open(scope);
			salvageLoopVariable(body.strings[body.poolAt(meta)], body.extraSpanAt(body.poolAt(meta + 2)), span, inner);
			if (valueName >= 0)
				salvageLoopVariable(body.strings[valueName], body.extraSpanAt(body.poolAt(meta + 3)), span, inner);
		}
		body.forEachStmtChild(id, expression -> salvageExpression(body, expression, span, inner, result),
			(start, count) -> salvageBlock(body, start, count, span, inner, result));
	}

	function salvageLoopVariable(name:String, declaredAt:SourceSpan, span:SourceSpan, scope:Scope):Void {
		var binding = scope.define(name, TDynamic, declaredAt);
		bindCell(binding, TDynamic);
		activeBuilder.pushStmt(activeBuilder.emitDeclare(binding.local, TDynamic, span));
	}

	/** Keeps the expression `id` as a statement of its own when it types, else what of its parts does (`salvageFailedStatement`). */
	function salvageExpression(body:AstBody, id:compiler.syntax.AstBody.AstExprId, statement:SourceSpan, scope:Scope,
			result:Null<CompilerType>):Void {
		switch body.exprKindAt(id) {
			// Nothing to index, or nothing that is an expression by itself.
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KBoolLiteral | KNullLiteral
				| KEmptyExpression | KErrorExpression | KBreakExpression | KContinueExpression | KDefaultArgument:
				return;
			case KNamedArgument | KSpread | KCapture | KExtractor | KAssignmentValue:
			default:
				var b = activeBuilder,
					mark = session.checkpoint(),
					typedBefore = b.stmtStack.length;
				try {
					var value = typeColumnarExpressionId(body, id, scope, null);
					b.pushStmt(b.emitExpressionStmtId(value, body.exprSpanAt(id)));
					return;
				} catch (_:CompileError) {
					session.rewind(mark);
					b.truncateStmts(typedBefore);
				}
		}
		// A call that does not type yet still names what it calls, for its signature help, hover and definition.
		switch body.exprKindAt(id) {
			case KCall | KMethodCall:
				var callee = salvagedCallee(body, id, scope);
				if (callee != null)
					activeBuilder.pushStmt(callee);
			default:
		}
		body.forEachExprChild(id, child -> salvageExpression(body, child, statement, scope, result),
			(start, count) -> salvageBlock(body, start, count, statement, scope, result));
	}

	/** Types a block of a failed statement in a scope of its own, which the index keeps its locals in. */
	function salvageBlock(body:AstBody, start:Int, count:Int, statement:SourceSpan, scope:Scope,
			result:Null<CompilerType>):Void {
		var b = activeBuilder, mark = b.markStmts(), checkpoint = session.checkpoint();
		try
			typeColumnarBlock(body, start, count, Scope.open(scope), result)
		catch (_:CompileError) {
			session.rewind(checkpoint);
		}
		var typedCount = b.stmtStack.length - mark,
			typedStart = b.commitStmts(mark);
		b.pushStmt(b.emitIfId(b.emitBoolLiteral(true, TBool, statement), typedStart, typedCount, 0, 0, statement));
	}

	/**
	 * The type a failed declaration's initializer `id` gives its local whatever its arguments are, for the editor: what a call
	 * returns or a construction makes. Null when that takes typing what failed.
	 */
	function salvagedInitializerType(body:AstBody, id:compiler.syntax.AstBody.AstExprId,
			scope:Scope):Null<CompilerType> {
		var expression = compiler.syntax.AstPredicates.unannotatedExpression(body.decodeExpression(id));
		var known = try knownExpressionType(expression) catch (_:CompileError) null;
		if (known != null)
			return known;
		var builtin = salvagedBuiltinResult(expression, scope);
		if (builtin != null)
			return builtin;
		var callee = salvagedCallee(body, id, scope);
		if (callee == null)
			return null;
		return switch activeBuilder.exprTypeAt(activeBuilder.stmtArg0At(callee)) {
			case TFunction(_, returned, _): returned;
			default: null;
		};
	}

	/**
	 * The callee of the call `id` read as a value, which has the function type saying what the call returns, as a statement
	 * the caller may keep; null when `id` is no call or its callee does not type by itself.
	 */
	function salvagedCallee(body:AstBody, id:compiler.syntax.AstBody.AstExprId,
			scope:Scope):Null<compiler.types.TypedBody.TypedStmtId> {
		switch compiler.syntax.AstPredicates.unannotatedExpression(body.decodeExpression(id)) {
			case MethodCall(object, name, _, span):
				return builtinMethodReceiver(object, name, span,
					scope) != null ? null : salvagedValue(Member(object, name, span), span, scope);
			case Call(name, _, span):
				var split = name.splitOnceLast(".");
				return split != null
					&& builtinMethodReceiver(Variable(split.before, span), split.after, span,
					scope) != null ? null : salvagedValue(Variable(name, span), span, scope);
			default:
				return null;
		}
	}

	/**
	 * The type of `object` when `name` is a built-in type's method of it, and null otherwise. Read as a value, such a method is a
	 * lambda the typer writes, whose own failure would be salvaged by reading it again, without end.
	 */
	function builtinMethodReceiver(object:AstExpression, name:String, span:SourceSpan,
			scope:Scope):Null<CompilerType> {
		var receiver = salvagedValue(object, span, scope);
		// A receiver that is such a failed call itself (`items.filter(bad).map(f)`) has its method's result.
		var read = receiver == null ? salvagedBuiltinResult(object,
			scope) : activeBuilder.exprTypeAt(activeBuilder.stmtArg0At(receiver));
		if (read == null)
			return null;
		var type = switch read {
			case TNullable(element): element;
			case other: other;
		};
		return compiler.types.typing.calls.FunctionValueCalls.builtinMethodModule(type, name) == null ? null : type;
	}

	/**
	 * What the call `expression` of a built-in type's method returns, from the method's declaration and the receiver alone, as
	 * the arguments failed: a type parameter only they give is Dynamic (`items.map(...)` is an `Array<Dynamic>`). Null for any
	 * other expression.
	 */
	function salvagedBuiltinResult(expression:AstExpression, scope:Scope):Null<CompilerType> {
		var object:AstExpression, name:String, span:SourceSpan;
		switch expression {
			case MethodCall(receiver, method, _, at):
				object = receiver;
				name = method;
				span = at;
			case Call(path, _, at):
				var split = path.splitOnceLast(".");
				if (split == null)
					return null;
				object = Variable(split.before, at);
				name = split.after;
				span = at;
			default:
				return null;
		}
		var receiver = builtinMethodReceiver(object, name, span, scope);
		if (receiver == null)
			return null;
		var module = compiler.types.typing.calls.FunctionValueCalls.builtinMethodModule(receiver, name),
			method = session.signatureOf(module + "." + name);
		if (method == null || method.arguments.length == 0)
			return null;
		var parameters = functionTypeParameters(method);
		if (parameters.length == 0)
			return functionResultType(method, method.span);
		var substitutions:Map<String, CompilerType> = [];
		genericInstantiation.inferArgumentTypeParameters(method, 0, method.arguments[0], receiver, parameters,
			substitutions, span);
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				substitutions.set(parameter, TDynamic);
		return session.declarations.types.resultType(method, substitutions);
	}

	/** `value` typed by itself as a statement, not yet of any block, or null when it does not type so. */
	function salvagedValue(value:AstExpression, span:SourceSpan,
			scope:Scope):Null<compiler.types.TypedBody.TypedStmtId> {
		var mark = session.checkpoint(), b = activeBuilder, typedBefore = b.stmtStack.length, outer = readingCallee;
		readingCallee = true;
		try {
			var typed = typeBuiltStatement(Expression(value, span), scope, null);
			readingCallee = outer;
			return typed;
		} catch (error:Exception) {
			readingCallee = outer;
			if (!(error is CompileError))
				throw error;
			session.rewind(mark);
			b.truncateStmts(typedBefore);
			return null;
		}
	}

	/**
	 * Declares the local the failed statement `id` of `body` declares, unless its typing got as far as declaring it: with its
	 * declared type, or Dynamic when it has none or that type is itself the error, so the statements after it report no error
	 * of their own about it.
	 */
	function declareFailedLocal(body:AstBody, id:AstStmtId, scope:Scope):Void {
		while (body.stmtKindAt(id) == SAnnotatedStatement)
			id = body.stmtArg1At(id);
		var name:String,
			declared:Null<AstType> = null,
			span = body.stmtSpanAt(id),
			declaredAt:SourceSpan,
			temporary:Null<compiler.syntax.Ast.TemporaryLocal> = null,
			initialized = true;
		switch body.stmtKindAt(id) {
			case SVarDeclaration:
				name = body.strings[body.stmtArg0At(id)];
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0)
					declaredAt = body.extraSpanAt(arg2);
				else {
					declared = body.typeAt(body.poolAt(~arg2));
					declaredAt = body.extraSpanAt(body.poolAt(~arg2 + 1));
				}
			case STemporaryDeclaration:
				var local = body.decodeTemporaryAt(body.stmtArg0At(id)), typeId = body.stmtArg2At(id);
				name = local.name;
				declared = typeId < 0 ? null : body.typeAt(typeId);
				declaredAt = span;
				temporary = local;
			case SUninitializedDeclaration:
				name = body.strings[body.stmtArg0At(id)];
				declared = body.typeAt(body.stmtArg1At(id));
				declaredAt = body.extraSpanAt(body.stmtArg2At(id));
				initialized = false;
			default:
				return;
		}
		var declaredBinding = scope.bindingOf(temporary != null ? temporary.declaration : declaredAt.start);
		if (declaredBinding != null) {
			if (context.keepsPartial)
				activeBuilder.pushStmt(activeBuilder.emitDeclare(declaredBinding.local, scope.typeOf(declaredBinding),
					span));
			return;
		}
		var type:CompilerType = TDynamic;
		if (declared != null && !declared.match(InferredType))
			try
				type = session.declarations.resolve(declared, span, context.typeSubstitutions)
			catch (_:CompileError) {}
			else if (context.keepsPartial && body.stmtKindAt(id) == SVarDeclaration)
				type = salvagedInitializerType(body, body.stmtArg1At(id), scope) ?? type;
		var binding = scope.define(name, type, declaredAt, initialized, null, false, null, temporary);
		bindCell(binding, type);
		// Typed for the editor, the local is declared where the statement was, for the index to see.
		if (context.keepsPartial)
			activeBuilder.pushStmt(activeBuilder.emitDeclare(binding.local, type, span));
	}

	function knownExpressionType(expression:AstExpression, ?bindings:Map<String, CompilerType>):Null<CompilerType>
		return switch compiler.syntax.AstPredicates.unannotatedExpression(expression) {
			case Variable(name, _) if (bindings != null): bindings.get(name);
			case Call(name, _, _): knownCallType(name);
			case StringLiteral(_, _): TString;
			case IntegerLiteral(_, _), HexBitsLiteral(_, _): TInt;
			case Int64Literal(_, _): TInt64;
			case FloatLiteral(_, _): TFloat;
			case BoolLiteral(_, _): TBool;
			case ArrayLiteral(values, _) if (values.length > 0): var element = knownExpressionType(values[0], bindings),
				homogeneous = element != null;
				for (index in 1...values.length) {
					var candidate = knownExpressionType(values[index], bindings);
					if (candidate == null || element == null)
						homogeneous = false;
					else if (!sameType(candidate, element))
						homogeneous = false;
				}
				homogeneous && element != null ? CompilerTypes.array(element) : null;
			case Range(_, _, _): TRange;
			case New(typeName, _, span):
				if (session.declarations.abstracts.exists(typeName)) session.declarations.resolve(NamedType(typeName),
					span);
				else session.hasClass(typeName) ? CompilerTypes.bareInstance(NominalKind.Class,
					DeclarationId.of(typeName)) : null;
			default: null;
		};

	function knownColumnarExpressionType(body:AstBody, id:AstExprId):Null<CompilerType> {
		var cur = id;
		while (body.exprKindAt(cur) == KAnnotatedExpression)
			cur = body.exprArg1At(cur);
		return switch body.exprKindAt(cur) {
			case KCall: knownCallType(body.strings[body.exprArg0At(cur)]);
			case KStringLiteral: TString;
			case KIntegerLiteral | KHexBitsLiteral: TInt;
			case KInt64Literal: TInt64;
			case KFloatLiteral: TFloat;
			case KBoolLiteral: TBool;
			case KArrayLiteral:
				var count = body.exprArg1At(cur);
				if (count <= 0)
					null;
				else {
					var start = body.exprArg0At(cur);
					var element = knownColumnarExpressionType(body, body.poolAt(start));
					var homogeneous = element != null;
					for (index in 1...count) {
						var candidate = knownColumnarExpressionType(body, body.poolAt(start + index));
						if (candidate == null || element == null)
							homogeneous = false;
						else if (!sameType(candidate, element))
							homogeneous = false;
					}
					homogeneous && element != null ? CompilerTypes.array(element) : null;
				}
			case KRange: TRange;
			case KNew:
				var typeName = body.strings[body.exprArg0At(cur)];
				if (session.declarations.abstracts.exists(typeName))
					session.declarations.resolve(NamedType(typeName), body.exprSpanAt(cur));
				else
					session.hasClass(typeName) ? CompilerTypes.bareInstance(NominalKind.Class,
						DeclarationId.of(typeName)) : null;
			default: null;
		};
	}

	public function contextualColumnarExpressionType(body:AstBody, id:AstExprId, scope:Scope):Null<CompilerType> {
		var known = knownColumnarExpressionType(body, id);
		if (known != null)
			return known;
		var cur = id;
		while (body.exprKindAt(cur) == KAnnotatedExpression)
			cur = body.exprArg1At(cur);
		return switch body.exprKindAt(cur) {
			case KVariable:
				var name = body.strings[body.exprArg0At(cur)];
				if (name.contains(".")) {
					var trial = typeColumnarExpressionId(body, id, Scope.open(scope));
					activeBuilder.exprTypeAt(trial);
				} else {
					var local = referenceBinding(name, body.exprSpanAt(cur), name, scope);
					local == null ? null : scope.typeOf(local);
				}
			case KMember:
				var trial = typeColumnarExpressionId(body, id, Scope.open(scope));
				activeBuilder.exprTypeAt(trial);
			case KCast:
				var typeId = body.exprArg1At(cur);
				typeId < 0 ? null : lowerType(body.typeAt(typeId), body.exprSpanAt(cur));
			case KCheckType:
				lowerType(body.typeAt(body.exprArg1At(cur)), body.exprSpanAt(cur));
			default: null;
		};
	}

	function knownCallType(name:String):Null<CompilerType> {
		var signatureName = resolvedCallName(name);
		if (!session.hasSignature(signatureName))
			return null;
		var signature = session.signatures.required(signatureName);
		return isGeneric(signature) ? null : functionResultType(signature, signature.span);
	}

	function resolvedCallName(name:String):String {
		var method = lexicalMethod(name);
		return method == null ? name : method.owner + "." + name;
	}

	/**
	 * `sourceName`, the name a bare reference was written with before module or import expansion, when it names a member
	 * of the lexical owner, inherited ones included: a canonical module name is only the fallback, so the member wins.
	 */
	function writtenMemberName(sourceName:Null<String>, scope:Scope):Null<String> {
		var owner = context.lexicalOwner;
		if (sourceName == null || sourceName.contains(".") || owner == null)
			return null;
		var thisType = scope.receiverType();
		return (findStaticFieldNullable(owner, sourceName) != null
			|| (thisType != null && findFieldType(thisType, sourceName) != null)
			|| lexicalMethod(sourceName) != null) ? sourceName : null;
	}

	public function lexicalMethod(name:String):Null<SemanticMethodInfo> {
		var owner = context.lexicalOwner;
		if (name.contains(".") || owner == null)
			return null;
		return findMethod(owner, name);
	}

	public function switchTuplePattern(value:AstExpression, elementTypes:Array<CompilerType>, caseSpan:SourceSpan,
			scope:Scope):SwitchCasePattern
		return BodySwitchPatterns.switchTuplePattern(this, value, elementTypes, caseSpan, scope);

	public function switchArrayPatternKeyId(b:TypedBodyBuilder, pattern:SwitchArrayPatternId):Null<String>
		return BodySwitchPatterns.switchArrayPatternKeyId(this, b, pattern);

	public function switchCasePattern(value:AstExpression, expected:CompilerType,
			scope:Scope):SwitchCasePattern
		return BodySwitchPatterns.switchCasePattern(this, value, expected, scope);

	public function enterStructureSwitch(span:SourceSpan, columns:Array<String>):Void
		BodySwitchPatterns.enterStructureSwitch(this, span, columns);

	public function leaveStructureSwitch():Void
		BodySwitchPatterns.leaveStructureSwitch(this);

	public function structureSwitchColumns(span:SourceSpan):Null<Array<String>>
		return BodySwitchPatterns.structureSwitchColumns(this, span);

	public function rejectMatchPatternVariable(span:SourceSpan):Void
		BodySwitchPatterns.rejectMatchPatternVariable(this, span);

	/** While a case's pattern is typed, the names it binds, in order (`SwitchCaseTyper`). */
	public var patternNames:Null<Array<{
		name:String,
		type:CompilerType,
		span:SourceSpan,
		binding:compiler.types.analysis.Scope.LocalBinding
	}>> = null;

	public function isAssignableTo(actual:CompilerType, expected:CompilerType):Bool
		return isAssignable(actual, expected);

	public function typePatternValueId(value:AstExpression, scope:Scope, expected:CompilerType):TypedExprId
		return BodySwitchPatterns.typePatternValueId(this, value, scope, expected);

	public function requireCaseConstantId(b:TypedBodyBuilder, id:TypedExprId):TypedExprId
		return BodySwitchPatterns.requireCaseConstantId(this, b, id);

	public function switchCaseKeyId(b:TypedBodyBuilder, id:TypedExprId,
			predicates:Array<SwitchPredicateId>):Null<String>
		return BodySwitchPatterns.switchCaseKeyId(this, b, id, predicates);

	public static function enumLiteralId(b:TypedBodyBuilder, id:TypedExprId):Null<{name:String, index:Int}>
		return BodySwitchPatterns.enumLiteralId(b, id);

	/**
	 * `expression`, syntax the typer built or a copy decoded from a body, encoded as a body of its own and typed through the
	 * one expression dispatcher (`ExpressionTyper.typeColumnarExpressionId`).
	 */
	public function typeExpressionId(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId
		return typeWrittenId(compiler.syntax.AstExprRef.ofSyntax(expression, syntaxBuilder), scope, expectedType,
			inferDynamicLambdaResult);

	/** `value`, an expression as written, typed from its columns. */
	public function typeWrittenId(value:compiler.syntax.AstExprRef, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId
		return expressionTyper.typeColumnarExpressionId(value.body, value.id, scope, expectedType,
			inferDynamicLambdaResult);

	/** Expression `index` of `expressions` (`AstExprList`), typed from its columns. */
	public function typeArgumentId(expressions:compiler.syntax.AstExprList, index:Int, scope:Scope,
			?expectedType:CompilerType, inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId
		return expressionTyper.typeColumnarExpressionId(expressions.body, expressions.id(index), scope, expectedType,
			inferDynamicLambdaResult);

	public function typeColumnarExpressionId(body:AstBody, id:AstExprId, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId
		return expressionTyper.typeColumnarExpressionId(body, id, scope, expectedType, inferDynamicLambdaResult);

	/** Dotted assignment syntax carries the statement span; each receiver still needs its own source range. */
	@:allow(compiler.types.typing.calls.CallResolver)
	@:allow(compiler.types.typing.StatementTyper)
	static function referencePrefixSpan(name:String, span:SourceSpan):SourceSpan {
		var size = span.file.utf8LengthAt(span.start, name);
		if (size < 0 || span.start + size > span.end)
			return span;
		return span.start + size == span.end ? span : new SourceSpan(span.file, span.start, span.start + size);
	}

	public function referenceBinding(referenceName:String, referenceSpan:SourceSpan, name:String,
			scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>
		return BodyMemberTyper.referenceBinding(this, referenceName, referenceSpan, name, scope);

	public function localAt(expression:AstExpression, scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>
		return BodyMemberTyper.localAt(this, expression, scope);

	public function typeBoundVariableId(binding:Null<compiler.types.analysis.Scope.LocalBinding>, name:String,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId
		return BodyMemberTyper.typeBoundVariableId(this, binding, name, span, scope, expectedType);

	public function typeColumnarVariableId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>, receiver:Bool = false):compiler.types.TypedBody.TypedExprId {
		var name = body.strings[body.exprArg0At(id)];
		var span = body.exprSpanAt(id);
		var reference = body.decodeReference(body.exprArg1At(id));
		var resultId = typeVariableExpressionId(name, span, reference, scope, expectedType, null, false, receiver);
		if (session.keepsCheckedBodies) {
			var effectiveName = reference != null && reference.written != null ? reference.written : name;
			SemanticSpans.recordVariableResult(activeBuilder, resultId, effectiveName,
				referencePrefixSpan(effectiveName, span), body.exprNameSpanAt(id), body.exprQualifierSpanAt(id));
		}
		return resultId;
	}

	public function typeVariableExpressionId(name:String, span:SourceSpan, reference:Null<AstReference>, scope:Scope,
			expectedType:Null<CompilerType>, ?bound:compiler.types.analysis.Scope.LocalBinding,
			rawGeneric:Bool = false, receiver:Bool = false):compiler.types.TypedBody.TypedExprId
		return BodyMemberTyper.typeVariableExpressionId(this, name, span, reference, scope, expectedType, bound,
			rawGeneric, receiver);

	public function typeColumnarReceiverId(body:AstBody, id:AstExprId,
			scope:Scope):compiler.types.TypedBody.TypedExprId
		return BodyMemberTyper.typeColumnarReceiverId(this, body, id, scope);

	/** `statements` without the local `name`: its declaration goes, and each assignment to it only evaluates the value. */
	static function discardResult(statements:Array<AstStatement>, name:String):Array<AstStatement> {
		var result:Array<AstStatement> = [];
		for (statement in statements)
			switch statement {
				case UninitializedDeclaration(declared, _, _, _) if (declared == name):
				case Assignment(assigned, value, span) if (assigned == name):
					result.push(Expression(value, span));
				case Try(tryBranch, catches, span):
					result.push(Try(discardResult(tryBranch, name), [for (caught in catches)
						{
							name: caught.name, type: caught.type, statements: discardResult(caught.statements, name),
							nameSpan: caught.nameSpan,
							span: caught.span
						}], span));
				case If(test, yes, no, span):
					result.push(If(test, discardResult(yes, name), discardResult(no, name), span));
				default:
					result.push(statement);
			}
		return result;
	}

	/** Whether the block of `body` at `[start, start + count)` declares the local `name` without a type (`var name;`). */
	static function declaresUntyped(body:AstBody, start:Int, count:Int, name:String):Bool {
		for (index in 0...count) {
			var id:AstStmtId = body.poolAt(start + index);
			if (body.stmtKindAt(id) == SUninitializedDeclaration && body.strings[body.stmtArg0At(id)] == name
				&& body.typeAt(body.stmtArg1At(id)).match(InferredType))
				return true;
		}
		return false;
	}

	public function typeColumnarBlockExpressionId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>, softExpected:Bool = false):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var hardExpected = softExpected ? null : expectedType;
		var stmtsStartSrc = body.exprArg0At(id), stmtsCountSrc = body.exprArg1At(id);
		var resultIdSrc:AstExprId = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		var resultName = body.exprKindAt(resultIdSrc) == KVariable ? body.strings[body.exprArg0At(resultIdSrc)] : null;
		// A lambda with a declared result type is bound through a typed local (`LambdaSyntax`): only its omitted parameter
		// types are filled from the surrounding function context, and the explicit result is kept, so an incompatible
		// annotation is still rejected.
		if (expectedType != null && resultName != null && stmtsCountSrc == 1
			&& resultName.startsWith(LambdaSyntax.TYPED_LAMBDA_PREFIX)) {
			var declaration:AstStmtId = body.poolAt(stmtsStartSrc), arg2 = body.stmtArg2At(declaration);
			if (body.stmtKindAt(declaration) == SVarDeclaration
				&& body.strings[body.stmtArg0At(declaration)] == resultName
				&& arg2 < 0)
				switch [body.typeAt(body.poolAt(~arg2)), expectedType] {
					case [FunctionType(parameters, resultType, flags), TFunction(expectedParameters, expectedResult, _)]
						if (parameters.length == expectedParameters.length):
						var resolved = [for (index in 0...parameters.length)
							switch parameters[index] {
								case InferredType:
									expectedParameters[index];
								case NullableType(InferredType):
									CompilerTypes.nullable(expectedParameters[index]);
								default:
									session.declarations.resolve(parameters[index], span, context.typeSubstitutions);
							}];
						var result = session.declarations.resolve(resultType, span, context.typeSubstitutions);
						var valueId = typeColumnarExpressionId(body, body.stmtArg1At(declaration), scope,
							CompilerTypes.fn(resolved, result, ArgumentFlags.canonical(flags)));
						// An unbound generic result uses Dynamic as an inference hint.
						return expectedResult.match(TDynamic) ? valueId : coerceId(valueId, expectedType,
							"annotated lambda", DiagnosticCode.TYPE_CONSTRAINT);
					default:
				}
		}
		// A block whose value is a local it declares without a type (a try expression's result) gives that local its expected
		// type; when the value is discarded, the local is not needed and what it would be assigned is only evaluated, so the
		// branches may differ in type, as Haxe allows for a try expression used as a statement.
		if (hardExpected != null && resultName != null
			&& declaresUntyped(body, stmtsStartSrc, stmtsCountSrc, resultName)) {
			if (hardExpected.match(TVoid)) {
				var mark = b.markStmts();
				typeBuiltStatements(discardResult(body.decodeBlock(stmtsStartSrc, stmtsCountSrc), resultName),
					Scope.open(scope), context.expectedReturnType);
				var count = b.stmtStack.length - mark;
				var start = b.commitStmts(mark);
				return b.emitBlockExpr(start, count, b.emitVoidLiteral(TVoid, span), TVoid, span);
			}
			var locals = context.ensureResultLocalTypes();
			if (!locals.exists(resultName))
				locals.set(resultName, hardExpected);
		}
		var blockScope = Scope.open(scope);
		var mark = b.markStmts();
		typeColumnarBlock(body, stmtsStartSrc, stmtsCountSrc, blockScope, context.expectedReturnType);
		var count = b.stmtStack.length - mark;
		var start = b.commitStmts(mark);
		if (ControlFlow.alwaysExitsBuilderPool(b, start, count, (type, cases) -> this.exhaustiveSwitch(type, cases))) {
			var unreachId = b.emitUnreachable(TNever, span);
			return b.emitBlockExpr(start, count, unreachId, TNever, span);
		}
		if (softExpected && expectedType != null)
			expressionTyper.softConditionalExpected = true;
		var resultId = typeColumnarExpressionId(body, resultIdSrc, blockScope, expectedType);
		return finishBlockExpressionId(start, count, resultId, blockScope, scope, span, hardExpected);
	}

	function finishBlockExpressionId(start:Int, count:Int, resultId:compiler.types.TypedBody.TypedExprId,
			blockScope:Scope, scope:Scope, span:SourceSpan,
			expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var resultType = b.exprTypeAt(resultId);
		if ((switch (expectedType) {
			case TVoid: true;
			default: false;
		}) && (switch (resultType) {
			case TVoid: false;
			default: true;
		}) && (switch (resultType) {
			case TNever: false;
			default: true;
		})) {
			var resultSpan = b.exprSpanAt(resultId);
			var newMark = b.markStmts();
			for (i in 0...count)
				b.pushStmt(b.poolAt(start + i));
			b.pushStmt(b.emitExpressionStmtId(resultId, resultSpan));
			count = b.stmtStack.length - newMark;
			start = b.commitStmts(newMark);
			resultId = b.emitVoidLiteral(TVoid, resultSpan);
			resultType = TVoid;
		}
		if (expectedType != null && (switch (expectedType) {
			case TNull: false;
			default: true;
		}) && (switch (expectedType) {
			case TVoid: false;
			default: true;
		}) && (switch (resultType) {
			case TNever: false;
			default: true;
		})) {
			resultId = coerceId(resultId, expectedType, "block expression", DiagnosticCode.TYPE_CONSTRAINT);
			resultType = b.exprTypeAt(resultId);
		}
		if ((switch (resultType) {
			case TNever: false;
			default: true;
		})) {
			scope.join([blockScope]);
		}
		return b.emitBlockExpr(start, count, resultId, resultType, span);
	}

	public function typeColumnarMemberId(body:AstBody, id:AstExprId, scope:Scope):compiler.types.TypedBody.TypedExprId
		return BodyMemberTyper.typeColumnarMemberId(this, body, id, scope);

	public function typedMemberWithFlowId(objId:TypedExprId, name:String, span:SourceSpan, scope:Scope):TypedExprId
		return BodyMemberTyper.typedMemberWithFlowId(this, objId, name, span, scope);

	public function typedMemberId(objId:TypedExprId, name:String, span:SourceSpan, scope:Scope):TypedExprId
		return BodyMemberTyper.typedMemberId(this, objId, name, span, scope);

	public function memberReceiverId(objectId:TypedExprId, name:String, span:SourceSpan, scope:Scope):TypedExprId
		return BodyMemberTyper.memberReceiverId(this, objectId, name, span, scope);

	public function writeReceiverId(objectId:TypedExprId, name:String, span:SourceSpan, scope:Scope):TypedExprId
		return BodyMemberTyper.writeReceiverId(this, objectId, name, span, scope);

	function resolveInlineConstant(owner:String, name:String,
			span:SourceSpan):Null<InlineConstantState.ResolvedInlineConstant>
		return BodyMemberTyper.resolveInlineConstant(this, owner, name, span);

	@:allow(compiler.types.typing.enums.EnumAbstractValues)
	function recordEnumAbstractValue(abstractName:String):Void
		BodyMemberTyper.recordEnumAbstractValue(this, abstractName);

	public function typeInlineInitializer(field:compiler.syntax.Ast.AstField, owner:String, expected:Null<CompilerType>,
			typeParameters:Array<String>):{
				initializer:TypedBody,
				value:Null<TypedExpression>
			} return BodyMemberTyper.typeInlineInitializer(this, field, owner, expected, typeParameters);

	public static function unwrapNullableId(b:TypedBodyBuilder, valueId:TypedExprId,
			relations:TypeRelations):TypedExprId
		return BodyMemberTyper.unwrapNullableId(b, valueId, relations);

	public function methodReceiverId(declaredId:TypedExprId):TypedExprId
		return BodyMemberTyper.methodReceiverId(this, declaredId);

	public function propertySetterCallId(objectId:TypedExprId, setter:String, valueId:TypedExprId,
			span:SourceSpan):TypedExprId
		return BodyMemberTyper.propertySetterCallId(this, objectId, setter, valueId, span);

	public function findStaticField(className:String, name:String, span:SourceSpan):{owner:String,
		type:CompilerType} return BodyMemberTyper.findStaticField(this, className, name, span);

	public function findStaticFieldNullable(className:String, name:String):Null<{owner:String, type:CompilerType}>
		return BodyMemberTyper.findStaticFieldNullable(this, className, name);

	public function rejectInlineFieldMutation(owner:String, name:String, span:SourceSpan):Void
		BodyMemberTyper.rejectInlineFieldMutation(this, owner, name, span);

	public function typeColumnarMethodCallId(body:AstBody, id:AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId
		return BodyCallTyper.typeColumnarMethodCallId(this, body, id, scope, expectedType);

	public function typeColumnarCallId(body:AstBody, id:AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId
		return BodyCallTyper.typeColumnarCallId(this, body, id, scope, expectedType);

	public function argumentTypesOf(fn:AstFunction,
			?substitutions:Map<String, CompilerType>):Array<CompilerType>
		return BodyCallTyper.argumentTypesOf(this, fn, substitutions);

	public function defaultValueType(value:AstExpression, owner:Null<String>):Null<CompilerType>
		return BodyCallTyper.defaultValueType(this, value, owner);

	public function typeDefaultExpressionId(argument:AstArgument, expected:CompilerType,
			declarationName:String):TypedExprId
		return BodyCallTyper.typeDefaultExpressionId(this, argument, expected, declarationName);

	public function posInfosExpression(span:SourceSpan):AstExpression
		return BodyCallTyper.posInfosExpression(this, span);

	function projectNominal(type:CompilerType, target:String):CompilerType {
		var projected = session.declarations.inheritance.project(type, target);
		return projected == null ? type : projected;
	}

	public static function inheritanceName(type:AstType):String
		return switch type {
			case NamedType(name), AppliedType(name, _): name;
			default: throw new InternalError("Inheritance requires a nominal type");
		};

	function satisfiesDisposable(actual:CompilerType, contract:CompilerType):Bool {
		return switch actual {
			case TDynamic, TNull: false;
			default: session.relations.satisfiesConstraint(actual, contract);
		};
	}

	function isFastIdentityType(type:CompilerType):Bool {
		return switch type {
			case TInt | TFloat | TBool | TString | TInt64 | TNativeScalar(_): true;
			case TInstance(NominalKind.Class, name, args):
				if (args.length > 0 && ((session.monomorphs.active() && compiler.types.Monomorphs.contains(type))
					|| TypeRepresentation.mentionsTypeParameter(type)))
					return false;
				var decl = session.classDecls.headerById(name.symbol);
				decl == null || decl.isStruct != true;
			case TInstance(NominalKind.Interface, _, args):
				args.length == 0 || !((session.monomorphs.active() && compiler.types.Monomorphs.contains(type))
					|| TypeRepresentation.mentionsTypeParameter(type));
			case TInstance(NominalKind.Enum, _, args): args.length == 0;
			case TArray(el): isFastIdentityType(el);
			case TMap(k, v): isFastIdentityType(k) && isFastIdentityType(v);
			case TFunction(_, _, _) | TAnonymous(_, _):
				!((session.monomorphs.active() && compiler.types.Monomorphs.contains(type))
					|| TypeRepresentation.mentionsTypeParameter(type));
			case TAbstract(_, args, rep):
				(args.length == 0 || !((session.monomorphs.active() && compiler.types.Monomorphs.contains(type))
					|| TypeRepresentation.mentionsTypeParameter(type))) && isFastIdentityType(rep);
			case TNullable(inner): isFastIdentityType(inner);
			default: false;
		};
	}

	public function coerceId(valueId:compiler.types.TypedBody.TypedExprId, expected:CompilerType, context:String,
			?code:DiagnosticCode, ?use:NullSafetyUse):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		if (expected.match(TDynamic))
			rejectScopedDynamicId(b, valueId);
		return conversionResolver.coerceId(b, valueId, expected, context,
			code == null ? DiagnosticCode.VALUE_CONVERSION : code, use);
	}

	public function coerceArgumentId(valueId:compiler.types.TypedBody.TypedExprId, expected:CompilerType,
			callee:String, position:Int, ?use:NullSafetyUse):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		if (expected.match(TDynamic))
			rejectScopedDynamicId(b, valueId);
		return conversionResolver.coerceArgumentId(b, valueId, expected, callee, position, use);
	}

	function rejectScopedDynamicId(b:compiler.types.TypedBody.TypedBodyBuilder,
			id:compiler.types.TypedBody.TypedExprId):Void {
		var bindings = context.scopedBindings;
		if (bindings == null)
			return;
		var cur = id;
		while (true)
			switch b.exprKindAt(cur) {
				case KLocal:
					var name = bindings.get(b.localAt(b.exprArg0At(cur)));
					if (name != null)
						fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
							'Scoped binding "$name" cannot be converted to Dynamic', b.exprSpanAt(id));
					return;
				case KCast | KAbiCast | KNullableWrap | KToDynamic | KToInterface | KParameterConversion:
					cur = b.exprArg0At(cur);
				default:
					return;
			}
	}

	/**
	 * Records the arguments a call passes to parameters that do not keep them, for the body's `ClosureEscapes` and `ScopedSpans`
	 * analyses: `argumentIds[i]` goes to a parameter of type `types[i]` declared with `flags`' flag `i`.
	 */
	public function recordBorrowedArgumentsId(argumentIds:Array<TypedExprId>, types:Array<CompilerType>,
			flags:Array<Int>):Void {
		for (index in 0...argumentIds.length)
			if (index < types.length)
				recordBorrowedArgumentId(argumentIds[index], types[index], ArgumentFlags.flag(flags, index));
	}

	/** Columnar version of `recordBorrowedArgument`. */
	public function recordBorrowedArgumentId(argumentId:TypedExprId, type:CompilerType, flag:Int):Void {
		if (session.inBody() && (ClosureEscapes.isBorrowedParameter(type, flag) || (flag & ArgumentFlags.SCOPED) != 0))
			activeBuilder.markBorrowedExpr(borrowedCoreId(activeBuilder, argumentId));
	}

	static function borrowedCoreId(b:TypedBodyBuilder, id:TypedExprId):TypedExprId {
		while (true) {
			switch b.exprKindAt(id) {
				case KCast | KAbiCast | KNullableWrap | KParameterConversion:
					id = b.exprArg0At(id);
				case KParameterOperation:
					var op = b.exprParamOpAt(id);
					if (op != null && op.match(Represented(_)) && b.exprAuxAt(id) == 1)
						id = b.poolAt(b.exprArg1At(id));
					else
						return id;
				case KBlockExpression:
					if (b.exprArg1At(id) != 1)
						return id;
					var stmtId = b.poolAt(b.exprArg0At(id));
					var resId:TypedExprId = b.exprAuxAt(id);
					if (b.stmtKindAt(stmtId) == SVar && b.exprKindAt(resId) == KLocal
						&& b.localAt(b.exprArg0At(resId)).text == b.localAt(b.stmtArg0At(stmtId)).text)
						id = b.stmtArg1At(stmtId);
					else
						return id;
				default:
					return id;
			}
		}
	}

	/** Whether `type` is a span (`RawMemoryCalls.isSpan`), for the `ScopedSpans` analysis. */
	public function isSpanType(type:CompilerType):Bool
		return callResolver.rawMemory.isSpan(type);

	/** Fails unless parameter `name`, marked `@:scoped`, is a span: only a span's memory is lent for a call (ADR 0029). */
	public function rejectUnscopable(name:String, type:CompilerType, span:SourceSpan):Void
		if (!isSpanType(type))
			fail(DiagnosticCode.SCOPED_SPAN_ESCAPE,
				'Parameter "$name" is marked @:scoped, but only a Span parameter can be borrowed for the call, not ${compiler.semantic.SemanticSignature.display(type)}',
				span);

	function isAssignable(actual:CompilerType, expected:CompilerType):Bool {
		return session.relations.isAssignable(actual, expected);
	}

	function findMethod(className:String, name:String):Null<SemanticMethodInfo> {
		return callResolver.findMethod(className, name);
	}

	function enumCaseInfo(name:String):Null<EnumConstructorInfo>
		return callResolver.enums.enumCaseInfo(name);

	function enumParameterType(typeParameters:Array<String>, parameter:compiler.syntax.Ast.AstEnumParameter,
			instance:Null<CompilerType>):CompilerType {
		return session.representation.enumParameterType(typeParameters, parameter, instance);
	}

	/** How many bindings a pattern of a case with `parameters` needs: optional ones may be left out at the end. */
	static function requiredEnumParameters(parameters:Array<compiler.syntax.Ast.AstEnumParameter>):Int {
		var minimum = 0;
		for (index in 0...parameters.length)
			if (!parameters[index].optional)
				minimum = index + 1;
		return minimum;
	}

	public function fieldType(type:CompilerType, name:String, span:SourceSpan):CompilerType
		return session.representation.resolveField(type, name, span).semantic;

	public function enumAbstractValueReferenceId(name:String, span:SourceSpan):TypedExprId
		return BodyMemberTyper.enumAbstractValueReferenceId(this, name, span);

	public function resolveReceiverId(name:String, span:SourceSpan, reference:Null<AstReference>,
			scope:Scope):TypedExprId
		return BodyMemberTyper.resolveReceiverId(this, name, span, reference, scope);

	public function findFieldType(type:CompilerType, name:String):Null<CompilerType>
		return BodyMemberTyper.findFieldType(this, type, name);

	public function accessorPropertyWriteId(objectId:TypedExprId, name:String, valueExpr:compiler.syntax.AstExprRef,
			span:SourceSpan, scope:Scope, ?assigned:AssignedValue):TypedExprId
		return BodyMemberTyper.accessorPropertyWriteId(this, objectId, name, valueExpr, span, scope, assigned);

	public function typeAssignmentValueId(body:AstBody, id:AstStmtId, span:SourceSpan, scope:Scope):TypedExprId
		return BodyMemberTyper.typeAssignmentValueId(this, body, id, span, scope);

	public function implicitReceiverId(span:SourceSpan, scope:Scope):TypedExprId
		return BodyMemberTyper.implicitReceiverId(this, span, scope);

	public function enumCaseCoveredId(b:TypedBodyBuilder, type:CompilerType, constructorIndex:Int,
			cases:Array<SwitchCoverageCaseId>):Bool
		return BodySwitchPatterns.enumCaseCoveredId(this, b, type, constructorIndex, cases);

	public function switchConstantType(subject:CompilerType):Null<CompilerType>
		return BodySwitchPatterns.switchConstantType(this, subject);

	public function unmatchedValueId(type:CompilerType, span:SourceSpan):TypedExprId
		return BodySwitchPatterns.unmatchedValueId(this, type, span);

	public function missingEnumAbstractValues(type:CompilerType, missing:Array<String>):String
		return BodySwitchPatterns.missingEnumAbstractValues(this, type, missing);

	public function closedEnumAbstractValues(type:CompilerType):Null<Array<{name:String, key:String}>>
		return BodySwitchPatterns.closedEnumAbstractValues(this, type);

	public function typedMetadata(metadata:Array<compiler.syntax.Ast.AstMetadata>):Array<compiler.types.NativeTypeDescriptor.NativeTypeAnnotationData>
		return expressionTyper.typedMetadata(metadata);

	public function exhaustiveSwitch(type:CompilerType, cases:Array<TypedSwitchCase>):Bool
		return BodySwitchPatterns.exhaustiveSwitch(this, type, cases);

	public function exhaustiveSwitchArmsId(b:TypedBodyBuilder, type:CompilerType,
			cases:Array<{arms:Array<SwitchArmId>}>):Bool
		return BodySwitchPatterns.exhaustiveSwitchArmsId(this, b, type, cases);

	/** `span` is where `type` is written: a name that fails to resolve, or resolves ambiguously, is reported there. */
	/** The declared result of `fn` (DeclarationIndex.resultType) with this body's type substitutions. */
	public function functionResultType(fn:AstFunction, span:SourceSpan):CompilerType
		return session.declarations.types.resultType(fn, context.typeSubstitutions);

	public function lowerType(type:AstType, span:SourceSpan):CompilerType
		return session.representation.semanticType(type, span, context.typeSubstitutions);

	static function requiredMapValue<T>(source:Map<String, T>, name:String):T {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Missing map entry "$name"');
		return value;
	}

	static function isGeneric(fn:AstFunction):Bool
		return functionTypeParameters(fn).length > 0;

	public static function functionTypeParameters(fn:AstFunction):Array<String> {
		var parameters = fn.typeParameters;
		if (parameters == null)
			return [];
		return parameters;
	}

	public function dynamicIndexId(indexId:TypedExprId):TypedExprId
		return BodyMemberTyper.dynamicIndexId(this, indexId);

	public function abstractIndexCallId(receiverId:TypedExprId, index:compiler.syntax.AstExprRef,
			stored:Null<compiler.syntax.AstExprRef>, span:SourceSpan, scope:Scope):TypedExprId
		return BodyMemberTyper.abstractIndexCallId(this, receiverId, index, stored, span, scope);

	public function arrayElementType(type:CompilerType, span:SourceSpan):CompilerType
		return switch type {
			case TArray(element): element;
			default:
				fail(DiagnosticCode.ARRAY_REQUIRED, "Indexing requires an Array value", span);
				TVoid;
		};

	static function isArray(type:CompilerType):Bool
		return switch type {
			case TArray(_): true;
			default: false;
		};

	public static function isEnum(type:CompilerType):Bool
		return switch type {
			case TInstance(Enum, _, _): true;
			case TNullable(inner), TAbstract(_, _, inner): isEnum(inner);
			default: false;
		};

	static function isReference(type:CompilerType):Bool
		return switch type {
			case TString, TDynamic, TInstance(Class, _, []), TInstance(Interface, _, []), TAnonymous(_, _), TArray(_),
				TIterator(_), TFunction(_, _, _),
				TMap(_, _): true;
			default: false;
		};

	static function anonymousField(fields:Null<Array<compiler.types.Type.AnonymousField>>,
			name:String):Null<compiler.types.Type.AnonymousField> {
		if (fields != null)
			for (field in fields)
				if (field.name == name)
					return field;
		return null;
	}

	static function statementSpan(statement:AstStatement):SourceSpan
		return switch statement {
			case ErrorStatement(span), AnnotatedStatement(_, _, span): span;
			case UninitializedDeclaration(_, _, span, _), VarDeclaration(_, _, _, span, _),
				ScopedDeclaration(_, _, _, span, _),
				Assignment(_, _, span), TemporaryDeclaration(_, _, _, span), TemporaryAssignment(_, _, span),
				DeclaredAssignment(_, _, _, span),
				IndexAssignment(_, _, _, span), FieldAssignment(_, _, _, span), Return(_, span), ReturnVoid(span),
				Throw(_, span), Defer(_, span),
				Try(_, _, span), If(_, _, _, span), While(_, _, span), DoWhile(_, _, span),
				ForIn(_, _, _, _, span, _, _),
				Break(span), Continue(span),
				Switch(_, _, _, _, span), Increment(_, _, span), Expression(_, span): span;
		}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));

	static function sameType(left:CompilerType, right:CompilerType):Bool
		return TypeRelations.equals(left, right);
}

private typedef BodySignature = {
	final argumentTypes:Array<CompilerType>;
	final result:CompilerType;
	final prologue:Null<AstBody>;
}

/** A body set up to be typed (`BodyTyper.openBody`). */
private typedef OpenedBody = {
	final argumentTypes:Array<CompilerType>;
	final result:CompilerType;
	final prologue:Null<AstBody>;
	final arguments:Array<TypedArgument>;
	final closureParameters:Array<CheckedParameter>;
	final scopedParameters:Array<CheckedParameter>;
	final isConstructor:Bool;
}
