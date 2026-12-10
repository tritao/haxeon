package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.EnumConstants;
import compiler.semantic.LambdaName;
import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.semantic.SemanticSignature;
import compiler.semantic.TypeStatics;
import compiler.syntax.Ast.AstArgument;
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
import compiler.syntax.AstChildren;
import compiler.syntax.AstPredicates;
import compiler.types.FunctionTypes;
import compiler.types.InlineConstantEvaluator;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.Type.AnonymousField;
import compiler.runtime.PlatformAbi;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.types.typing.InlineConstantState.ResolvedInlineConstant;
import compiler.types.typing.CallResolver.EnumConstructorInfo;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.ClosureEscapes;
import compiler.types.analysis.ClosureEscapes.CheckedParameter;
import compiler.types.analysis.MapEscapeAnalysis;
import compiler.types.analysis.ControlFlow;
import compiler.types.analysis.Scope;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedAst.TypedSwitchStep;
import compiler.types.TypedAst.TypedSwitchPredicate;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.types.TypedAst.TypedSwitchCoverageCase;
import compiler.types.TypedAst.TypedSwitchArrayPattern;
import compiler.types.TypedAst.TypedSwitchArrayElement;
import compiler.core.Diagnostic;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.StdlibNames;
import compiler.types.IntrinsicMembers;

/** Types function and expression bodies using the current compilation session. */
@:allow(compiler.types.typing.ProgramTyper)
@:allow(compiler.types.typing.WireCodecGenerator)
@:allow(compiler.types.typing.ValueEqualityGenerator)
@:allow(compiler.types.typing.HashGenerator)
@:allow(compiler.types.typing.CompareGenerator)
@:allow(compiler.types.typing.DiffIntrinsics)
@:allow(compiler.types.typing.DeclaredConformance)
@:allow(compiler.types.typing.EnumEqualityGenerator)
@:allow(compiler.types.typing.EnumConformanceMethods)
class BodyTyper implements BodyTyping {
	final session:TypingSession;
	final expressionTyper:ExpressionTyper;
	final closureTyper:ClosureTyper;
	final statementTyper:StatementTyper;
	final conversionResolver:ConversionResolver;
	final callResolver:CallResolver;
	public final genericInstantiation:GenericInstantiation;
	final inlineConstantResolver:InlineConstantResolver;
	final anonymousTypeRegistry:AnonymousTypeRegistry;
	public final bodyBuilder:compiler.types.TypedBody.TypedBodyBuilder =
		new compiler.types.TypedBody.TypedBodyBuilder();
	final builderPool:Array<compiler.types.TypedBody.TypedBodyBuilder> = [
		new compiler.types.TypedBody.TypedBodyBuilder()
	];
	var builderDepth = 0;

	public var activeBuilder(get, never):compiler.types.TypedBody.TypedBodyBuilder;

	inline function get_activeBuilder():compiler.types.TypedBody.TypedBodyBuilder
		return builderPool[builderDepth - 1];

	public function pushBuilder(?borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>):compiler.types.TypedBody
		.TypedBodyBuilder {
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
	final exhaustiveSwitchFn:(CompilerType, Array<TypedSwitchCase>) -> Bool;
	var defaultArgumentCaller:Null<String>;
	var context(get, never):TypingContext;

	inline function get_context():TypingContext
		return session.currentContext;

	inline function enterBody(name:String, ?typeSubstitutions:Map<String, CompilerType>, ?ownerOverride:String,
			?sourceFunctionName:String):TypingContext
		return session.enterBody(name, typeSubstitutions, ownerOverride, sourceFunctionName);

	inline function leaveBody(body:TypingContext):Void
		session.leaveBody(body);

	public function new(externals:Null<Map<String, {arguments:Array<CompilerType>, result:CompilerType}>>,
			specializations:Null<GenericSpecializationRegistry>, ?nativeAbiTarget:String,
			?existingSession:TypingSession) {
		this.session = existingSession != null ? existingSession : new TypingSession(externals, specializations,
			nativeAbiTarget);
		// A `@:to` function is called as the abstract's other instance methods are, in the body being typed.
		this.conversionResolver = new ConversionResolver(session,
			(receiver, method, span) -> callResolver.typeAbstractAccessorCall(receiver, method, [], span,
			context.scope ?? new Scope()),
			(receiver, method) -> callResolver.typeCollectionProtocolMethod(receiver, method,
			context.scope ?? new Scope()));
		session.representation.useConversions(conversionResolver);
		this.inlineConstantResolver = new InlineConstantResolver(session, this);
		this.anonymousTypeRegistry = new AnonymousTypeRegistry(session);
		this.exhaustiveSwitchFn = (type:CompilerType, cases:Array<TypedSwitchCase>) -> this.exhaustiveSwitch(type,
			cases);
		this.closureTyper = new ClosureTyper(session, this);
		this.genericInstantiation = new GenericInstantiation(session, this);
		this.callResolver = new CallResolver(session, genericInstantiation, this);
		this.expressionTyper = new ExpressionTyper(session, conversionResolver, callResolver, closureTyper,
			anonymousTypeRegistry, this);
		this.statementTyper = new StatementTyper(session, this, closureTyper);
	}

	/** Creates a worker-local `BodyTyper` bound to an already-cloned worker `TypingSession`. */
	public static function fromSession(session:TypingSession):BodyTyper
		return new BodyTyper(null, null, null, session);

	static final EMPTY_STRING_MAP:Map<String, String> = [];
	static final EMPTY_CELLS:Map<compiler.types.TypedAst.TypedLocal, String> = [];
	static final EMPTY_WARNINGS:Array<compiler.core.Diagnostic> = [];
	static final EMPTY_STATEMENTS:Array<TypedStatement> = [];

	static function declarationTypeSubstitutions(owner:String, parameters:Array<String>):Map<String, CompilerType> {
		if (parameters.length == 0)
			return TypingContext.EMPTY_SUBSTITUTIONS;
		var result:Map<String, CompilerType> = [];
		for (parameter in parameters)
			result.set(parameter, TTypeParameter(DeclarationId.of(owner), parameter));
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
			for (parameter in ownerParameters) parameter => TTypeParameter(DeclarationId.of(owner), parameter)
		];
		for (parameter in functionTypeParameters(fn))
			substitutions.set(parameter, TTypeParameter(DeclarationId.of(key), parameter));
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
			end += parts[index].length;
		return path.substring(0, end);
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

	static function requiredExpression(value:Null<TypedExpression>):TypedExpression {
		if (value == null)
			throw new InternalError("Expected typed expression");
		return value;
	}

	static function requiredString(value:Null<String>):String {
		if (value == null)
			throw new InternalError("Expected string");
		return value;
	}

	static function requiredStrings(value:Null<Array<String>>):Array<String> {
		if (value == null)
			throw new InternalError("Expected string array");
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

	static function requiredFunction(value:Null<AstFunction>):AstFunction {
		if (value == null)
			throw new InternalError("Expected function declaration");
		return value;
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
			?inference:DeclarationTypeTable.FunctionInference, ?elaboration:GenericElaboration):TypedFunction {
		// What an editor's analysis tolerates in the body is the body's (`DeclarationIndex.toleratedIn`), also when it fails.
		var declarations = session.declarations, enclosingFunction = declarations.typingFunction;
		declarations.typingFunction = specializedName == null
			? (owner == null ? fn.name : owner + "." + fn.name) : specializedName;
		try {
			var typed = typeFunctionBody(fn, owner, isStatic, substitutions, specializedName, abstractReceiver,
				physicalOwner,
				ownerTypeArguments, inference, elaboration);
			declarations.typingFunction = enclosingFunction;
			return typed;
		} catch (error:Dynamic) {
			declarations.typingFunction = enclosingFunction;
			throw error;
		}
	}

	function typeFunctionBody(fn:AstFunction, ?owner:String, isStatic:Bool = false,
			?substitutions:Map<String, CompilerType>, ?specializedName:String,
			?abstractReceiver:CompilerType, ?physicalOwner:String,
			?ownerTypeArguments:Array<CompilerType>,
			?inference:DeclarationTypeTable.FunctionInference, ?elaboration:GenericElaboration):TypedFunction {
		var elaborationMark = elaboration == null ? null : session.closureConversion.mark();
		var functionName = specializedName == null
			? (owner == null ? fn.name : owner + "." + fn.name) : specializedName;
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
		var argumentTypes = argumentTypesOf(declaration, substitutions);
		for (index in 0...fn.arguments.length) {
			var argumentValueType = argumentTypes[index];
			if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(argumentValueType))
				fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Native-memory-only type "$argumentValueType" cannot be passed or stored as a Haxe runtime value',
					fn.arguments[index].span);
		}
		var result = substitutions == null ? functionResultType(declaration,
			fn.span) : session.declarations.types.resultType(declaration, substitutions);
		fn = DefaultArguments.withFunctionPrologue(fn, argumentTypes, session.relations);
		if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(result))
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Native-memory-only type "$result" cannot be returned as a Haxe runtime value', fn.span);
		if (functionContext == null)
			functionContext = enterBody(functionName, substitutions, specializedName == null ? null : owner,
				specializedName == null ? null : owner == null ? fn.name : owner + "." + fn.name);
		// A copy is typed again when its default's body changes.
		if (copied != null)
			session.readMember(FactAspect.Body, copied.owner, fn.name);
		// Typed with its own type parameters, the body still stands for its specialization (`localTypeRepresentation`).
		if (elaboration != null)
			context.localTypeRepresentation = elaboration.type;
		// The body's names, resolved once: the analyses below read them (docs/design/BODY_RESOLUTION.md). As a lambda's, it is
		// the body as declared, before the default-argument prologue, whose writes are added below; a generic function's is
		// shared with its other specializations and with `GenericInstantiation`.
		var generic = specializedName != null || elaboration != null
			|| declaration.typeParameters != null && declaration.typeParameters.length > 0;
		var resolution = generic
			? session.syntaxResolutions.ofFunction(declaration)
			: compiler.types.analysis.BodyResolution.ofBody(declaration.arguments, declaration.body);
		context.resolution = resolution;
		context.parameters = fn.arguments;
		// Only a scoped binding can escape.
		if (resolution.declaresScoped)
			compiler.types.analysis.ScopedEscapeChecker.check(fn.arguments, fn.body.statements);
		var lexicalStorage = compiler.types.analysis.StorageRequirements.ofBody(resolution, fn.arguments,
			session.mayHoldValue, session.mayBeKeyPath);
		for (binding in lexicalStorage.closureWrites.keys())
			context.storage.addClosureWrite(binding);
		for (declaration in resolution.writes().keys())
			context.assignedDeclarations.set(declaration, true);
		for (declaration in DefaultArguments.filledDeclarations(fn.arguments, argumentTypes, session.relations))
			context.assignedDeclarations.set(declaration, true);
		for (binding => name in lexicalStorage.mutableCaptures)
			context.storage.request(binding, '$' + 'cell:' + context.name + ':' + name, MutableCapture);
		for (binding => name in lexicalStorage.exceptionCells)
			context.storage.request(binding, '$' + 'cell:' + context.name + ':' + name, ExceptionEdge);
		var scope = new Scope();
		scope.setMapPrivacy(MapEscapeAnalysis.fromResolution(resolution, fn.arguments));
		context.scope = scope;
		var isConstructor = owner != null && session.classDecls.exists(owner) && fn.name == "new";
		if (abstractReceiver != null) {
			scope.defineReceiver(abstractReceiver, fn.span);
		} else if (owner != null && !isStatic) {
			scope.defineReceiver(session.representation.receiverType(owner, context.typeSubstitutions), fn.span);
		}
		context.receiver = scope.receiverType();
		var arguments:Array<TypedArgument> = [];
		if (abstractReceiver != null)
			arguments.push({local: TypedLocal.RECEIVER, type: abstractReceiver});
		// Resolved again inside the body: with no substitutions given, the body's own context supplies them.
		rejectDuplicateParameters(fn.arguments);
		var bodyArgumentTypes = argumentTypesOf(declaration, substitutions),
			closureParameters:Array<CheckedParameter> = [];
		for (index in 0...fn.arguments.length) {
			var argument = fn.arguments[index], type = bodyArgumentTypes[index];
			var parameter = scope.define(argument.name, type, argument.span, true, null, false, null, argument.local);
			switch argument.type {
				case NamedType(name) if (StringTools.startsWith(name, GenericInstantiation.ITERATION_ARGUMENT)):
					parameter.iterationParameter = true;
				default:
			}
			if (ClosureEscapes.isBorrowedParameter(type, FunctionTypes.ofArgument(argument)))
				closureParameters.push({local: parameter.local, name: argument.name, span: argument.span});
			else if (owner != null && !isStatic && compiler.syntax.AstPredicates.escapesOnlyByDefault(argument)
				&& ClosureEscapes.isBorrowedParameter(type, FunctionTypes.NONE)) {
				// Kept by its package's default, but standing for a method whose callers may pass a closure that lives only as long
				// as the call (ADR 0015).
				var contract = session.declarations.contractBorrowed(owner, fn.name, index);
				if (contract != null)
					closureParameters.push({
						local: parameter.local,
						name: argument.name,
						span: argument.span,
						contract: contract
					});
			}
			var constants = session.keyPaths.constantsOf(functionName);
			if (constants != null && constants.exists(argument.name)) {
				parameter.keyPathConstant = constants.get(argument.name);
				continue;
			}
			bindCell(parameter, type);
			arguments.push({local: parameter.local, type: type});
		}
		context.expectedReturnType = result;
		var monomorphs = frame == null ? session.monomorphs.begin(session.closureConversion.mark()) : frame;
		var compactBody:Null<compiler.types.TypedBody> = null;
		var statements:Array<TypedStatement> = EMPTY_STATEMENTS;
		var decodedEarly:Null<Array<TypedStatement>> = null;
		var usedBuilder:Null<compiler.types.TypedBody.TypedBodyBuilder> = null;
		if (!fn.body.isEmpty()) {
			var b = pushBuilder(specializedName == null && closureParameters.length > 0 ? context.borrowedArguments
				: null);
			usedBuilder = b;
			try {
				var mark = b.markStmts();
				if (fn.body.isColumnar)
					typeColumnarBlock(fn.body, fn.body.rootStart, fn.body.rootCount, scope, result);
				else
					typeStatementsDirect(fn.body.statements, scope, result);
				var count = b.stmtStack.length - mark;
				var start = b.commitStmts(mark);
				if (session.keepsCheckedBodies || elaboration != null) {
					decodedEarly = b.decodeBuilderStmts(start, count);
					abortBuilder();
				} else {
					compactBody = finishBuilder(start, count);
				}
			} catch (error:haxe.Exception) {
				abortBuilder();
				throw error;
			}
			if (compactBody != null && compactBody.rootCount == 0) {
				compactBody.release();
				compactBody = null;
			}
		}
		// Once per source function, on the body as typed (`ClosureEscapes`).
		if (specializedName == null && closureParameters.length > 0) {
			if (compactBody != null && usedBuilder != null) {
				var decodedBorrowed = new haxe.ds.ObjectMap<TypedExpression, Bool>();
				var decodedForEscapes = compactBody.decodeWithBorrowed(usedBuilder.lastBorrowedExprIds,
					decodedBorrowed);
				ClosureEscapes.check(decodedForEscapes, closureParameters, [], decodedBorrowed, context.lambdaKeeps,
					true);
			} else if (decodedEarly != null && decodedEarly.length > 0) {
				ClosureEscapes.check(decodedEarly, closureParameters, [], context.borrowedArguments,
					context.lambdaKeeps, true);
			}
		}
		if (!session.keepsCheckedBodies && elaboration == null && compactBody != null) {
			if (inference != null) {
				closeSignature(declaration, functionName, argumentTypes, result);
				var map = settleFrame(monomorphs);
				if (map != null) {
					compactBody = map.mapTypedBody(compactBody);
					arguments = [for (argument in arguments) {
						local: argument.local, type: map.type(argument.type)
					}];
				}
				result = session.monomorphs.settled(result);
				var signature = settledSignature(declaration, argumentTypes, result);
				for (argument in signature.arguments)
					if (argument != null)
						session.monomorphs.recordDeclarationType(monomorphs, argument);
				if (signature.result != null)
					session.monomorphs.recordDeclarationType(monomorphs, signature.result);
				inference.settle(signature);
				for (index in 0...arguments.length)
					if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(arguments[index].type))
						fail(DiagnosticCode.NATIVE_OR_CATCH,
							'Native-memory-only type "${arguments[index].type}" cannot be passed or stored as a Haxe runtime value',
							fn.span);
				if (compiler.ffi.NativeLayout.containsNativeMemoryOnlyType(result))
					fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Native-memory-only type "$result" cannot be returned as a Haxe runtime value', fn.span);
			} else {
				var map = settleFrame(monomorphs);
				if (map != null)
					compactBody = map.mapTypedBody(compactBody);
			}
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
			if (specializedName == null)
				compiler.types.analysis.LostStructChanges.checkBody(compactBody, arguments, session.relations,
					session.warn);
		} else {
			var typedStatements = decodedEarly != null
				? decodedEarly : (compactBody == null ? EMPTY_STATEMENTS : compactBody.decode());
			if (compactBody != null) {
				compactBody.release();
				compactBody = null;
			}
			if (inference != null) {
				closeSignature(declaration, functionName, argumentTypes, result);
				var map = settleFrame(monomorphs);
				if (map != null) {
					typedStatements = map.statements(typedStatements);
					arguments = [for (argument in arguments) {
						local: argument.local, type: map.type(argument.type)
					}];
				}
				result = session.monomorphs.settled(result);
				var signature = settledSignature(declaration, argumentTypes, result);
				for (argument in signature.arguments)
					if (argument != null)
						session.monomorphs.recordDeclarationType(monomorphs, argument);
				if (signature.result != null)
					session.monomorphs.recordDeclarationType(monomorphs, signature.result);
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
			statements = inference == null ? settleMonomorphs(monomorphs, typedStatements) : typedStatements;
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
			}) && !ControlFlow.returnsOnEveryPath(statements,
				(type, cases) -> this.exhaustiveSwitch(type, cases)))
				fail(DiagnosticCode.FUNCTION_COMPLETION, 'Function ${fn.name} does not return on every path', fn.span);
			// Once per source function: a specialization's body is the same code at other types.
			if (specializedName == null)
				compiler.types.analysis.LostStructChanges.check(statements, arguments, session.relations, session.warn);
			// Typed with its own type parameters, the body is made into the code of the representation asked for, in its context.
			if (elaboration != null) {
				statements = elaboration.statements(statements);
				arguments = [for (argument in arguments) {
					local: argument.local, type: elaboration.type(argument.type)
				}];
				result = elaboration.type(result);
				if (elaborationMark != null)
					session.closureConversion.mapTypesSince(elaborationMark, elaboration);
			}
			if (!session.keepsCheckedBodies && statements.length > 0)
				compactBody = bodyBuilder.encode(statements);
		}
		var typeArguments:Null<Array<CompilerType>> = ownerTypeArguments,
			typeParameters = fn.typeParameters;
		if (specializedName != null && typeParameters != null) {
			var resolvedArguments:Array<CompilerType> = [];
			for (parameter in typeParameters) {
				if (!context.typeSubstitutions.exists(parameter))
					throw new InternalError('Missing specialization for type parameter "$parameter"');
				// An elaborated body is typed with its parameters as themselves: its type arguments are what they represent.
				resolvedArguments.push(elaborated(elaboration, requiredMapValue(context.typeSubstitutions, parameter)));
			}
			typeArguments = resolvedArguments;
		}
		var resultFunction:TypedFunction = {
			name: functionName,
			role: specializedName == null ? UserFunction : GenericFunction,
			origin: specializedName == null ? null : (owner == null ? fn.name : owner + "." + fn.name),
			originKind: specializedName == null ? null : compiler.types.TypedAst.FunctionOriginKind.Specialization,
			typeArguments: typeArguments,
			owner: owner,
			physicalOwner: physicalOwner,
			isStatic: isStatic,
			isConstructor: isConstructor,
			isInline: fn.isInline == true,
			isKept: hasFunctionMetadata(fn, "keep"),
			isExposed: hasFunctionMetadata(fn, "expose"),
			arguments: arguments,
			result: result,
			dispatchEntry: !isConstructor && abstractReceiver == null && arguments.length == fn.arguments.length
				&& DefaultArguments.hasDispatchEntryForTyped(fn.arguments, arguments,
				session.relations) ? DefaultArguments.dispatchName(functionName) : null,
			statements: compactBody != null ? EMPTY_STATEMENTS : statements,
			body: compactBody,
			cells: compiler.core.Maps.isEmpty(context.storage.cells) ? EMPTY_CELLS : context.storage.cells.copy(),
			cellCaptures: EMPTY_STRING_MAP,
			span: fn.span,
			warnings: functionContext.warnings.length == 0 ? EMPTY_WARNINGS : functionContext.warnings.copy()
		};
		for (local => cellClass in context.storage.cells) {
			var type = context.storage.types.get(local), kind = context.storage.kinds.get(local);
			if (type != null && kind != null)
				session.closureConversion.addCell(cellClass, elaborated(elaboration, session.monomorphs.settled(type)),
					kind);
		}
		if (resultFunction.dispatchEntry != null) {
			var entry = dispatchEntry(resultFunction, fn, physicalOwner == null ? owner : physicalOwner, substitutions);
			session.closureConversion.addFunction(elaboration == null ? entry : elaboration.typedFunction(entry));
		}
		leaveBody(functionContext);
		return resultFunction;
	}

	/** `value` crossing to `target`, of substituted types, as `TypeRepresentation.boundaryCast` makes it (`GenericElaboration`). */
	public function elaborateBoundary(value:TypedExpression, target:CompilerType):TypedExpression
		return session.representation.boundaryCast(value, target);

	/** `value` cast to `target` at `span`, of substituted types, as an unsafe `cast` makes it (`GenericElaboration`). */
	public function elaborateCast(value:TypedExpression, target:CompilerType, span:SourceSpan):TypedExpression
		return conversionResolver.adaptFunction(value, target, span);

	/** `value` bound to a new location of `target`, a substituted type, as `ValueCopy.bind` makes it (`GenericElaboration`). */
	public function elaborateBinding(value:TypedExpression, target:CompilerType):TypedExpression
		return ValueCopy.bind(session, value, target);

	/** `operation` on `arguments`, of substituted types, with the helper the types ask for (`GenericElaboration`). */
	public function elaborateOperation(operation:compiler.types.TypedAst.ParameterOperation,
			arguments:Array<TypedExpression>,
			span:SourceSpan):TypedExpression
		return switch operation {
			case Equality(name): callResolver.equalityCall(name, arguments[0], arguments[1], span);
			case ArraySearch(name): callResolver.arraySearch(name, arguments[0], arguments[1], span, true);
			case Hash: callResolver.hashCall(arguments[0], span);
			case Compare: callResolver.compareCall(arguments[0], arguments[1], span);
			case ToString: StringConversion.convertValue(session, arguments[0], this);
			case RawPointer(name): callResolver.rawPointerOperation(name, arguments, span);
			case SpanElement: callResolver.spanElementOperation(arguments, span);
			case EnumReflection(name): callResolver.enumValueOperation(name, arguments[0], arguments.slice(1),
				new Scope(), span);
			case LayoutQuery(kind, type, field): expressionTyper.layoutQuery(kind, type, field, span);
			case NullComparison: expressionTyper.nullComparison(arguments[0], arguments[1], span);
		};

	static function elaborated(elaboration:Null<GenericElaboration>, type:CompilerType):CompilerType
		return elaboration == null ? type : elaboration.type(type);

	/**
	 * The signature a read of the unannotated function `fn` gets while its body is typed: a type variable for each unannotated
	 * argument without a default (nullable when the argument is optional) and for an unannotated result, made in the body's own
	 * frame; an unannotated argument with a default has the default's type.
	 */
	function provisionalSignature(fn:AstFunction, name:String,
			substitutions:Null<Map<String, CompilerType>>):compiler.types.DeclarationTypes.InferredSignature {
		var arguments:Array<Null<CompilerType>> = [];
		for (argument in fn.arguments)
			if (!compiler.syntax.AstFunctions.isInferred(argument.type))
				arguments.push(null);
			else if (argument.defaultValue != null)
				arguments.push(session.declarations.declaredTypes.argumentType(argument, substitutions,
					defaultValueType(argument.defaultValue)));
			else {
				var variable = requiredType(session.monomorphs.create(argumentOrigin(argument.name, name),
					argument.span));
				arguments.push(AstPredicates.isNullableArgument(argument) ? TNullable(variable) : variable);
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
			callArguments:Array<TypedExpression> = [];
		if (!body.isStatic && receiverOwner != null) {
			// A generic owner's shared body takes its receiver as the erased class, as its method slot does.
			var declaration = session.classDecls.get(requiredString(body.owner));
			callArguments.push(new TypedExpression(TLocal(TypedLocal.RECEIVER),
				declaration != null && declaration.typeParameters.length > 0 ? TInstance(NominalKind.Class,
				DeclarationId.of(receiverOwner), []) : session.representation.receiverType(requiredString(body.owner),
				context.typeSubstitutions), span));
		}
		for (index in 0...fn.arguments.length) {
			// The entry is a function of its own, so its arguments are locals of its own, spelt as the body's.
			var argument = fn.arguments[index],
				parameter = body.arguments[index],
				local = new TypedLocal(parameter.local.text, parameter.local.sourceName);
			if (!DefaultArguments.valueDefault(argument, parameter.type, session.relations)) {
				arguments.push({local: local, type: parameter.type});
				callArguments.push(new TypedExpression(TLocal(local), parameter.type, argument.span));
				continue;
			}
			var boxedType = CompilerType.TNullable(parameter.type),
				boxed = new TypedExpression(TLocal(local), boxedType, argument.span),
				absent = new TypedExpression(TEqual(boxed,
					new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, argument.span)),
					boxedType,
					argument.span)),
					TBool, argument.span),
				defaultValue = coerce(typeDefaultExpression(argument, parameter.type, body.name),
					parameter.type, 'default argument ${index + 1} to "${body.name}"');
			arguments.push({local: local, type: boxedType});
			callArguments.push(new TypedExpression(TConditional(absent, defaultValue,
				new TypedExpression(TCast(boxed), parameter.type, argument.span)), parameter.type, argument.span));
		}
		var call = new TypedExpression(TCall(body.name, callArguments), body.result, span);
		// The dispatch entry is the function's own second entry, not a boundary helper: the scalar call ABI applies to it.
		return {name: requiredString(body.dispatchEntry),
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
			statements: switch body.result {
				case TVoid: [TExpression(call, span), TReturnVoid(span)];
				default: [TReturn(call, span)];
			},
				cells: [],
				cellCaptures: [],
				span: span};
	}

	/**
	 * Ends a body's type variables (`Monomorphs`): one nothing filled is Dynamic (or an error, for a `new Map()`), and every
	 * one is replaced by its type in the body's statements, its lambdas and their cache entries, and its closure cells, so none leaves the typer.
	 */
	public function encodeBody(statements:Array<TypedStatement>):compiler.types.TypedBody
		return bodyBuilder.encode(statements);

	public function settleMonomorphs(frame:MonomorphFrame, statements:Array<TypedStatement>):Array<TypedStatement> {
		var map = settleFrame(frame);
		return map == null ? statements : map.statements(statements);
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
			label:String):TypedExpression {
		// What it tolerates belongs to this initializer unit (`InitializerUnit`), not the body that read the field first.
		var declarations = session.declarations, enclosingFunction = declarations.typingFunction;
		declarations.typingFunction = session.currentContext.functionName;
		try {
			var typed = typeFieldInitializerExpression(field, scope, type, label);
			declarations.typingFunction = enclosingFunction;
			return typed;
		} catch (error:Dynamic) {
			declarations.typingFunction = enclosingFunction;
			throw error;
		}
	}

	function typeFieldInitializerExpression(field:compiler.syntax.Ast.AstField, scope:Scope, type:CompilerType,
			label:String):TypedExpression {
		var expression = requiredInitializer(field);
		context.resolution = session.syntaxResolutions.ofInitializer(field);
		var frame = session.monomorphs.begin(session.closureConversion.mark()), typed:TypedExpression;
		try
			typed = coerce(typeExpression(expression, scope, type), type, label, DiagnosticCode.ASSIGNMENT_OR_BINDING,
				FieldInitializer(field.name, field.declarationSpan == null ? field.span : field.declarationSpan))
		catch (error:haxe.Exception) {
			session.monomorphs.discard(frame);
			throw error;
		}
		var map = settleFrame(frame);
		return map == null ? typed : map.expression(typed);
	}

	/**
	 * The initializer of the unannotated field `name` of `owner`, whose type is the field's (docs/design/LAZY_DECLARATION_TYPING.md).
	 * It is typed in a frame of its own, and the field's type is final when the frame is settled: a type variable of that type that
	 * nothing in the initializer fixes (`[]`, `new Map()`, a lone `null`) is an error asking for an annotation, since only a later
	 * use, in another unit, could fix it. While it is typed, a read of the field itself gets `provisional`'s argument, a type
	 * variable of this frame that the initializer's type then fills, as a self-reference reads its own field in Haxe.
	 */
	public function typeInferredFieldInitializer(declared:compiler.syntax.Ast.AstField, scope:Scope, owner:String,
			provisional:CompilerType->Void):TypedExpression {
		var declarations = session.declarations, enclosingFunction = declarations.typingFunction;
		declarations.typingFunction = session.currentContext.functionName;
		try {
			var typed = typeInferredFieldInitializerExpression(declared, scope, owner, provisional);
			declarations.typingFunction = enclosingFunction;
			return typed;
		} catch (error:Dynamic) {
			declarations.typingFunction = enclosingFunction;
			throw error;
		}
	}

	function typeInferredFieldInitializerExpression(declared:compiler.syntax.Ast.AstField, scope:Scope, owner:String,
			provisional:CompilerType->Void):TypedExpression {
		var expression = requiredInitializer(declared),
			name = declared.name,
			isStatic = declared.isStatic,
			span = declared.span;
		context.resolution = session.syntaxResolutions.ofInitializer(declared);
		var frame = session.monomorphs.begin(session.closureConversion.mark()),
			field = 'field "$owner.$name"',
			typed:TypedExpression;
		frame.declaration = '$owner.$name';
		frame.declarationIsField = true;
		try {
			var self = requiredType(session.monomorphs.create('the type of $field', span));
			provisional(self);
			var value = typeExpression(expression, scope, null);
			if (TypeRelations.equals(value.type, TNull))
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Cannot infer the type of $field: nothing in its initializer fixes the type of its null value; annotate the field\'s type',
					span);
			compiler.types.Monomorphs.unify(self, value.type);
			var unfixed = compiler.types.Monomorphs.firstUnfixed(value.type);
			if (unfixed != null)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Cannot infer the type of $field: nothing in its initializer fixes ${unfixed.origin}; annotate the field\'s type',
					span);
			typed = coerce(value, value.type, isStatic ? 'static $field' : field, DiagnosticCode.ASSIGNMENT_OR_BINDING);
		} catch (error:haxe.Exception) {
			session.monomorphs.discard(frame);
			throw error;
		}
		var map = settleFrame(frame), settled = map == null ? typed : map.expression(typed);
		session.monomorphs.recordDeclarationType(frame, settled.type);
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
		if (frame.cells.length == 0 && frame.literals.length == 0 && frame.uses.length == 0)
			return null;
		var unfixed:Null<compiler.types.Type.MonomorphCell> = null;
		for (cell in frame.cells) {
			if (!compiler.types.Monomorphs.isUnbound(TMonomorph(cell)))
				continue;
			// Otherwise it is Dynamic, as an unbound monomorph is in Haxe, which says nothing of it. Every one is settled before an
			// error is reported, so that none is left open after the body fails.
			if (cell.mustBeFixed && unfixed == null)
				unfixed = cell;
			var localName = cell.localName, localSpan = cell.localSpan;
			if (localName != null && localSpan != null && !cell.mustBeFixed)
				session.output.records.unboundLocals.push({name: localName, span: localSpan, what: cell.origin});
			compiler.types.Monomorphs.unify(TMonomorph(cell), TDynamic);
		}
		// The literals' structures close once their fields' type variables are settled: each is named after its final fields.
		session.monomorphs.closeFrame(frame);
		if (unfixed != null)
			fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Cannot infer ${unfixed.origin}: nothing after it fixes it; give it a type', unfixed.span);
		var names = session.monomorphs.settleUses(frame);
		for (check in frame.deferred)
			check();
		var map = new compiler.types.TypedTypeMap(frame.literals.length == 0
			? compiler.types.Monomorphs.resolve : session.monomorphs.settled, names);
		session.closureConversion.mapTypesSince(frame.conversionMark, map);
		for (key in frame.lambdaKeys)
			session.mapCachedLambda(key, map);
		return map;
	}


	public function bindCell(binding:compiler.types.analysis.Scope.LocalBinding, type:CompilerType):Void {
		var declaration = binding.declaration;
		// Refine conservative receiver writes once their type is known. Whole assignments keep their storage and flow effects.
		if (context.storage.candidateKind(declaration) == MutableCapture
			&& !context.assignedDeclarations.exists(declaration)) {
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
			case TInstance(NominalKind.Class, name, _): session.classDecls.exists(name.name)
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
	function validateDeferredControl(statements:Array<AstStatement>, loopDepth:Int):Void {
		for (statement in statements) {
			for (expression in AstChildren.statementExpressions(statement))
				validateDeferredExpression(expression, loopDepth);
			switch statement {
				case AnnotatedStatement(_, inner, _):
					validateDeferredControl([inner], loopDepth);
				case Return(_, span), ReturnVoid(span):
					fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot return from a deferred statement", span);
				case Break(span), Continue(span) if (loopDepth == 0):
					fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot leave a deferred statement with break or continue",
						span);
				case If(_, yes, no, _):
					validateDeferredControl(yes, loopDepth);
					validateDeferredControl(no, loopDepth);
				case While(_, body, _), DoWhile(body, _, _), ForIn(_, _, _, body, _, _, _):
					validateDeferredControl(body, loopDepth + 1);
				case Try(body, catches, _):
					validateDeferredControl(body, loopDepth);
					for (handler in catches)
						validateDeferredControl(handler.statements, loopDepth);
				case Switch(_, cases, fallback, _, _):
					for (arm in cases)
						validateDeferredControl(arm.statements, loopDepth);
					validateDeferredControl(fallback, loopDepth);
				case Defer(body, _):
					validateDeferredControl(body, 0);
				default:
			}
		}
	}

	function validateDeferredExpression(expression:AstExpression, loopDepth:Int):Void {
		switch expression {
			// A lambda has its own return and loop targets; its body is checked when it is typed.
			case Lambda(_, _, _, _):
				return;
			case BlockExpression(statements, result, _):
				validateDeferredControl(statements, loopDepth);
				validateDeferredExpression(result, loopDepth);
				return;
			case BreakExpression(span), ContinueExpression(span) if (loopDepth == 0):
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot leave a deferred statement with break or continue", span);
			// A comprehension's body is a loop's: its own jumps stay inside it.
			case ArrayComprehension(_, _, iterable, predicate, value, _, _, _, _):
				validateDeferredExpression(iterable, loopDepth);
				for (inner in [predicate, value])
					if (inner != null)
						validateDeferredExpression(inner, loopDepth + 1);
				return;
			case MapComprehension(_, _, iterable, predicate, key, value, _, _, _):
				validateDeferredExpression(iterable, loopDepth);
				for (inner in [predicate, key, value])
					if (inner != null)
						validateDeferredExpression(inner, loopDepth + 1);
				return;
			default:
		}
		for (child in AstChildren.expressions(expression))
			validateDeferredExpression(child, loopDepth);
	}

	/**
	 * Types `statements`, going on past one that fails, as Haxe reports every error of a body: the failed statement's typing is
	 * undone (`TypingSession.rewind`), a local it declares is declared with its declared type, or Dynamic, so the statements
	 * after it see it as Haxe does, and the block fails at its end with every error, in source order. Its output is then
	 * dropped with the body's. A failure no statement can be skipped past (a declaration cycle, a statement that leaves the
	 * scope incomplete) stops the block at once, with the errors before it.
	 */
	public function typeStatements(statements:Array<AstStatement>, scope:Scope,
			result:Null<CompilerType>):Array<TypedStatement> {
		if (statements.length == 0)
			return [];
		var b = pushBuilder();
		try {
			var mark = b.markStmts();
			typeStatementsDirect(statements, scope, result);
			var count = b.stmtStack.length - mark;
			var start = b.commitStmts(mark);
			var decoded = b.decodeBuilderStmts(start, count);
			abortBuilder();
			return decoded;
		} catch (error:haxe.Exception) {
			abortBuilder();
			throw error;
		}
	}

	public function typeColumnarBlock(body:AstBody, start:Int, count:Int, scope:Scope,
			result:Null<CompilerType>):Void {
		if (count == 0)
			return;
		var b = activeBuilder,
			baseMark = b.markStmts(),
			failed:Null<Array<Diagnostic>> = null,
			mark = session.checkpoint(),
			pastReturningTry = false,
			exhaustive = exhaustiveSwitchFn;
		for (i in 0...count) {
			var stmtId:AstStmtId = body.poolAt(start + i);
			var typedBefore = b.stmtStack.length;
			var typedCount = typedBefore - baseMark;
			if (!pastReturningTry && typedCount > 0
				&& ControlFlow.alwaysReturnsBuilderStack(b, baseMark, typedCount, exhaustive)) {
				if (isNoReturnPlaceholderColumnar(b, baseMark, typedCount, body, stmtId))
					continue;
				if (ControlFlow.alwaysReturnsOutsideTryBuilderStack(b, baseMark, typedCount, exhaustive)) {
					var unreachable = new Diagnostic(DiagnosticCode.UNREACHABLE_STATEMENT, "Unreachable statement",
						body.stmtSpanAt(stmtId));
					throw failed == null ? new CompileError(unreachable) : new CompileError(failed[0],
						failed.slice(1).concat([unreachable]));
				}
				pastReturningTry = true;
				session.warn(new Diagnostic(DiagnosticCode.UNREACHABLE_AFTER_TRY,
					"Unreachable statement: every branch of the try before it returns or throws",
					body.stmtSpanAt(stmtId), Warning));
			}
			try
				typeColumnarStatement(body, stmtId, scope, result)
			catch (error:CompileError) {
				var statement = body.decodeStatement(stmtId);
				var cycle = (error is DeclarationTypeTable.DeclarationCycle);
				if (cycle || !continuesAfterFailure(statement))
					throw failed == null || cycle ? error : new CompileError(failed[0],
						failed.slice(1).concat(error.diagnostics));
				session.rewind(mark);
				b.truncateStmts(typedBefore);
				declareFailedLocal(statement, scope);
				if (failed == null)
					failed = [];
				for (diagnostic in error.diagnostics)
					failed.push(diagnostic);
			}
		}
		if (failed != null)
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
						&& !StructurePatterns.keepsNullBranch(
							activeBuilder.exprTypeAt(typeColumnarExpressionId(body, body.exprArg0At(condId), scope)))) {
						var arg2 = body.stmtArg2At(innerId);
						if (arg2 < 0) {
							var metaIdx = body.stmtArg1At(innerId);
							typeColumnarBlock(body, body.poolAt(metaIdx + 2), body.poolAt(metaIdx + 3), scope, result);
						}
						return;
					}
				}
				session.currentContext.scopeMetadata(meta, 1);
				try {
					typeColumnarStatement(body, innerId, scope, result);
				} catch (error:haxe.Exception) {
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
			case STemporaryAssignment:
				var local = body.decodeTemporaryAt(body.stmtArg0At(stmtId));
				activeBuilder.pushStmt(statementTyper.typeColumnarLocalBindingAssignment(local.name, body,
					body.stmtArg1At(stmtId), body.stmtSpanAt(stmtId), scope, scope.bindingOfTemporary(local)));
			case SDeclaredAssignment:
				activeBuilder.pushStmt(statementTyper.typeColumnarLocalBindingAssignment(
					body.strings[body.stmtArg0At(stmtId)], body, body.stmtArg2At(stmtId), body.stmtSpanAt(stmtId),
					scope, scope.bindingOf(body.stmtArg1At(stmtId))));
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
				var swId = statementTyper.typeColumnarSwitch(body, stmtId, scope, result);
				if (swId != compiler.types.TypedBody.TypedStmtId.NONE)
					activeBuilder.pushStmt(swId);
				else {
					var decoded = body.decodeStatement(stmtId);
					typeStatementRange([decoded], 0, 1, scope, result);
				}
			default:
				var decoded = body.decodeStatement(stmtId);
				typeStatementRange([decoded], 0, 1, scope, result);
		}
	}

	public function typeStatementsDirect(statements:Array<AstStatement>, scope:Scope,
			result:Null<CompilerType>):Void {
		if (statements.length == 0)
			return;
		var b = activeBuilder,
			baseMark = b.markStmts(),
			failed:Null<Array<Diagnostic>> = null,
			// Typing a statement leaves the session as it found it: a failed one is rewound to it.
			mark = session.checkpoint(),
			// Past a `try` whose every branch returns: the rest of the block is unreachable, warned once and typed, as Haxe types it.
			pastReturningTry = false,
			exhaustive = exhaustiveSwitchFn;
		for (statementIndex in 0...statements.length) {
			var typedBefore = b.stmtStack.length;
			var typedCount = typedBefore - baseMark;
			if (!pastReturningTry && typedCount > 0
				&& ControlFlow.alwaysReturnsBuilderStack(b, baseMark, typedCount, exhaustive)) {
				if (isNoReturnPlaceholderBuilder(b, baseMark, typedCount, statements[statementIndex]))
					continue;
				if (ControlFlow.alwaysReturnsOutsideTryBuilderStack(b, baseMark, typedCount, exhaustive)) {
					// Every statement after it is unreachable too: the first is reported.
					var unreachable = new Diagnostic(DiagnosticCode.UNREACHABLE_STATEMENT, "Unreachable statement",
						statementSpan(statements[statementIndex]));
					throw failed == null ? new CompileError(unreachable) : new CompileError(failed[0],
						failed.slice(1).concat([unreachable]));
				}
				pastReturningTry = true;
				session.warn(new Diagnostic(DiagnosticCode.UNREACHABLE_AFTER_TRY,
					"Unreachable statement: every branch of the try before it returns or throws",
					statementSpan(statements[statementIndex]), Warning));
			}
			try
				typeStatementRange(statements, statementIndex, statementIndex + 1, scope, result)
			catch (error:CompileError) {
				var statement = statements[statementIndex];
				var cycle = (error is DeclarationTypeTable.DeclarationCycle);
				if (cycle || !continuesAfterFailure(statement))
					throw failed == null || cycle ? error : new CompileError(failed[0],
						failed.slice(1).concat(error.diagnostics));
				session.rewind(mark);
				b.truncateStmts(typedBefore);
				declareFailedLocal(statement, scope);
				if (failed == null)
					failed = [];
				for (diagnostic in error.diagnostics)
					failed.push(diagnostic);
			}
		}
		if (failed != null)
			throw new CompileError(failed[0], failed.slice(1));
	}

	/**
	 * Whether the statements after `statement` can be typed when it failed: it declares nothing in its block, or only a local
	 * `declareFailedLocal` declares in its place. A scoped binding, whose cleanup the block registers, stops it.
	 */
	static function continuesAfterFailure(statement:AstStatement):Bool
		return switch statement {
			case ScopedDeclaration(_, _, _, _, _): false;
			case AnnotatedStatement(_, inner, _): continuesAfterFailure(inner);
			default: true;
		};

	/**
	 * Declares the local the failed `statement` declares, unless its typing got as far as declaring it: with its declared type,
	 * or Dynamic when it has none or that type is itself the error, so the statements after it report no error of their own
	 * about it.
	 */
	function declareFailedLocal(statement:AstStatement, scope:Scope):Void {
		var name:String,
			declared:Null<AstType>,
			span:SourceSpan,
			declaredAt:SourceSpan,
			temporary:Null<compiler.syntax.Ast.TemporaryLocal> = null,
			initialized = true;
		switch statement {
			case VarDeclaration(local, type, _, at, nameSpan):
				name = local;
				declared = type;
				span = at;
				declaredAt = nameSpan;
			case TemporaryDeclaration(local, type, _, at):
				name = local.name;
				declared = type;
				span = at;
				declaredAt = at;
				temporary = local;
			case UninitializedDeclaration(local, type, at, nameSpan):
				name = local;
				declared = type;
				span = at;
				declaredAt = nameSpan;
				initialized = false;
			case AnnotatedStatement(_, inner, _):
				declareFailedLocal(inner, scope);
				return;
			default:
				return;
		}
		if (scope.bindingOf(temporary != null ? temporary.declaration : declaredAt.start) != null)
			return;
		var type:CompilerType = TDynamic;
		if (declared != null && !declared.match(InferredType))
			try
				type = session.declarations.resolve(declared, span, context.typeSubstitutions)
			catch (_:CompileError) {}
		var binding = scope.define(name, type, declaredAt, initialized, null, false, null, temporary);
		bindCell(binding, type);
	}

	/** Types `statements[from...to]` onto `activeBuilder.stmtStack`, stopping at the first error. */
	function typeStatementRange(statements:Array<AstStatement>, from:Int, to:Int, scope:Scope,
			result:Null<CompilerType>):Void {
		var b = activeBuilder;
		for (statementIndex in from...to) {
			var statement = statements[statementIndex];
			var generatedWrite = statementTyper.typeGeneratedAssignment(statements[statementIndex], scope);
			if (generatedWrite != compiler.types.TypedBody.TypedStmtId.NONE) {
				b.pushStmt(generatedWrite);
				continue;
			}
			if (statementTyper.typeSimpleStatement(statement, scope, result, statements, statementIndex))
				continue;
			switch statement {
				case AnnotatedStatement(NullableOnly, If(Equal(value, NullLiteral(_), _), _, otherwise, _), _)
					if (!StructurePatterns.keepsNullBranch(typeExpression(value, scope).type)):
					typeStatementsDirect(otherwise, scope, result);
				case AnnotatedStatement(metadata, inner, _):
					session.currentContext.scopeMetadata(metadata, 1);
					try {
						typeStatementsDirect([inner], scope, result);
					} catch (error:haxe.Exception) {
						session.currentContext.scopeMetadata(metadata, -1);
						throw error;
					}
					session.currentContext.scopeMetadata(metadata, -1);
				case ErrorStatement(_):
					throw new InternalError("Simple statement was not dispatched");
				case UninitializedDeclaration(_, _, _, _), TemporaryDeclaration(_, _, _, _),
					TemporaryAssignment(_, _, _),
					DeclaredAssignment(_, _, _, _):
					throw new InternalError("Simple statement was not dispatched");
				case VarDeclaration(_, _, _, _, _):
					throw new InternalError("Simple statement was not dispatched");
				case ScopedDeclaration(name, declared, initializer, span, nameSpan):
					var declaration = VarDeclaration(name, declared, initializer, span, nameSpan);
					if (!statementTyper.typeSimpleStatement(declaration, scope, result, statements, statementIndex))
						throw new InternalError("Scoped declaration was not typed");
					var bound = scope.bindingOf(nameSpan.start);
					if (bound == null)
						throw new InternalError("Scoped binding was not declared");
					var boundType = scope.declaredTypeOf(bound);
					// A no-return initializer never registers cleanup and has no value to dispatch on.
					if ((switch boundType {
						case TNever: true;
						default: false;
					}))
						continue;
					var element = switch boundType {
						case TNullable(inner): inner;
						default: boundType;
					};
					var contract = lowerType(NamedType(StdlibNames.DISPOSABLE), span);
					if (!satisfiesDisposable(element, contract))
						fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
							'Scoped binding "$name" requires Disposable conformance', span);
					bound.scoped = true;
					context.scopedBindings.set(bound.local, name);
					// The cleanup reads the binding this statement declares, by its declaration.
					var call = Expression(MethodCall(DeclaredVariable(name, nameSpan.start, span), "dispose", [], span),
						span);
					var cleanup:Array<AstStatement> = switch boundType {
						case TNullable(_): [If(NotEqual(DeclaredVariable(name, nameSpan.start, span), NullLiteral(span),
							span),
							[call], [], span)];
						default: [call];
					};
					var cMark = b.markStmts();
					typeStatementsDirect(cleanup, new Scope(scope), result);
					var cCount = b.stmtStack.length - cMark;
					var cStart = b.commitStmts(cMark);
					b.pushStmt(b.emitDefer(cStart, cCount, span, true));
				case Return(_, _):
					throw new InternalError("Simple statement was not dispatched");
				case ReturnVoid(_):
					throw new InternalError("Simple statement was not dispatched");
				case Throw(_, _):
					throw new InternalError("Simple statement was not dispatched");
				case Try(tryBranch, catches, span):
					b.pushStmt(statementTyper.typeTry(tryBranch, catches, span, scope, result));
				case Defer(body, span):
					validateDeferredControl(body, 0);
					var dMark = b.markStmts();
					typeStatementsDirect(body, new Scope(scope), result);
					var dCount = b.stmtStack.length - dMark;
					var dStart = b.commitStmts(dMark);
					b.pushStmt(b.emitDefer(dStart, dCount, span, false));
				case Break(_):
					throw new InternalError("Simple statement was not dispatched");
				case Continue(_):
					throw new InternalError("Simple statement was not dispatched");
				case Increment(name, delta, span, reference):
					b.pushStmt(statementTyper.typeIncrement(name, delta, span, reference, scope));
				case Assignment(name, expression, span, _, reference):
					b.pushStmt(statementTyper.typeAssignment(name, expression, span, reference, scope));
				case IndexAssignment(array, offset, expression, span):
					b.pushStmt(statementTyper.typeIndexAssignment(array, offset, expression, span, scope));
				case FieldAssignment(receiverExpression, fieldName, expression, span):
					b.pushStmt(statementTyper.typeFieldAssignment(receiverExpression, fieldName, expression, span,
						scope));
				case If(predicate, thenBranch, elseBranch, span):
					b.pushStmt(statementTyper.typeIf(predicate, thenBranch, elseBranch, span, scope, result));
				case While(predicate, body, span):
					b.pushStmt(statementTyper.typeWhile(predicate, body, span, scope, result));
				case DoWhile(body, predicate, span):
					b.pushStmt(statementTyper.typeDoWhile(body, predicate, span, scope, result));
				case ForIn(name, valueName, iterable, body, span, keySpan, valueSpan):
					b.pushStmt(statementTyper.typeForIn(name, valueName, iterable, body, span, keySpan, valueSpan,
						scope,
						result));
				case Switch(expression, cases, defaultBranch, hasDefault, span)
					if (ExtractorPatterns.present(compiler.syntax.SwitchCases.patterns(cases))):
					// Extractor cases match as nested switches (`ExtractorPatterns`).
					for (capture in ExtractorPatterns.captures(compiler.syntax.SwitchCases.patterns(cases)))
						rejectMatchPatternVariable(capture);
					typeStatementsDirect(ExtractorPatterns.rewriteStatement(expression,
						compiler.syntax.SwitchCases.perPattern(cases), defaultBranch,
						hasDefault, span, context.temporaries), scope, result);
				case Switch(expression, cases, defaultBranch, hasDefault, span)
					if (StructurePatterns.present(compiler.syntax.SwitchCases.patterns(cases))):
					// Structure patterns match as the tuple switch of the fields they name (`StructurePatterns`).
					var rewrite = StructurePatterns.rewriteStatement(expression,
						compiler.syntax.SwitchCases.perPattern(cases), defaultBranch, hasDefault,
						span, context.temporaries);
					enterStructureSwitch(span, rewrite.columns);
					try
						typeStatementsDirect(rewrite.rewritten, scope, result)
					catch (error:haxe.Exception) {
						leaveStructureSwitch();
						throw error;
					}
					leaveStructureSwitch();
				case Switch(expression, cases, defaultBranch, hasDefault, span):
					b.pushStmt(statementTyper.typeSwitch(expression, cases, defaultBranch, hasDefault, span, scope,
						result));
				case Expression(_, _):
					throw new InternalError("Simple statement was not dispatched");
			}
		}
	}

	static function isNoReturnPlaceholderBuilder(b:compiler.types.TypedBody.TypedBodyBuilder, baseMark:Int,
			count:Int, statement:AstStatement):Bool {
		if (count <= 0)
			return false;
		var lastId = b.stmtStack[baseMark + count - 1];
		var previousIsNoReturn = switch b.stmtKindAt(lastId) {
			case SExpression: b.exprTypeAt(b.stmtArg0At(lastId)).match(TNever);
			default: false;
		};
		return previousIsNoReturn && switch statement {
			case Return(expression, _):
				switch expression {
					case NullLiteral(_): true;
					default: false;
				}
			case ReturnVoid(_): true;
			default: false;
		};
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
					if (candidate == null || element == null || !sameType(candidate, element))
						homogeneous = false;
				}
				homogeneous && element != null ? TArray(element) : null;
			case Range(_, _, _): TRange;
			case New(typeName, _, span):
				if (session.declarations.abstracts.exists(typeName)) session.declarations.resolve(NamedType(typeName),
					span);
				else session.classDecls.exists(typeName) ? TInstance(NominalKind.Class, DeclarationId.of(typeName),
					[]) : null;
			default: null;
		};

	/**
	 * The type `expression` will have, typed ahead of the expression itself. The trial typing runs in a scope of its own: a call
	 * in it must not clear the null checks the real typing of the same expression still relies on.
	 */
	public function contextualExpressionType(expression:AstExpression, scope:Scope):Null<CompilerType> {
		var known = knownExpressionType(expression);
		if (known != null)
			return known;
		var unannotated = compiler.syntax.AstPredicates.unannotatedExpression(expression);
		return switch unannotated {
			case Variable(name, _): if (name.indexOf(".") >= 0) typeExpression(expression, new Scope(scope)).type else {
					var local = localAt(unannotated, scope);
					local == null ? null : scope.typeOf(local);
				}
			case Member(_, _, _): typeExpression(expression, new Scope(scope)).type;
			case Cast(_, target, castSpan): target == null ? null : lowerType(target, castSpan);
			case CheckType(_, type, checkSpan): lowerType(type, checkSpan);
			default: null;
		};
	}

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
						if (candidate == null || element == null || !sameType(candidate, element))
							homogeneous = false;
					}
					homogeneous && element != null ? TArray(element) : null;
				}
			case KRange: TRange;
			case KNew:
				var typeName = body.strings[body.exprArg0At(cur)];
				if (session.declarations.abstracts.exists(typeName))
					session.declarations.resolve(NamedType(typeName), body.exprSpanAt(cur));
				else
					session.classDecls.exists(typeName) ? TInstance(NominalKind.Class, DeclarationId.of(typeName),
						[]) : null;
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
				if (name.indexOf(".") >= 0) {
					var trial = typeColumnarExpressionId(body, id, new Scope(scope));
					activeBuilder.exprTypeAt(trial);
				} else {
					var local = referenceBinding(name, body.exprSpanAt(cur), name, scope);
					local == null ? null : scope.typeOf(local);
				}
			case KMember:
				var trial = typeColumnarExpressionId(body, id, new Scope(scope));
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
		if (!session.signatures.exists(signatureName))
			return null;
		var signature = session.signatures.required(signatureName);
		return isGeneric(signature) ? null : functionResultType(signature, signature.span);
	}

	function resolvedCallName(name:String):String {
		var method = lexicalMethod(name);
		return method == null ? name : method.owner + "." + name;
	}

	public function lexicalMethod(name:String):Null<SemanticMethodInfo> {
		if (name.indexOf(".") >= 0 || context.lexicalOwner == null)
			return null;
		return findMethod(context.lexicalOwner, name);
	}

	function typeSwitchArrayPattern(value:AstExpression, expected:CompilerType,
			scope:Scope):Null<TypedSwitchArrayPattern> {
		return switch [value, expected] {
			case [ArrayLiteral(values, _), TArray(element)]: typeArrayPatternElements(values,
				[for (_ in values) element],
				scope);
			default: null;
		};
	}

	/** The element patterns of an array or tuple pattern, the one at each index typed as `elementTypes` gives. */
	function typeArrayPatternElements(values:Array<AstExpression>, elementTypes:Array<CompilerType>,
			scope:Scope):TypedSwitchArrayPattern {
		var elements:Array<TypedSwitchArrayElement> = [];
		for (index in 0...values.length) {
			var pattern = values[index], elementType = elementTypes[index];
			var capture = switchCapture(pattern, elementType, scope),
				elementPattern = capture == null ? pattern : capture.pattern,
				isWildcard = isSwitchCatchAll(elementPattern),
				subjectBinding = capture != null ? capture.local : isWildcard
					? null : switchSubjectBinding(elementPattern, elementType, scope),
				isCatchAll = isWildcard || capture == null && subjectBinding != null,
				enumPattern = isCatchAll ? null : typeEnumPattern(elementPattern, elementType, scope),
				typedValue:Null<TypedExpression> = null,
				constructorIndex = -1,
				bindings:Array<TypedSwitchBinding> = [],
				predicates:Array<TypedSwitchPredicate> = [];
			if (enumPattern != null) {
				typedValue = enumPattern.value;
				constructorIndex = enumPattern.index;
				bindings = enumPattern.bindings;
				predicates = enumPattern.predicates;
			} else if (!isCatchAll) {
				typedValue = requireCaseConstant(coerce(typePatternValue(elementPattern, scope, elementType),
					elementType,
					"array switch pattern", DiagnosticCode.PATTERN_OR_DEFER));
				var literal = enumLiteral(typedValue);
				if (literal != null)
					constructorIndex = literal.index;
			}
			elements.push({
				type: elementType,
				value: typedValue,
				subjectBinding: subjectBinding,
				isCatchAll: isCatchAll,
				constructorIndex: constructorIndex,
				bindings: bindings,
				predicates: predicates
			});
		}
		return {elements: elements};
	}

	/**
	 * Classifies one case of a tuple switch, `switch [a, b]`: as in Haxe, a case is `_` or an array pattern with one element
	 * per subject element, each typed as its own element. The tuple itself is no value, so no case can bind it.
	 */
	public function switchTuplePattern(value:AstExpression, elementTypes:Array<CompilerType>, caseSpan:SourceSpan,
			scope:Scope):SwitchTypingRules.SwitchCasePattern {
		var arrayPattern:Null<TypedSwitchArrayPattern> = null;
		switch value {
			case Variable("_", _):
			case ArrayLiteral(values, span):
				if (values.length != elementTypes.length)
					fail(DiagnosticCode.PATTERN_OR_DEFER,
						'Tuple pattern has ${values.length} elements, but the switch subject has ${elementTypes.length}',
						span);
				arrayPattern = typeArrayPatternElements(values, elementTypes, scope);
			case Variable(_, span), Capture(_, _, span):
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot bind matched tuple to variable, use _ instead", span);
			default:
				fail(DiagnosticCode.PATTERN_OR_DEFER,
					'Tuple switch case must be _ or an array pattern of ${elementTypes.length} elements',
					caseSpan);
		}
		return {
			value: value,
			subjectBinding: null,
			isCatchAll: arrayPattern == null,
			arrayPattern: arrayPattern,
			enumPattern: null
		};
	}

	public function switchArrayPatternKey(pattern:TypedSwitchArrayPattern):Null<String> {
		var keys:Array<String> = [];
		for (element in pattern.elements) {
			if (element.isCatchAll || element.value == null)
				return null;
			var key = switchCaseKey(element.value, element.predicates);
			if (key == null)
				return null;
			keys.push(key);
		}
		return 'array:${keys.join(",")}';
	}

	function typeEnumPattern(value:AstExpression, expected:CompilerType, scope:Scope):Null<{
		value:TypedExpression,
		enumName:String,
		index:Int,
		bindings:Array<TypedSwitchBinding>,
		predicates:Array<TypedSwitchPredicate>
	}> {
		return switch value {
			case Variable(name, span, reference):
				var info = patternConstructor(name, span, reference, expected, scope);
				if (info == null || info.params.length != 0)
					return null;
				var instanceType = enumInstance(expected) ?? TInstance(NominalKind.Enum,
					DeclarationId.of(info.enumName), []);
				{
					value:new TypedExpression(TEnumLiteral(info.enumName, info.index), instanceType, span, false, null,
						null, info.aliasName),
						enumName:info.enumName,
						index:info.index,
						bindings:[],
						predicates:[]
				};
			case Call(name, written, span, reference):
				var info = patternConstructor(name, span, reference, expected, scope);
				if (info == null)
					return null;
				var instanceType = enumInstance(expected) ?? TInstance(NominalKind.Enum,
					DeclarationId.of(info.enumName), []),
					bindings:Array<TypedSwitchBinding> = [],
					predicates:Array<TypedSwitchPredicate> = [],
					payload = constructorPayload(info, name, written, instanceType, span);
				for (index in 0...payload.length) {
					var field = payload[index];
					typePayloadPattern(field.pattern, field.type, field.abstractName, index, field.storageType, [],
						bindings,
						predicates, scope);
				}
				{
					value:new TypedExpression(TEnumLiteral(info.enumName, info.index), instanceType, span, false, null,
						null, info.aliasName),
						enumName:info.enumName,
						index:info.index,
						bindings:bindings,
						predicates:predicates
				};
			default: null;
		};
	}

	/**
	 * The payload patterns of `name(written)`, a pattern of the constructor `info` of `instanceType`: one per payload field, with
	 * the field's type, how the constructor stores it and the enum abstract whose value names match as constants there.
	 */
	function constructorPayload(info:EnumConstructorInfo, name:String, written:Array<AstExpression>,
			instanceType:CompilerType, span:SourceSpan):Array<{
				pattern:AstExpression,
				type:CompilerType,
				storageType:CompilerType,
				abstractName:Null<String>
			}> {
		var types = [
			for (parameter in info.params)
				enumParameterType(info.typeParameters, parameter, instanceType)
		];
		var patterns = VoidArguments.fill(written, types, Variable("_", span)),
			required = requiredEnumParameters(info.params);
		if (patterns.length < required || patterns.length > info.params.length)
			fail(DiagnosticCode.PATTERN_OR_DEFER,
				'Enum switch case "$name" expects $required to ${info.params.length} bindings',
				span);
		return [
			for (index in 0...patterns.length)
				{
					pattern: patterns[index],
					type: types[index],
					storageType: session.representation.enumStorageType(info.typeParameters, info.params[index],
						instanceType),
					abstractName: enumAbstractPatternName(info.params[index].type)
				}
		];
	}

	/**
	 * Types `pattern` for the value of `type` that `path` reaches from payload field `index` of the matched constructor, which
	 * stores that field as `fieldStorageType`, adding what it binds and what it requires. Constructor, array and object patterns
	 * recurse into their parts, so they nest in any order (`Group([Circle(1), Dot])`).
	 */
	function typePayloadPattern(pattern:AstExpression, type:CompilerType, abstractName:Null<String>, index:Int,
			fieldStorageType:CompilerType, path:Array<TypedSwitchStep>, bindings:Array<TypedSwitchBinding>,
			predicates:Array<TypedSwitchPredicate>, scope:Scope):Void {
		function bind(name:String, span:SourceSpan, ?temporary:compiler.syntax.Ast.TemporaryLocal):Void
			bindings.push({
				local: declarePatternName(name, type, span, scope, temporary).local,
				type: type,
				fieldStorageType: fieldStorageType,
				index: index,
				path: path
			});
		function require(value:Null<TypedExpression>, arrayLength:Int, ?nestedConstructorIndex:Int):Void
			predicates.push({
				value: value,
				arrayLength: arrayLength,
				type: type,
				fieldStorageType: fieldStorageType,
				index: index,
				path: path,
				nestedConstructorIndex: nestedConstructorIndex
			});
		function part(pattern:AstExpression, partType:CompilerType, partAbstract:Null<String>,
				step:TypedSwitchStep):Void
			typePayloadPattern(pattern, partType, partAbstract, index, fieldStorageType, path.concat([step]), bindings,
				predicates, scope);
		switch pattern {
			// `name = pattern` binds the whole value, then matches it against `pattern` as usual.
			case Capture(name, inner, span):
				bind(name, span);
				typePayloadPattern(inner, type, abstractName, index, fieldStorageType, path, bindings, predicates,
					scope);
			case Variable("_", _):
			case Variable(name, span, reference):
				var constantName = enumAbstractPatternConstant(abstractName, name),
					capture = constantName == null ? patternBindingName(name, span, reference, type, scope) : null;
				if (capture != null)
					bind(capture, span);
				else
					require(typePayloadConstant(pattern, type, constantName), -1);
			case TemporaryVariable(local, span):
				bind(local.name, span, local);
			case Call(name, written, span, reference):
				var info = patternConstructor(name, span, reference, type, scope);
				if (info == null) {
					require(typePayloadConstant(pattern, type, null), -1);
					return;
				}
				require(null, -1, info.index);
				var payload = constructorPayload(info, name, written,
					enumInstance(type) ?? TInstance(NominalKind.Enum, DeclarationId.of(info.enumName), []), span);
				for (field in 0...payload.length)
					part(payload[field].pattern, payload[field].type, payload[field].abstractName,
						EnumField(type, info.index, field, payload[field].storageType));
			case ObjectLiteral(fields, span):
				switch type {
					case TAnonymous(_, expectedFields):
						for (field in fields) {
							var expectedField = ExpressionTyper.anonymousField(expectedFields, field.name);
							if (expectedField == null)
								fail(DiagnosticCode.PATTERN_OR_DEFER,
									'Unknown anonymous field "${field.name}" in enum pattern',
									field.span);
							part(field.value, expectedField.type, null,
								ObjectField(type, field.name, expectedField.type));
						}
					default:
						fail(DiagnosticCode.PATTERN_OR_DEFER,
							"Anonymous object payload patterns require an anonymous value", span);
				}
			case ArrayLiteral(values, span):
				switch type {
					case TArray(elementType):
						var stored = path.length == 0 ? fieldStorageType : stepStorageType(path[path.length - 1]),
							elementStorage = switch stored {
								case TArray(element): element;
								default: elementType;
							};
						require(null, values.length);
						for (element in 0...values.length)
							part(values[element], elementType, null, ArrayElement(type, element, elementStorage));
					default:
						fail(DiagnosticCode.PATTERN_OR_DEFER, "Array payload pattern requires an Array value", span);
				}
			default:
				require(typePayloadConstant(pattern, type, null), -1);
		}
	}

	static function stepStorageType(step:TypedSwitchStep):CompilerType
		return switch step {
			case EnumField(_, _, _, storageType), ObjectField(_, _, storageType),
				ArrayElement(_, _, storageType): storageType;
		};

	/** A constant payload pattern of `type`: the enum abstract value `constantName` names, when given, or `value` itself. */
	function typePayloadConstant(value:AstExpression, type:CompilerType, constantName:Null<String>):TypedExpression {
		var resolvedValue = switch value {
			case Variable(_, span, reference) if (constantName != null): Variable(constantName, span, reference);
			default: value;
		};
		return requireCaseConstant(coerce(typePatternValue(resolvedValue, new Scope(), type), type,
			"enum payload pattern",
			DiagnosticCode.PATTERN_OR_DEFER));
	}

	/** Classifies one case pattern, declaring the names it binds in `scope`. */
	public function switchCasePattern(value:AstExpression, expected:CompilerType,
			scope:Scope):SwitchTypingRules.SwitchCasePattern {
		var capture = switchCapture(value, expected, scope),
			pattern = capture == null ? value : capture.pattern,
			isWildcard = isSwitchCatchAll(pattern),
			subjectBinding = capture != null ? capture.local : isWildcard ? null : switchSubjectBinding(pattern,
				expected,
				scope), // A bare name binds and matches everything; a capture binds and still matches its pattern.
			isCatchAll = isWildcard || capture == null && subjectBinding != null,
			arrayPattern = isCatchAll ? null : typeSwitchArrayPattern(pattern, expected, scope),
			enumPattern = isCatchAll || arrayPattern != null ? null : typeEnumPattern(pattern, expected, scope);
		return {
			value: pattern,
			subjectBinding: subjectBinding,
			isCatchAll: isCatchAll,
			arrayPattern: arrayPattern,
			enumPattern: enumPattern
		};
	}

	/**
	 * Declares a name a pattern binds. The pattern of `value.match(pattern)` binds none, as in Haxe: its result is a Bool, so a
	 * name it bound would be out of scope where it could be read.
	 */
	function declarePatternName(name:String, type:CompilerType, span:SourceSpan, scope:Scope,
			?temporary:compiler.syntax.Ast.TemporaryLocal):compiler.types.analysis.Scope.LocalBinding {
		rejectMatchPatternVariable(span);
		if (scope.definesHere(name))
			fail(DiagnosticCode.PATTERN_OR_DEFER, 'Variable $name is bound multiple times', span);
		var binding = scope.define(name, type, span, true, null, false, null, temporary);
		var recorded = patternNames;
		if (recorded != null)
			recorded.push({name: name, type: type, span: span, binding: binding});
		bindCell(binding, type);
		return binding;
	}

	/** Enters the switch at `span` rewritten from structure patterns, whose tuple reads the fields at `columns`, until `leave`. */
	public function enterStructureSwitch(span:SourceSpan, columns:Array<String>):Void
		context.structureSwitches.push({span: span, columns: columns});

	public function leaveStructureSwitch():Void
		context.structureSwitches.pop();

	/** The fields the tuple of the switch at `span` reads, when it was rewritten from structure patterns. */
	public function structureSwitchColumns(span:SourceSpan):Null<Array<String>> {
		for (entry in context.structureSwitches)
			if (entry.span == span)
				return entry.columns;
		return null;
	}

	/** Fails when `span`, a name a pattern binds, is in the pattern of `value.match(pattern)`. */
	public function rejectMatchPatternVariable(span:SourceSpan):Void {
		for (pattern in context.postfixMatchPatterns)
			if (pattern.file.origin == span.file.origin && pattern.start <= span.start && span.end <= pattern.end)
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Pattern variables are not allowed in .match patterns", span);
	}


	/**
	 * Fails when the body's resolver names another declaration than the scope does for the local `name`, referenced as
	 * `referenceName` at `span`. A reference the resolver did not see (syntax the typer built) is not compared.
	 */

	/** While a case's pattern is typed, the names it binds, in order (`SwitchCaseTyper`). */
	public var patternNames:Null<Array<{
		name:String,
		type:CompilerType,
		span:SourceSpan,
		binding:compiler.types.analysis.Scope.LocalBinding
	}>> = null;

	public function isAssignableTo(actual:CompilerType, expected:CompilerType):Bool
		return isAssignable(actual, expected);

	/** Declares a name a pattern binds to the enum payload at `index`. */
	/**
	 * A case written `name = pattern`: declares `name` as the matched subject and returns the pattern still to match, or null for
	 * any other case.
	 */
	function switchCapture(value:AstExpression, expected:CompilerType, scope:Scope):Null<{
		local:TypedLocal,
		pattern:AstExpression
	}> {
		return switch value {
			case Capture(name, pattern, span):
				switch pattern {
					case Capture(_, _, innerSpan): fail(DiagnosticCode.PATTERN_OR_DEFER,
						"A case value can be captured by only one name",
						innerSpan);
					default:
				}
				{
					local:declarePatternName(name, expected, span, scope).local, pattern:pattern
				};
			default: null;
		};
	}

	function switchSubjectBinding(value:AstExpression, expected:CompilerType, scope:Scope):Null<TypedLocal> {
		return switch value {
			case Variable(name, span, reference):
				var capture = patternBindingName(name, span, reference, expected, scope);
				capture == null ? null : declarePatternName(capture, expected, span, scope).local;
			// A temporary the typer put in the pattern binds, whatever its name.
			case TemporaryVariable(local, span):
				declarePatternName(local.name, expected, span, scope, local).local;
			default: null;
		}
	}

	/** Bare lowercase names bind unless the matcher finds a constructor or a compile-time constant. */
	function patternBindingName(name:String, span:SourceSpan, reference:Null<AstReference>, expected:CompilerType,
			scope:Scope):Null<String> {
		var capture = AstPredicates.patternCaptureName(name, reference);
		if (capture == null || patternConstructor(name, span, reference, expected, scope) != null
			|| expectedEnumAbstractDeclaresValue(expected, capture))
			return null;
		if (!scope.hasVisibleLocal(capture)) {
			if (isEnumAbstractValueName(name, span))
				return null;
			var owner = context.lexicalOwner,
				field = owner == null ? null : findStaticFieldNullable(owner, capture);
			if (field != null && inlineConstantResolver.resolve(field.owner, capture, span) != null)
				return null;
			if (name != capture) {
				var target = compiler.core.QualifiedName.parentOrEmpty(name);
				if (inlineConstantResolver.resolve(target, compiler.core.QualifiedName.last(name), span) != null
					|| enumAbstractPatternConstant(session.enumAbstractName(target), name) != null)
					return null;
			}
		}
		return capture;
	}

	public function typePatternValue(value:AstExpression, scope:Scope, expected:CompilerType):TypedExpression {
		try
			return typeExpression(value, scope, expected)
		catch (error:CompileError) {
			switch value {
				case Variable(name, span,
					reference) if (name.indexOf(".") < 0 && AstPredicates.patternCaptureName(name, reference) == null
					&& error.diagnostic.message == 'Unknown variable "$name"'):
					fail(error.diagnostic.code,
						'Unknown identifier : $name, pattern variables must be lower-case or with `var ` prefix', span);
				default:
			}
			throw error;
		}
	}

	/**
	 * A case value as Haxe allows one: a constant (an inline one folded), an enum constructor or `null`. Any other value is
	 * compared in a guard, `case v if (v == value)`, which says the comparison is the case's.
	 */
	public function requireCaseConstant(value:TypedExpression):TypedExpression {
		if (constantPatternKey(value) == null)
			fail(DiagnosticCode.PATTERN_OR_DEFER,
				'A case value is a constant, an enum constructor or null; compare any other value in a guard ("case v if (v == value)")',
				value.span);
		return value;
	}

	/**
	 * The enum constructor a case pattern names, resolved as Haxe's matcher resolves it: a bare name is first looked up
	 * among the constructors of the enum the subject holds, so it wins over a constructor of the same name in another
	 * enum; otherwise the name resolves as in any expression, where a local or a static field shadows a constructor.
	 * Null when the name is no enum constructor. A constructor whose enum the subject cannot hold is an error, as in
	 * Haxe, rather than a pattern matching by constructor index.
	 */
	function patternConstructor(name:String, span:SourceSpan, reference:Null<AstReference>, expected:CompilerType,
			scope:Scope):Null<EnumConstructorInfo> {
		var expectedEnum = enumName(expected);
		if (reference != null && reference.isBare) {
			var sourceName = reference.written ?? name;
			if (expectedEnum != null) {
				var own = enumCaseInfo(expectedEnum + "." + lastPathSegment(sourceName));
				if (own != null)
					return own;
			}
			// Likewise a value of the enum abstract the subject holds wins; it is then matched as a constant.
			if (expectedEnumAbstractDeclaresValue(expected, lastPathSegment(sourceName)))
				return null;
			var owner = context.lexicalOwner;
			if (scope.hasVisibleLocal(sourceName) || owner != null
				&& findStaticFieldNullable(owner, sourceName) != null)
				return null;
		}
		var info = name.indexOf(".") >= 0 ? enumCaseInfo(name) : fileEnumCaseInfo(name, span);
		if (info != null && info.enumName != expectedEnum) {
			var found:CompilerType = TInstance(NominalKind.Enum, DeclarationId.of(info.enumName), []),
				foundName = compiler.semantic.SemanticSignature.display(found),
				expectedName = compiler.semantic.SemanticSignature.display(expected),
				constructorName = lastPathSegment(name);
			if (!isAssignable(found, expected))
				fail(DiagnosticCode.PATTERN_OR_DEFER,
					'$foundName should be $expectedName: the case pattern names constructor "$constructorName" of $foundName, but the value matched is $expectedName',
					span);
			// Haxe matches a constructor against a Dynamic value too; here only a value known to be of an enum can be matched.
			fail(DiagnosticCode.PATTERN_OR_DEFER,
				'Constructor "$constructorName" of $foundName cannot be matched against a value of type $expectedName; give the matched value its enum type',
				span);
		}
		return info;
	}

	/** The constructor a bare name picks out among the enums declared in the file it is written in. */
	function fileEnumCaseInfo(name:String, span:SourceSpan):Null<EnumConstructorInfo> {
		for (entry in session.enumsInFile(span.file.path))
			for (index in 0...entry.declaration.cases.length) {
				var enumCase = entry.declaration.cases[index];
				if (enumCase.name == name)
					return {
						enumName: entry.name,
						index: index,
						params: enumCase.params,
						typeParameters: entry.declaration.typeParameters
					};
			}
		return null;
	}

	function expectedEnumAbstractDeclaresValue(expected:CompilerType, valueName:String):Bool {
		var declaration = switch expected {
			case TAbstract(name, _, _) | TNullable(TAbstract(name, _, _)): session.enumAbstractDecls.get(name.name);
			default: null;
		};
		if (declaration != null)
			for (value in declaration.values)
				if (value.name == valueName)
					return true;
		return false;
	}

	/** Whether the bare `name` is a value of an enum abstract visible without a qualifier where `span` is (`findBareEnumAbstract`). */
	function isEnumAbstractValueName(name:String, span:SourceSpan):Bool
		return findBareEnumAbstract(name, span) != null;

	static function isSwitchCatchAll(value:AstExpression):Bool
		return switch value {
			case Variable(name, _): name == "_";
			default: false;
		};

	/** The enum abstract a payload of `type` holds, `Null<Kind>` included, whose value names a pattern matches as constants. */
	function enumAbstractPatternName(type:AstType):Null<String>
		return switch type {
			case NullableType(inner): enumAbstractPatternName(inner);
			case NamedType(name), AppliedType(name, _): session.enumAbstractName(name);
			default: null;
		};

	function enumAbstractPatternConstant(abstractName:Null<String>, name:String):Null<String> {
		if (abstractName == null)
			return null;
		var declaration = session.enumAbstractDecls.get(abstractName);
		if (declaration == null)
			return null;
		var memberName = lastPathSegment(name);
		for (value in declaration.values)
			if (value.name == memberName)
				return abstractName + "." + memberName;
		return null;
	}

	function enumPatternKey(name:String, index:Int, predicates:Array<TypedSwitchPredicate>):String {
		if (predicates.length == 0)
			return 'enum:$name:$index';
		var keys = [
			for (predicate in predicates)
				'${predicate.index}:${switchPredicateKey(predicate)}'
		];
		return 'enum:$name:$index:${keys.join(",")}';
	}

	function switchPredicateKey(predicate:TypedSwitchPredicate):String {
		var path = [for (step in predicate.path)
			switch step {
				case EnumField(_, constructorIndex, fieldIndex, _): '$constructorIndex.$fieldIndex';
				case ObjectField(_, name, _): '.$name';
				case ArrayElement(_, index, _): '[$index]';
			}].join("/");
		var constraint = if (predicate.nestedConstructorIndex != null) 'enum:${predicate.nestedConstructorIndex}'
			else if (predicate.arrayLength >= 0)
			'array-length:${predicate.arrayLength}' else {
				var value = predicate.value;
				if (value == null)
					throw new InternalError("Equality payload predicate has no value");
				Std.string(constantPatternKey(value));
			};
		return path.length == 0 ? constraint : 'path:$path:$constraint';
	}

	public function switchCaseKey(value:TypedExpression, predicates:Array<TypedSwitchPredicate>):Null<String>
		return switch value.expression {
			case TIntLiteral(v): 'int:$v';
			case TStringLiteral(v): 'string:$v';
			case TBoolLiteral(v): 'bool:$v';
			case TEnumLiteral(name, index): enumPatternKey(name, index, predicates);
			case TNullLiteral: "null";
			case TNullableWrap(inner), TCast(inner), TAbiCast(inner),
				TParameterConversion(inner, _): switchCaseKey(inner, predicates);
			default: null;
		};

	public static function enumLiteral(value:TypedExpression):Null<{name:String, index:Int}>
		return switch value.expression {
			case TEnumLiteral(name, index): {name: name, index: index};
			case TNullableWrap(inner), TCast(inner), TAbiCast(inner),
				TParameterConversion(inner, _): enumLiteral(inner);
			default: null;
		};

	function constantPatternKey(value:TypedExpression):Null<String>
		return switch value.expression {
			case TIntLiteral(v): 'int:$v';
			case TInt64Literal(high, low): 'int64:$high:$low';
			case TFloatLiteral(v): 'float:$v';
			case TIntToFloat(inner): switch inner.expression {
					case TIntLiteral(v): 'float:$v';
					default: null;
				};
			case TBoolLiteral(v): 'bool:$v';
			case TStringLiteral(v): 'string:$v';
			case TEnumLiteral(name, index): 'enum:$name:$index';
			case TNullLiteral: "null";
			case TNullableWrap(inner): constantPatternKey(inner);
			case TCast(inner), TAbiCast(inner), TParameterConversion(inner, _): constantPatternKey(inner);
			default: null;
		};

	public function typeExpression(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExpression
		return expressionTyper.typeExpression(expression, scope, expectedType, inferDynamicLambdaResult);

	public function typeExpressionId(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId
		return expressionTyper.typeExpressionId(expression, scope, expectedType, inferDynamicLambdaResult);

	public function typeColumnarExpressionId(body:AstBody, id:AstExprId, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId
		return expressionTyper.typeColumnarExpressionId(body, id, scope, expectedType, inferDynamicLambdaResult);

	/** Dotted assignment syntax carries the statement span; each receiver still needs its own source range. */
	@:allow(compiler.types.typing.CallResolver)
	@:allow(compiler.types.typing.StatementTyper)
	static function referencePrefixSpan(name:String, span:SourceSpan):SourceSpan {
		var size = span.file.utf8LengthAt(span.start, name);
		if (size < 0 || span.start + size > span.end)
			return span;
		return span.start + size == span.end ? span : new SourceSpan(span.file, span.start, span.start + size);
	}

	/**
	 * The binding a read of `name` at `span` refers to: the resolution's declaration there (none: not a local), or the
	 * receiver for `this`. `referenceName` is the name as the resolution saw it, when the typer reads it under another.
	 */
	public function referenceBinding(referenceName:String, referenceSpan:SourceSpan, name:String,
			scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding> {
		if (name == "this")
			return scope.receiverBinding();
		if (name.indexOf(".") >= 0)
			return null;
		var resolution = context.resolution;
		if (resolution == null)
			throw new InternalError('"$referenceName" is read in ${context.name}, which has no resolution',
				referenceSpan);
		// Every local the resolution has not seen is in syntax the typer built, which reads locals as temporaries or by their
		// declaration: a name it has not seen is a function, field or type.
		var declaration = resolution.declarationAt(referenceSpan.start, referenceName);
		return declaration == BindingWalker.NONE || declaration == compiler.types.analysis.BodyResolution.UNSEEN ? null
			: scope.bindingOf(declaration);
	}

	/** The local `expression` reads, when it is one: a variable the resolution resolves, a temporary or a declared local. */
	public function localAt(expression:AstExpression, scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>
		return switch expression {
			case Variable(name, span): referenceBinding(name, span, name, scope);
			case TemporaryVariable(local, _): scope.bindingOfTemporary(local);
			case DeclaredVariable(_, declaration, _): scope.bindingOf(declaration);
			default: null;
		};

	/** A read of a temporary or of a source local named by its declaration, from syntax the typer built. */
	public function typeBoundVariable(binding:Null<compiler.types.analysis.Scope.LocalBinding>, name:String,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		if (binding == null)
			throw new InternalError('Generated syntax reads "$name" before its declaration', span);
		return typeVariableExpression(name, span, null, scope, expectedType, binding);
	}

	public function typeBoundVariableId(binding:Null<compiler.types.analysis.Scope.LocalBinding>, name:String,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId {
		if (binding == null)
			throw new InternalError('Generated syntax reads "$name" before its declaration', span);
		return typeVariableExpressionId(name, span, null, scope, expectedType, binding);
	}

	public function typeVariableExpressionId(name:String, span:SourceSpan, reference:Null<AstReference>, scope:Scope,
			expectedType:Null<CompilerType>, ?bound:compiler.types.analysis.Scope.LocalBinding,
			rawGeneric:Bool = false, receiver:Bool = false):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var referenceName = name, referenceSpan = span;
		var sourceName = AstReference.bareName(reference),
			owner = context.lexicalOwner,
			thisType = scope.receiverType();
		var asAbstract = name == "abstract" && bound == null && owner != null
			&& session.declarations.abstracts.exists(owner) && scope.receiverBinding() != null;
		var resolvedName = asAbstract ? "this" : name;
		if (resolvedName != "this"
			&& sourceName != null
			&& sourceName.indexOf(".") < 0
			&& owner != null
			&& (findStaticFieldNullable(owner, sourceName) != null
			|| thisType != null
			&& findFieldType(thisType, sourceName) != null
			|| lexicalMethod(sourceName) != null))
			resolvedName = sourceName;
		var prefixSpan = referencePrefixSpan(resolvedName, span);
		if (resolvedName == "this" && context.memberInitializer)
			fail(DiagnosticCode.NAME_OR_MEMBER, "Cannot access this or other member field in variable initialization",
				prefixSpan);
		var binding = bound != null ? bound : referenceBinding(referenceName, referenceSpan, resolvedName, scope);
		var type = binding == null ? null : scope.typeOf(binding);
		if (type != null && session.monomorphs.active())
			type = compiler.types.Monomorphs.resolve(type);
		if (binding != null && type != null) {
			var called = binding.localFunction;
			var captured = scope.isCaptured(binding);
			if ((called == null || (called.isInline != true && called.generic == null))
				&& binding.keyPathConstant == null
				&& !type.match(TNull)
				&& scope.mapKeySourceOf(binding) == null
				&& !captured
				&& context.storage.cell(binding.local) == null
				&& !(resolvedName == "this" && !asAbstract && owner != null
				&& session.declarations.abstracts.exists(owner))) {
				if (!scope.privateMapUseIsKnownFor(binding, prefixSpan))
					fail(DiagnosticCode.INTERNAL_ANALYSIS,
						'Internal compiler error: "$resolvedName" was analysed as a map nothing else can reach, but this use was not seen by that analysis',
						prefixSpan);
				if (!scope.isAssignedBinding(binding))
					fail(DiagnosticCode.DEFINITE_ASSIGNMENT, 'Local "$resolvedName" may be used before assignment',
						prefixSpan);
				return b.emitLocal(resolvedName == "this" ? TypedLocal.RECEIVER : binding.local, type, prefixSpan);
			}
		}
		// Fast path 0: Own-class `this.field` and own-class static field reads (bare identifier inside a class).
		if (binding == null && bound == null && resolvedName.indexOf(".") < 0) {
			if (thisType != null && !thisType.match(TNullable(_))) {
				switch thisType {
					case TInstance(NominalKind.Class, className, args)
						if (args.length == 0 && PlatformAbi.field(thisType, resolvedName) == null
						&& DynamicMethods.declaration(session, className.name, resolvedName, false) == null
						&& ClassProperties.instanceField(session, thisType, resolvedName) == null):
						var fieldType = findFieldType(thisType, resolvedName);
						if (fieldType != null && isFastIdentityType(fieldType)) {
							var recvId = b.emitLocal(TypedLocal.RECEIVER, thisType, prefixSpan);
							var isStable = isFinalInstanceField(thisType, resolvedName);
							var fieldId = b.emitField(recvId, resolvedName, fieldType, prefixSpan, isStable);
							var refined = scope.resolveAccessId(b, fieldId);
							if (refined == null || sameType(fieldType, refined))
								return fieldId;
							if (refined.match(TNull) && fieldType.match(TNullable(_)))
								return b.emitNullableWrapId(b.emitNullLiteral(TNull, prefixSpan), fieldType,
									prefixSpan);
							return b.emitCastId(fieldId, refined, prefixSpan);
						}
					default:
				}
			}
			if (owner != null && !session.enumAbstractDecls.exists(owner) && !session.enumDecls.exists(owner)
				&& DynamicMethods.declaration(session, owner, resolvedName, true) == null) {
				var ownStatic = findStaticFieldNullable(owner, resolvedName);
				if (ownStatic != null && isFastIdentityType(ownStatic.type)) {
					var ownerDecl = session.classDecls.get(ownStatic.owner);
					var isPlain = false;
					if (ownerDecl != null)
						for (f in ownerDecl.fields)
							if (f.isStatic && f.name == resolvedName) {
								isPlain = f.readAccess == null && !f.isInline;
								break;
							}
					if (isPlain) {
						var sfId = b.emitStaticField(ownStatic.owner, resolvedName, ownStatic.type, prefixSpan);
						var refined = scope.resolveAccessId(b, sfId);
						if (refined == null || sameType(ownStatic.type, refined))
							return sfId;
						if (refined.match(TNull) && ownStatic.type.match(TNullable(_)))
							return b.emitNullableWrapId(b.emitNullLiteral(TNull, prefixSpan), ownStatic.type,
								prefixSpan);
						return b.emitCastId(sfId, refined, prefixSpan);
					}
				}
			}
		}
		if (binding == null && bound == null && expectedType == null) {
			var staticName = session.staticReference(resolvedName);
			if (staticName.indexOf(".") >= 0 && !session.signatures.exists(staticName)
				&& !session.externals.exists(staticName)) {
				var abstractName = session.enumAbstractName(staticName);
				if (abstractName != null) {
					if (receiver)
						return b.emitClassRef(abstractName,
							TypeValues.classType(TInstance(NominalKind.Class, DeclarationId.of(abstractName), [])),
							prefixSpan);
				} else if (session.classDecls.exists(staticName)
					&& (receiver || RuntimeTypes.coreType(staticName) == null)) {
					return b.emitClassRef(staticName,
						TypeValues.classType(TInstance(NominalKind.Class, DeclarationId.of(staticName), [])),
						prefixSpan);
				} else if (session.enumDecls.exists(staticName)) {
					return b.emitClassRef(staticName,
						TAbstract(DeclarationId.of(StdlibNames.ENUM),
						[TInstance(NominalKind.Enum, DeclarationId.of(staticName), [])],
						TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR), [])),
						prefixSpan);
				}
			}
		}
		return b.encodeExpr(typeVariableExpression(name, span, reference, scope, expectedType, bound, rawGeneric,
			receiver));
	}

	/**
	 * `object` typed as a member's receiver (`object.member`, `object.method()`): there an abstract's name stands for its
	 * statics, which it does nowhere else.
	 */
	public function typeReceiver(object:AstExpression, scope:Scope):TypedExpression
		return switch object {
			case Variable(name, span, reference): typeVariableExpression(name, span, reference, scope, null, null,
				false, true);
			default: typeExpression(object, scope);
		};

	public function typeReceiverId(object:AstExpression, scope:Scope):compiler.types.TypedBody.TypedExprId
		return switch object {
			case Variable(name, span, reference): typeVariableExpressionId(name, span, reference, scope, null, null,
				false, true);
			default: typeExpressionId(object, scope);
		};

	public function typeColumnarReceiverId(body:AstBody, id:AstExprId,
			scope:Scope):compiler.types.TypedBody.TypedExprId
		return body.exprKindAt(id) == KVariable ? typeVariableExpressionId(body.strings[body.exprArg0At(id)],
			body.exprSpanAt(id), body.decodeReference(body.exprArg1At(id)), scope, null, null, false,
			true) : typeColumnarExpressionId(body, id, scope);

	/**
	 * `name` written as an expression. A class, interface or enum name is its type value (`TypeValues`); an abstract's name is
	 * only a `receiver` of its statics, as an abstract has no runtime type to be a value of.
	 */
	public function typeVariableExpression(name:String, span:SourceSpan, reference:Null<AstReference>, scope:Scope,
			expectedType:Null<CompilerType>, ?bound:compiler.types.analysis.Scope.LocalBinding,
			rawGeneric:Bool = false, receiver:Bool = false):TypedExpression {
		var referenceName = name, referenceSpan = span;
		// Canonical module names are fallbacks: a source-level member takes precedence, including an inherited one.
		var sourceName = AstReference.bareName(reference),
			owner = context.lexicalOwner,
			thisType = scope.receiverType();
		// In an abstract's instance method `abstract` is `this` as a value of the abstract, as in Haxe.
		var asAbstract = name == "abstract" && bound == null && owner != null
			&& session.declarations.abstracts.exists(owner) && scope.receiverBinding() != null;
		if (asAbstract)
			name = "this";
		if (name != "this"
			&& sourceName != null
			&& sourceName.indexOf(".") < 0
			&& owner != null
			&& (findStaticFieldNullable(owner, sourceName) != null
			|| thisType != null
			&& findFieldType(thisType, sourceName) != null
			|| lexicalMethod(sourceName) != null))
			name = sourceName;
		span = referencePrefixSpan(name, span);
		// Haxe checks an instance field's typed initializer for `this`, which a member read through it is too.
		if (name == "this" && context.memberInitializer)
			fail(DiagnosticCode.NAME_OR_MEMBER, "Cannot access this or other member field in variable initialization",
				span);
		var binding = bound != null ? bound : referenceBinding(referenceName, referenceSpan, name, scope);
		var type = binding == null ? null : scope.typeOf(binding);
		// A local whose type a use has since fixed reads as that type.
		if (type != null && session.monomorphs.active())
			type = compiler.types.Monomorphs.resolve(type);
		return if (binding != null && type != null) {
			var called = binding.localFunction;
			if (called != null && called.isInline == true)
				fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Cannot create closure on inline closure", span);
			if (!scope.privateMapUseIsKnownFor(binding, span))
				fail(DiagnosticCode.INTERNAL_ANALYSIS,
					'Internal compiler error: "$name" was analysed as a map nothing else can reach, but this use was not seen by that analysis',
					span);
			if (!scope.isAssignedBinding(binding))
				fail(DiagnosticCode.DEFINITE_ASSIGNMENT, 'Local "$name" may be used before assignment', span);
			var pathConstant = binding.keyPathConstant;
			if (pathConstant != null)
				return new TypedExpression(TCall(pathConstant, []), type, span);
			// A local proven null has no value of its own to read; the null itself has no ABI cast from the local's storage.
			if ((switch (type) {
				case TNull: true;
				default: false;
			})) {
				var declared = scope.declaredTypeOf(binding);
				if (declared != null)
					switch declared {
						case TNullable(_): return new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral,
							TNull, span)), declared, span);
						default:
					}
			}
			// A local or capture in a cell reads as its declared type, which is what the cell holds.
			var captured = scope.isCaptured(binding);
			var value = new TypedExpression(captured
				? TCaptured(name) : TLocal(name == "this" ? TypedLocal.RECEIVER : binding.local),
				type, span, false, scope.mapKeySourceOf(binding), captured
				|| context.storage.cell(binding.local) != null ? scope.declaredTypeOf(binding) : null);
			// An abstract's implementation reads `this` as its underlying value.
			// Keep the nominal receiver in scope for calls to its own methods.
			// A raw-value enum's `this` is the enum value, as in any enum; rawValue reaches the code.
			if (name == "this" && !asAbstract && context.lexicalOwner != null
				&& session.declarations.abstracts.exists(context.lexicalOwner)
				&& session.declarations.abstracts.get(context.lexicalOwner).isRawEnum != true)
				switch type {
					case TAbstract(_, _, representation):
						value = session.representation.boundaryCast(value, representation);
					default:
				}
			var generic = called == null ? null : called.generic;
			generic == null || rawGeneric ? value : callResolver.instantiateLocalValue(generic, value, expectedType);
		} else {
			name = session.staticReference(name);
			var owner = context.lexicalOwner;
			if (owner != null && name.indexOf(".") < 0) {
				var ownStatic = findStaticFieldNullable(owner, name);
				if (ownStatic != null) {
					var inlineValue = inlineStaticFieldExpression(ownStatic.owner, name, span);
					return inlineValue == null ? staticFieldValue(ownStatic.owner, name, ownStatic.type, span,
						scope) : inlineValue;
				}
				var thisType = scope.receiverType();
				if (thisType != null
					&& (findFieldType(thisType, name) != null || enumConstantOwner(thisType, name) != null))
					return typedMemberWithFlow(implicitReceiver(span, scope), name, span, scope);
			}
			var isBare = reference != null && reference.isBare,
				enumLiteral = isBare ? expectedEnumLiteral(name, expectedType, span) : null;
			if (enumLiteral != null)
				return enumLiteral;
			// A value of the enum abstract that is expected here outranks a class of the same name, as a
			// value of an expected enum does above; the class stays reachable wherever no value is expected.
			var abstractValue = isBare ? expectedEnumAbstractValue(name, expectedType,
				span) : null;
			if (abstractValue != null)
				return abstractValue;
			var inferredEnumLiteral = uniqueEnumLiteral(name, span);
			if (inferredEnumLiteral != null)
				return inferredEnumLiteral;
			var localMethod = lexicalMethod(name);
			if (localMethod != null && !localMethod.isStatic)
				return typeMember(Variable("this", span), name, span, scope);
			var functionName = localMethod == null ? name : localMethod.owner + "." + name;
			var expectedFunction = expectedFunctionType(expectedType);
			var fn:Null<AstFunction>, abstractName:Null<String>;
			if (name == StdlibNames.REFLECT_COMPARE
				&& expectedFunction != null
				&& expectedFunction.arguments.length == 2
				&& sameType(expectedFunction.arguments[0], TString)
				&& sameType(expectedFunction.arguments[1], TString)
				&& sameType(expectedFunction.result, TInt))
				new TypedExpression(TFunctionRef("__string_compare_full"), TFunction([TString, TString], TInt, []),
					span);
			else if ((fn = session.signatures.get(functionName)) != null) {
				var methodInfo = session.methodInfoOf(functionName);
				if (fn.isExtern == true && CallResolver.expandsEachCall(functionName))
					fail(DiagnosticCode.VALUE_CONVERSION,
						'"$functionName" is expanded by the compiler at each call and has no function value; call it in a lambda',
						span);
				// A static method value of a class or abstract (`C.m`); a module function has no method info.
				if (methodInfo == null && fn.visibility.isInternal())
					compiler.types.InternalAccess.require(session.declarations.sourcePackages, functionName, fn.span,
						span);
				if (methodInfo != null) {
					var member = compiler.core.QualifiedName.last(functionName);
					MemberAccess.method(session, methodInfo.owner, member, span);
					if (fn.isDynamic == true) {
						var type = DynamicMethods.functionType(session, fn, DynamicMethods.eraseParameters(fn, [])),
							value = new TypedExpression(TStaticField(DynamicMethods.staticOwner(session,
								methodInfo.owner), member), type, span);
						return DynamicMethods.methodValue(session, value, fn, []);
					}
				}
				var types = argumentTypesOf(fn);
				// A function value is the dispatch entry when the function has one: a call through it may omit an argument.
				new TypedExpression(TFunctionRef(DefaultArguments.hasDispatchEntry(fn.arguments, types,
					session.relations) ? DefaultArguments.dispatchName(functionName) : functionName),
					dispatchFunctionType(fn, types, functionResultType(fn, fn.span)), span);
			}
				else if (session.externals.exists(name)) {
				var external = session.externals.get(name);
				new TypedExpression(TFunctionRef(name), TFunction(external.arguments, external.result, []), span);
			} else if ((abstractName = session.enumAbstractName(name)) != null) {
				if (!receiver)
					RuntimeTypes.rejectAbstract(abstractName, span);
				TypeValues.classReference(abstractName, span);
			} else if (!receiver && RuntimeTypes.coreType(name) != null)
				RuntimeTypes.coreValue(name, span);
			else if (session.classDecls.exists(name) || PlatformAbi.isType(name))
				TypeValues.classReference(name, span);
			else if (session.enumDecls.exists(name))
				TypeValues.enumReference(name, span);
			else if (session.interfaceDecls.exists(name))
				TypeValues.interfaceReference(name, span);
			else if (name == "String")
				TypeValues.stringReference(span);
			else if (session.classDecls.exists(TypeStatics.storageName(name))) {
				// An abstract's statics, read through it (`Counter.count`), are its storage class's.
				if (!receiver)
					RuntimeTypes.rejectAbstract(name, span);
				var storage = TypeStatics.storageName(name);
				TypeValues.classReference(storage, span);
			} else {
				var owner = context.lexicalOwner,
					staticField:Null<{owner:String, type:CompilerType}> = null;
				if (owner != null)
					staticField = findStaticFieldNullable(owner, name);
				if (staticField != null) {
					var inlineValue = inlineStaticFieldExpression(staticField.owner, name, span);
					return inlineValue == null ? staticFieldValue(staticField.owner, name, staticField.type, span,
						scope) : inlineValue;
				}
				var dot = name.indexOf(".");
				if (dot <= 0) {
					var expectedEnumName = enumName(expectedType);
					if (expectedEnumName != null && session.enumDecls.exists(expectedEnumName)) {
						var expectedEnum = session.enumDecls.get(expectedEnumName);
						for (index in 0...expectedEnum.cases.length) {
							var enumCase = expectedEnum.cases[index];
							if (enumCase.name == name && enumCase.params.length == 0) {
								return new TypedExpression(TEnumLiteral(expectedEnum.name, index),
									enumLiteralType(expectedEnum, expectedType, span), span);
							}
						}
					}
					var expectedAbstractName = switch expectedType {
						case TAbstract(declaration, _, _): declaration.name;
						default: null;
					};
					var expectedAbstract = expectedAbstractName == null
						? null : session.enumAbstractDecls.get(expectedAbstractName);
					if (expectedAbstract == null && expectedAbstractName != null
						&& !session.declarations.abstracts.has(expectedAbstractName))
						for (candidateName => candidate in session.enumAbstractDecls.readAll())
							if (lastPathSegment(candidateName) == lastPathSegment(expectedAbstractName)) {
								expectedAbstract = candidate;
								break;
							}
					if (expectedAbstract != null) {
						for (value in expectedAbstract.values)
							if (value.name == name)
								return EnumAbstractValues.typed(this, expectedAbstract, value, span);
					}
					// Without an expected type, resolve a uniquely visible constant.
					var unqualifiedAbstract = findBareEnumAbstract(name, span);
					if (unqualifiedAbstract != null)
						for (value in unqualifiedAbstract.values)
							if (value.name == name)
								return EnumAbstractValues.typed(this, unqualifiedAbstract, value, span);
					var payloadCase = namedPayloadCase(name, expectedType, span);
					if (payloadCase != null)
						return enumConstructorFunction(payloadCase.enumName, payloadCase.enumName, payloadCase.index,
							expectedType, span, reference, scope);
					var thisType = scope.receiverType(),
						field = thisType == null ? null : findFieldType(thisType, name);
					if (field == null && session.declarations.aliases.exists(name)) {
						if (session.declarations.isPlaceholderAlias(name))
							return new TypedExpression(TNullLiteral, TDynamic, span);
						return RuntimeTypes.aliasValue(session, name, span);
					}
					if (field == null) {
						// A sized scalar names a type with no runtime type (ADR 0024), not a missing variable.
						if (compiler.ffi.NativeLayout.scalarTag(name) != null)
							throw RuntimeTypes.scalarError(name, span);
						var unknown = Diagnostic.unresolved(DiagnosticCode.NAME_OR_MEMBER,
							UnresolvedNameKind.WantedVariable,
							name, span);
						// An editor's analysis types a name there is not as Dynamic, so the rest of the body is typed.
						if (session.declarations.tolerate(unknown))
							return new TypedExpression(TNullLiteral, TDynamic, span);
						throw new CompileError(unknown);
					}
					typedMemberWithFlow(implicitReceiver(span, scope), name, span, scope);
				} else {
					var parts = splitPath(name),
						objectName = parts[0],
						_ = parts[1],
						enumName = leadingParts(name, parts, parts.length - 1),
						enumCaseName = parts[parts.length - 1];
					// The canonical program names a built-in type's static by its module's member (`Int.MAX`).
					if (parts.length == 2 && compiler.runtime.BuiltinMethods.isType(objectName)
						&& !scope.hasVisibleLocal(objectName))
						throw CallResolver.missingBuiltinStatic(objectName, enumCaseName, span);
					var enumAbstractName = session.enumAbstractName(enumName);
					if (enumAbstractName != null) {
						var enumAbstract = session.enumAbstractDecls.required(enumAbstractName);
						for (value in enumAbstract.values)
							if (value.name == enumCaseName)
								return EnumAbstractValues.typed(this, enumAbstract, value, span);
					}
					var qualifiedEnum = session.declarations.enumQualifierType(enumName),
						resolvedEnumName = BodyTyper.enumName(qualifiedEnum),
						qualifierName = enumName,
						isEnumAlias = resolvedEnumName != null && resolvedEnumName != enumName;
					// A name that is no case of an enum with statics is one of them, read below through its storage class.
					if (resolvedEnumName != null && !enumDeclaresCase(resolvedEnumName, enumCaseName)
						&& session.classDecls.exists(TypeStatics.storageName(resolvedEnumName)))
						resolvedEnumName = null;
					if (resolvedEnumName != null) {
						enumName = resolvedEnumName;
						var enumDecl = session.enumConstructorDeclaration(enumName, enumCaseName);
						var index = -1;
						for (i in 0...enumDecl.cases.length)
							if (enumDecl.cases[i].name == enumCaseName)
								index = i;
						if (index < 0)
							fail(DiagnosticCode.NAME_OR_MEMBER, 'Unknown enum case "$name"', span);
						if (enumDecl.cases[index].params.length > 0)
							return enumConstructorFunction(isEnumAlias ? qualifierName : enumName, enumName, index,
								expectedType, span, reference, scope);
						var literalType:CompilerType = isEnumAlias ? qualifiedEnum : enumLiteralType(enumDecl,
							expectedType,
							span);
						return new TypedExpression(TEnumLiteral(enumName, index), literalType, span, false, null, null,
							isEnumAlias ? qualifierName : null);
					}
					// A member of an enum's case (`Fill.None.layers`): the case, then the rest as its members.
					var caseEnd = parts.length - 1;
					while (caseEnd >= 2) {
						var caseEnum =
							BodyTyper.enumName(session.declarations.enumQualifierType(leadingParts(name, parts,
							caseEnd - 1))),
							caseName = parts[caseEnd - 1];
						if (caseEnum != null && enumDeclaresCase(caseEnum, caseName)) {
							var caseReference = leadingParts(name, parts, caseEnd),
								value = typeExpression(Variable(caseReference,
									referencePrefixSpan(caseReference, span), reference), scope);
							for (index in caseEnd...parts.length)
								value = typedMemberWithFlow(value, parts[index],
									referencePrefixSpan(leadingParts(name, parts, index + 1), span), scope);
							return value;
						}
						caseEnd--;
					}
					if (session.declarations.isPlaceholderAlias(name))
						return new TypedExpression(TNullLiteral, TDynamic, span);
					var classEnd = parts.length - 1;
					while (classEnd > 0) {
						var className = leadingParts(name, parts, classEnd);
						if (session.declarations.isPlaceholderAlias(className)) {
							var object = new TypedExpression(TNullLiteral, TDynamic,
								referencePrefixSpan(className, span));
							for (index in classEnd...parts.length)
								object = memberOrExtension(object, parts[index],
									referencePrefixSpan(leadingParts(name, parts, index + 1), span), scope);
							return object;
						}
						var abstractName = session.enumAbstractName(className);
						if (abstractName != null)
							className = abstractName;
						else if (session.classDecls.exists(TypeStatics.storageName(className)))
							className = TypeStatics.storageName(className);
						if (session.classDecls.exists(className) || abstractName != null
							|| PlatformAbi.isType(className)) {
							var classObject = TypeValues.classReference(className, span);
							for (index in classEnd...parts.length)
								classObject = typedMemberWithFlow(classObject, parts[index],
									referencePrefixSpan(leadingParts(name, parts, index + 1), span),
									scope);
							return classObject;
						}
						var leftOut = session.declarations.leftOutDeclaration(className);
						if (leftOut != null)
							fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut),
								referencePrefixSpan(leadingParts(name, parts, classEnd), span));
						classEnd--;
					}
					var object = typeReceiver(Variable(objectName, span, reference), scope);
					for (index in 1...parts.length)
						object = memberOrExtension(object, parts[index],
							referencePrefixSpan(leadingParts(name, parts, index + 1), span), scope);
					object;
				}
			}
		};
	}

	/**
	 * The enum that declares the per-case constant `name`, when `type` is that enum's: a read of the constant's getter, so code
	 * that names it is typed again when the constant changes.
	 */
	function enumConstantOwner(type:CompilerType, name:String):Null<String> {
		return switch type {
			case TInstance(NominalKind.Enum, owner, _):
				var declaration = session.enumDecls.header(owner.name);
				if (declaration == null || declaration.constants == null)
					return null;
				session.readMember(FactAspect.Signature, owner.name, EnumConstants.getterName(name));
				EnumConstants.declared(declaration, name) == null ? null : owner.name;
			default: null;
		};
	}

	/** Whether the enum declares the case `caseName`: a read of that case alone, as naming it is. */
	function enumDeclaresCase(enumName:String, caseName:String):Bool {
		for (constructor in session.enumConstructorDeclaration(enumName, caseName).cases)
			if (constructor.name == caseName)
				return true;
		return false;
	}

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

	static function declaresUntyped(statements:Array<AstStatement>, name:String):Bool {
		for (statement in statements)
			switch statement {
				case UninitializedDeclaration(declared, InferredType, _, _) if (declared == name):
					return true;
				default:
			}
		return false;
	}

	public function typeBlockExpression(statements:Array<AstStatement>, result:AstExpression, span:SourceSpan,
			scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		// Result annotations are represented by a parser-generated local binding.
		// Fill only omitted parameter types from the surrounding function context;
		// keep the explicit result so an incompatible annotation is still rejected.
		var expression = BlockExpression(statements, result, span);
		var literal = LambdaSyntax.annotated(expression);
		if (literal != null && expectedType != null)
			switch statements[0] {
				case VarDeclaration(_, FunctionType(parameters, resultType, flags), _, _, _):
					switch expectedType {
						case TFunction(expectedParameters,
							expectedResult, _) if (parameters.length == expectedParameters.length):
							var resolved = [for (index in 0...parameters.length)
								switch parameters[index] {
									case InferredType:
										expectedParameters[index];
									case NullableType(InferredType):
										switch expectedParameters[index] {
											case TNullable(_): expectedParameters[index];
											default: TNullable(expectedParameters[index]);
										}
									default:
										session.declarations.resolve(parameters[index], span,
											context.typeSubstitutions);
								}];
							var result = session.declarations.resolve(resultType, span, context.typeSubstitutions);
							var value = typeExpression(literal, scope,
								TFunction(resolved, result, FunctionTypes.canonical(flags)));
							// An unbound generic result uses Dynamic as an inference hint.
							return (switch (expectedResult) {
								case TDynamic: true;
								default: false;
							}) ? value : coerce(value, expectedType, "annotated lambda",
								DiagnosticCode.TYPE_CONSTRAINT);
						default:
					}
				default:
			}
		// A block whose value is a local it declares without a type (a try expression's result) gives that local its expected
		// type; when the value is discarded, the local is not needed and what it would be assigned is only evaluated, so the
		// branches may differ in type, as Haxe allows for a try expression used as a statement.
		if (expectedType != null && expectedType.match(TVoid))
			switch result {
				case Variable(resultName, _) if (declaresUntyped(statements, resultName)):
					var evaluated = typeStatements(discardResult(statements, resultName), new Scope(scope),
						context.expectedReturnType);
					return new TypedExpression(TBlockExpression(evaluated,
						new TypedExpression(TVoidLiteral, TVoid, span)), TVoid, span);
				default:
			}
		if (expectedType != null && !expectedType.match(TVoid))
			switch result {
				case Variable(resultName,
					_) if (declaresUntyped(statements, resultName) && !context.resultLocalTypes.exists(resultName)):
					context.resultLocalTypes.set(resultName, expectedType);
				default:
			}
		var blockScope = new Scope(scope),
			typedStatements = typeStatements(statements, blockScope, context.expectedReturnType);
		if (ControlFlow.alwaysExits(typedStatements, (type, cases) -> this.exhaustiveSwitch(type, cases)))
			return new TypedExpression(TBlockExpression(typedStatements,
				new TypedExpression(TUnreachable, TNever, span)), TNever, span);
		var typedResult = typeExpression(result, blockScope, expectedType);
		if ((switch (expectedType) {
			case TVoid: true;
			default: false;
		}) && (switch (typedResult.type) {
			case TVoid: false;
			default: true;
		}) && (switch (typedResult.type) {
			case TNever: false;
			default: true;
		})) {
			typedStatements.push(TExpression(typedResult, typedResult.span));
			typedResult = new TypedExpression(TVoidLiteral, TVoid, typedResult.span);
		}
		// The final expression of a block is an expression branch, not a return
		// statement, so it does not pass through StatementTyper's return coercion.
		// TNull is also used as the provisional result while a switch expression is
		// still inferring its common branch type; defer coercion in that case so a
		// later non-null branch can widen the result to Null<T>.
		if (expectedType != null && (switch (expectedType) {
			case TNull: false;
			default: true;
		}) && (switch (expectedType) {
			case TVoid: false;
			default: true;
		}) && (switch (typedResult.type) {
			case TNever: false;
			default: true;
		}))
			typedResult = coerce(typedResult, expectedType, "block expression", DiagnosticCode.TYPE_CONSTRAINT);
		if ((switch (typedResult.type) {
			case TNever: false;
			default: true;
		})) {
			scope.join([blockScope]);
		}
		return new TypedExpression(TBlockExpression(typedStatements, typedResult), typedResult.type, span);
	}

	public function typeColumnarBlockExpressionId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var stmtsStartSrc = body.exprArg0At(id), stmtsCountSrc = body.exprArg1At(id);
		var resultIdSrc:AstExprId = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		// Fall back for annotated lambda blocks or untyped result locals (`var $r; ...; $r`).
		if (stmtsCountSrc == 1 && body.stmtKindAt(body.poolAt(stmtsStartSrc)) == SVarDeclaration
			&& body.exprKindAt(body.stmtArg1At(body.poolAt(stmtsStartSrc))) == KLambda)
			return typeBlockExpressionId(body.decodeBlock(stmtsStartSrc, stmtsCountSrc),
				body.decodeExpression(resultIdSrc), span, scope, expectedType);
		if (expectedType != null && body.exprKindAt(resultIdSrc) == KVariable) {
			var resName = body.strings[body.exprArg0At(resultIdSrc)];
			for (i in 0...stmtsCountSrc) {
				var sId:AstStmtId = body.poolAt(stmtsStartSrc + i);
				if (body.stmtKindAt(sId) == SUninitializedDeclaration && body.strings[body.stmtArg0At(sId)] == resName
					&& body.typeAt(body.stmtArg1At(sId)).match(InferredType))
					return typeBlockExpressionId(body.decodeBlock(stmtsStartSrc, stmtsCountSrc),
						body.decodeExpression(resultIdSrc), span, scope, expectedType);
			}
		}
		var blockScope = new Scope(scope);
		var mark = b.markStmts();
		typeColumnarBlock(body, stmtsStartSrc, stmtsCountSrc, blockScope, context.expectedReturnType);
		var count = b.stmtStack.length - mark;
		var start = b.commitStmts(mark);
		if (ControlFlow.alwaysExitsBuilderPool(b, start, count, (type, cases) -> this.exhaustiveSwitch(type, cases))) {
			var unreachId = b.emitUnreachable(TNever, span);
			return b.emitBlockExpr(start, count, unreachId, TNever, span);
		}
		var resultId = typeColumnarExpressionId(body, resultIdSrc, blockScope, expectedType);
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

	public function typeBlockExpressionId(statements:Array<AstStatement>, result:AstExpression, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var expression = BlockExpression(statements, result, span);
		var literal = LambdaSyntax.annotated(expression);
		if (literal != null && expectedType != null)
			switch statements[0] {
				case VarDeclaration(_, FunctionType(parameters, _, _), _, _, _):
					switch expectedType {
						case TFunction(expectedParameters, _, _) if (parameters.length == expectedParameters.length):
							return b.encodeExpr(typeBlockExpression(statements, result, span, scope, expectedType));
						default:
					}
				default:
			}
		if (expectedType != null && expectedType.match(TVoid))
			switch result {
				case Variable(resultName, _) if (declaresUntyped(statements, resultName)):
					var mark = b.markStmts();
					typeStatementsDirect(discardResult(statements, resultName), new Scope(scope),
						context.expectedReturnType);
					var count = b.stmtStack.length - mark;
					var start = b.commitStmts(mark);
					var voidId = b.emitVoidLiteral(TVoid, span);
					return b.emitBlockExpr(start, count, voidId, TVoid, span);
				default:
			}
		if (expectedType != null && !expectedType.match(TVoid))
			switch result {
				case Variable(resultName,
					_) if (declaresUntyped(statements, resultName) && !context.resultLocalTypes.exists(resultName)):
					context.resultLocalTypes.set(resultName, expectedType);
				default:
			}
		var blockScope = new Scope(scope);
		var mark = b.markStmts();
		typeStatementsDirect(statements, blockScope, context.expectedReturnType);
		var count = b.stmtStack.length - mark;
		var start = b.commitStmts(mark);
		if (ControlFlow.alwaysExitsBuilderPool(b, start, count, (type, cases) -> this.exhaustiveSwitch(type, cases))) {
			var unreachId = b.emitUnreachable(TNever, span);
			return b.emitBlockExpr(start, count, unreachId, TNever, span);
		}
		var resultId = typeExpressionId(result, blockScope, expectedType);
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

	public function typeMember(object:AstExpression, name:String, span:SourceSpan, scope:Scope):TypedExpression {
		// The canonical program names a built-in type's static by its module's member, so one left here is not a static.
		switch object {
			case Variable(owner, _) if (compiler.runtime.BuiltinMethods.isType(owner) && !scope.hasVisibleLocal(owner)):
				throw CallResolver.missingBuiltinStatic(owner, name, span);
			default:
		}
		return memberOrExtension(typeReceiver(object, scope), name, span, scope);
	}

	public function typeColumnarMemberId(body:AstBody, id:AstExprId, scope:Scope):compiler.types.TypedBody.TypedExprId {
		var objExprId:AstExprId = body.exprArg0At(id);
		var name = body.strings[body.exprArg1At(id)];
		var span = body.exprSpanAt(id);
		if (body.exprKindAt(objExprId) == KVariable) {
			var owner = body.strings[body.exprArg0At(objExprId)];
			if (compiler.runtime.BuiltinMethods.isType(owner) && !scope.hasVisibleLocal(owner))
				throw CallResolver.missingBuiltinStatic(owner, name, span);
		}
		return finishMemberId(typeColumnarReceiverId(body, objExprId, scope), name, span, scope);
	}

	public function typeMemberId(object:AstExpression, name:String, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		switch object {
			case Variable(owner, _) if (compiler.runtime.BuiltinMethods.isType(owner) && !scope.hasVisibleLocal(owner)):
				throw CallResolver.missingBuiltinStatic(owner, name, span);
			default:
		}
		return finishMemberId(typeReceiverId(object, scope), name, span, scope);
	}

	function finishMemberId(objId:compiler.types.TypedBody.TypedExprId, name:String, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var objType = b.exprTypeAt(objId);
		if (name == "length") {
			if (objType.match(TArray(_)))
				return b.emitArrayLength(objId, span);
			if (objType.match(TString))
				return b.emitStringLength(objId, span);
		}
		if (b.exprKindAt(objId) == KClassRef) {
			var className = b.stringAt(b.exprArg0At(objId));
			if (session.enumDecls.exists(className)) {
				var enumDecl = session.enumDecls.required(className);
				if (enumDecl.typeParameters == null || enumDecl.typeParameters.length == 0) {
					for (cIdx in 0...enumDecl.cases.length) {
						var c = enumDecl.cases[cIdx];
						if (c.name == name && c.params.length == 0)
							return b.emitEnumLiteral(className, cIdx,
								TInstance(NominalKind.Enum, DeclarationId.of(className), []), span);
					}
				}
			}
			if (!session.enumAbstractDecls.exists(className) && !session.enumDecls.exists(className)
				&& DynamicMethods.declaration(session, className, name, true) == null) {
				var staticField = findStaticFieldNullable(className, name);
				if (staticField != null && !staticField.type.match(TNullable(_))
					&& isFastIdentityType(staticField.type)) {
					var ownerDecl = session.classDecls.get(staticField.owner);
					var isPlain = false;
					if (ownerDecl != null)
						for (f in ownerDecl.fields)
							if (f.isStatic && f.name == name) {
								isPlain = f.readAccess == null && !f.isInline;
								break;
							}
					if (isPlain) {
						MemberAccess.field(session, staticField.owner, name, true, span);
						return b.emitStaticField(staticField.owner, name, staticField.type, span);
					}
				}
			}
		}
		switch objType {
			case TInstance(NominalKind.Class, className, args)
				if (args.length == 0 && b.exprKindAt(objId) != KClassRef && name != "rawValue" && name != "ref"
				&& PlatformAbi.field(objType, name) == null
				&& DynamicMethods.declaration(session, className.name, name, false) == null
				&& ClassProperties.instanceField(session, objType, name) == null):
				var fieldType = findFieldType(objType, name);
				if (fieldType != null && isFastIdentityType(fieldType)) {
					MemberAccess.field(session, className.name, name, false, span);
					var isStable = (b.exprKindAt(objId) == KLocal || b.exprStableFlowAt(objId))
						&& isFinalInstanceField(objType, name);
					var fieldId = b.emitField(objId, name, fieldType, span, isStable);
					var refined = scope.resolveAccessId(b, fieldId);
					if (refined == null || sameType(fieldType, refined))
						return fieldId;
					if (refined.match(TNull) && fieldType.match(TNullable(_)))
						return b.emitNullableWrapId(b.emitNullLiteral(TNull, span), fieldType, span);
					return b.emitCastId(fieldId, refined, span);
				}
			case TAnonymous(_, fields) if (name != "rawValue" && name != "ref"):
				for (field in fields)
					if (field.name == name && isFastIdentityType(field.type)) {
						var isStable = (b.exprKindAt(objId) == KLocal || b.exprStableFlowAt(objId)) && field.isFinal;
						var fieldId = b.emitField(objId, name, field.type, span, isStable);
						var refined = scope.resolveAccessId(b, fieldId);
						if (refined == null || sameType(field.type, refined))
							return fieldId;
						if (refined.match(TNull) && field.type.match(TNullable(_)))
							return b.emitNullableWrapId(b.emitNullLiteral(TNull, span), field.type, span);
						return b.emitCastId(fieldId, refined, span);
					}
			default:
		}
		return b.encodeExpr(memberOrExtension(b.decodeExpr(objId), name, span, scope));
	}

	/**
	 * The member `name` of the value `receiver`, read as a value. The value's own members come first; where it has none of the
	 * name, a built-in type's method (`run(values.push)`, ADR 0020) or a static extension read as a value is the function
	 * bound to it (`var trim = text.trim;`), as in Haxe.
	 */
	function memberOrExtension(receiver:TypedExpression, name:String, span:SourceSpan, scope:Scope):TypedExpression {
		try
			return typedMemberWithFlow(receiver, name, span, scope)
		catch (error:CompileError) {
			var bound = callResolver.boundBuiltinMethod(receiver, name, span, scope)
				?? callResolver.boundStaticExtension(receiver, name, span, scope);
			if (bound == null)
				throw error;
			return bound;
		}
	}

	function typeGenericCallArguments(fn:AstFunction, arguments:Array<AstExpression>, scope:Scope, span:SourceSpan):{
		arguments:Array<TypedExpression>,
		substitutions:Map<String, CompilerType>
	} {
		return callResolver.typeGenericCallArguments(fn, arguments, scope, span);
	}

	/** A read of a static field, with any branch-local null refinement applied. */
	function staticFieldValue(owner:String, name:String, type:CompilerType, span:SourceSpan,
			scope:Scope):TypedExpression {
		var property = ClassProperties.readStatic(session, this, owner, name, type, span, scope);
		if (property != null)
			return property;
		var field = new TypedExpression(TStaticField(owner, name), type, span);
		return refinedFieldValue(field, scope.resolveAccess(field));
	}

	/** A proven-null field has a null value in its declared storage type, not an ABI cast to TNull. */
	function refinedFieldValue(field:TypedExpression, refined:Null<CompilerType>):TypedExpression {
		if ((switch (refined) {
			case TNull: true;
			default: false;
		}))
			switch field.type {
			case TNullable(_):
				return new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, field.span)),
					field.type, field.span,
					field.stableFlowValue);
			default:
		}
		return refined == null
			|| sameType(field.type, refined) ? field : new TypedExpression(TCast(field), refined, field.span,
			field.stableFlowValue);
	}

	/**
	 * A null check only holds until something may change the value. Say which, instead of the bare "requires an object":
	 * a local assigned by a closure loses its check at any call that may run an escaped closure, and a field loses it at
	 * any assignment or call. Copying the checked value into a fresh local pins it. A field never checked may just be null.
	 */
	function explainNullableReceiver(object:TypedExpression, name:String, span:SourceSpan, scope:Scope):Void {
		switch object.type {
			case TNullable(_):
			default:
				return;
		}
		var reason = switch unwrappedCast(object).expression {
			case TLocal(_), TCaptured(_) if (session.closureWritableBindings(scope)
				.indexOf(scope.typedBinding(unwrappedCast(object))) >= 0):
				var local = writtenName(unwrappedCast(object));
				'"$local" is assigned by a closure, so a call that may run an escaped closure clears its null check';
			case TField(_, _):
				var access = unwrappedCast(object), described = describeAccess(access);
				if (described != null && !scope.accessWasCleared(access))
					fail(DiagnosticCode.NAME_OR_MEMBER,
						'Field "$name" requires an object: "$described" may be null. Check it first ("if (value != null) ...").',
						span);
				described == null ? null
					: 'the null check on "$described" no longer holds after an assignment or call that may have changed it';
			default:
				null;
		};
		if (reason != null)
			fail(DiagnosticCode.NAME_OR_MEMBER,
				'Field "$name" requires an object: $reason. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.',
				span);
	}

	/** The name the reader wrote for a local or a capture; a local the compiler made is known by its text. */
	static function writtenName(expression:TypedExpression):String
		return switch expression.expression {
			case TLocal(local): local.sourceName ?? local.text;
			case TCaptured(field): field;
			default: throw new compiler.core.InternalError("Not a local or a capture");
		};

	function unwrappedCast(expression:TypedExpression):TypedExpression {
		return switch expression.expression {
			case TCast(inner): inner;
			default: expression;
		};
	}

	function describeAccess(expression:TypedExpression):Null<String> {
		return switch expression.expression {
			case TLocal(_), TCaptured(_): writtenName(expression);
			case TField(object, field):
				var parent = describeAccess(object);
				parent == null ? null : parent + "." + field;
			default: null;
		};
	}

	/**
	 * The object whose member `name` is read or written, as flow has narrowed it. Where null safety checks, a nullable one is
	 * its finding, as in Haxe; elsewhere it needs a null check first, for a write as for a read (`requiredReceiver`).
	 */
	public function memberReceiver(object:TypedExpression, name:String, span:SourceSpan, scope:Scope):TypedExpression {
		var refinedObject = scope.resolveAccess(object);
		if (refinedObject != null && !sameType(object.type, refinedObject))
			object = new TypedExpression(TCast(object), refinedObject, object.span);
		session.nullSafety.checkReceiver(object, name, span);
		if (session.nullSafety.active())
			object = unwrapNullable(object);
		explainNullableReceiver(object, name, span, scope);
		return object;
	}

	/**
	 * The object whose field `name` is written: checked as a read's (`memberReceiver`), so a write and a read of the same
	 * field are accepted and rejected alike on every target, then taken as the value it holds.
	 */
	public function writeReceiver(object:TypedExpression, name:String, span:SourceSpan, scope:Scope):TypedExpression
		return unwrapNullable(memberReceiver(object, name, span, scope));

	public function typedMemberWithFlow(object:TypedExpression, name:String, span:SourceSpan,
			scope:Scope):TypedExpression {
		object = memberReceiver(object, name, span, scope);
		// A class named as a receiver reads its own statics first, as in Haxe: `Second.name` is the static `name` when the
		// class declares one, and the class value's `name` (`Class<T>`) only when it does not.
		var property = ownStatic(object, name) ? null : AbstractProperties.find(session, object.type, name);
		if (property != null)
			return callResolver.typeAbstractAccessorCall(object, AbstractProperties.accessor(session, property, true,
				span), [], span, scope);
		// A raw-value enum's or a Flags value's code is a property the compiler synthesizes.
		if (name == "rawValue") {
			var raw = callResolver.synthesizedRawValue(object, span);
			if (raw != null)
				return raw;
		}
		// A per-case constant reads as a call of its getter (`EnumConstants`).
		if (enumConstantOwner(object.type, name) != null)
			return callResolver.typeMethodCall(object, EnumConstants.getterName(name), [], span, scope, null);
		var member = typedMember(object, name, span);
		return refinedFieldValue(member, scope.resolveAccess(member));
	}

	/** Whether `object` names a class (`TClassRef`) that declares a static `name`. */
	function ownStatic(object:TypedExpression, name:String):Bool
		return switch object.expression {
			case TClassRef(owner): MemberAccess.classField(session, owner, name, true) != null;
			default: false;
		};

	function specializeGeneric(baseName:String, fn:AstFunction, arguments:Array<TypedExpression>, span:SourceSpan,
			scope:Scope, owner:Null<String>,
			isStatic:Bool, ?presetSubstitutions:Map<String, CompilerType>, ?receiver:TypedExpression):TypedExpression {
		return genericInstantiation.specialize(baseName, fn, arguments, span, scope, owner, isStatic,
			presetSubstitutions, receiver);
	}

	function inferTypeParameters(pattern:AstType, actual:CompilerType, parameters:Array<String>,
			substitutions:Map<String, CompilerType>, span:SourceSpan):Void
		return genericInstantiation.inferTypeParameters(pattern, actual, parameters, substitutions, span);

	/** Resolve and memoize an inline field so every use shares its typed value. */
	function resolveInlineConstant(owner:String, name:String, span:SourceSpan):Null<ResolvedInlineConstant>
		return inlineConstantResolver.resolve(owner, name, span);

	/** An inline field's initializer, against its annotation `expected`, or giving an unannotated one (`expected` null) its type. */
	public function typeInlineInitializer(field:compiler.syntax.Ast.AstField, owner:String, expected:Null<CompilerType>,
			typeParameters:Array<String>):TypedExpression {
		var expression = requiredInitializer(field), name = field.name;
		var body = enterBody(owner + ".__inline", declarationTypeSubstitutions(owner, typeParameters), owner);
		body.resolution = session.syntaxResolutions.ofInitializer(field);
		var initializer:TypedExpression;
		try {
			var value = typeExpression(expression, new Scope(), expected);
			initializer = coerce(value, expected == null ? value.type : expected, 'inline field "$owner.$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
		} catch (error:haxe.Exception) {
			leaveBody(body);
			throw error;
		}
		leaveBody(body);
		return initializer;
	}

	function rawPointerPointeeType(type:CompilerType):Null<CompilerType>
		return switch type {
			case TAbstract(name, arguments, _) if (name.name == "RawPtr" || StringTools.endsWith(name.name, ".RawPtr")):
				arguments.length == 1 ? arguments[0] : null;
			case _:
				null;
		};

	function flatRawPointerPointee(type:CompilerType):Null<CompilerType> {
		var pointee = rawPointerPointeeType(type);
		return switch pointee {
			case TInstance(NominalKind.Class, name, []) if (session.nativeLayoutsByName.exists(name.name)): pointee;
			case _: null;
		};
	}

	/** Resolve an inline static field to its memoized compile-time value. */
	function inlineStaticFieldExpression(owner:String, name:String, span:SourceSpan):Null<TypedExpression> {
		var resolved = resolveInlineConstant(owner, name, span);
		if (resolved != null) {
			recordInlineConstantDependency(owner + "." + name);
			for (target in resolved.dependencies)
				recordInlineConstantDependency(target);
		}
		if (resolved == null)
			return null;
		var value = InlineConstantEvaluator.locatedAt(resolved.value, span);
		return new TypedExpression(value.expression, value.type, span, false, null, null, owner + "." + name);
	}

	/**
	 * Substitution must retain the dependencies erased by constant folding, including inside default arguments: the unit reads the
	 * constant's initializer, with its position, which its code holds.
	 */
	function recordInlineConstantDependency(target:String):Void {
		inlineConstantResolver.recordDependency(target);
		var recorder = session.declarations.reads;
		if (recorder != null)
			recorder.read(FactAspect.Initializer, target);
	}

	/** An enum abstract's value substituted at a use: the unit reads the abstract, whose shape holds its values and their lines. */
	function recordEnumAbstractValue(abstractName:String):Void {
		inlineConstantResolver.recordDependency(abstractName);
		var recorder = session.declarations.reads;
		if (recorder != null)
			recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Shape, abstractName);
	}

	public function typedMember(typedObject:TypedExpression, name:String, span:SourceSpan):TypedExpression {
		typedObject = TypeParameterMembers.receiver(session, this, typedObject, name, span);
		var dynamicMethod = DynamicMethods.read(session, typedObject, name, span);
		if (dynamicMethod != null)
			return dynamicMethod;
		// A field of a Dynamic value is looked up when the program runs, and is itself Dynamic. Unlike `Reflect.field`, which
		// gives null, reading a field of null throws, as reading any other field does.
		if (sameType(typedObject.type, TDynamic)) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
			return new TypedExpression(TCall(StdlibNames.DYNAMIC_ACCESS_FIELD, [
				new TypedExpression(TCall("$receiver.checked", [typedObject]), TDynamic, typedObject.span),
				new TypedExpression(TStringLiteral(name), TString, span)
			]), TDynamic, span);
		}
		switch typedObject.type {
			case TNullable(_):
				fail(DiagnosticCode.NAME_OR_MEMBER, 'Field "$name" requires an object', span);
			default:
		}
		if (name == "ref") {
			var pointee = rawPointerPointeeType(typedObject.type);
			if (pointee != null) {
				if (flatRawPointerPointee(typedObject.type) == null && !ExpressionTyper.deferredLayout(pointee))
					fail(DiagnosticCode.NATIVE_OR_CATCH,
						'RawPtr.ref requires a Flat struct pointee; "$pointee" has no writable Flat field layout',
						span);
				return new TypedExpression(TCall("$rawptr.ref.flat", [typedObject]), pointee, span);
			}
		}
		switch typedObject.expression {
			case TClassRef(className):
				if (session.enumAbstractDecls.exists(className)) {
					var abstractDecl = session.enumAbstractDecls.required(className);
					for (value in abstractDecl.values)
						if (value.name == name)
							return EnumAbstractValues.typed(this, abstractDecl, value, span);
				}
				var staticField = findStaticField(className, name, span);
				MemberAccess.field(session, staticField.owner, name, true, span);
				var property = ClassProperties.readStatic(session, this, staticField.owner, name, staticField.type,
					span,
					null);
				if (property != null)
					return property;
				var inlineValue = inlineStaticFieldExpression(staticField.owner, name, span);
				return inlineValue == null ? new TypedExpression(TStaticField(staticField.owner, name),
					staticField.type, span) : inlineValue;
			default:
		}
		if (name == "length" && isArray(typedObject.type))
			return new TypedExpression(TArrayLength(typedObject), TInt, span);
		var forwardedArray = AbstractForwarding.arrayStorage(session, typedObject.type, name);
		if (name == "length" && forwardedArray != null)
			return new TypedExpression(TArrayLength(session.representation.boundaryCast(typedObject, forwardedArray)),
				TInt, span);
		var forwardedClass = AbstractForwarding.classStorage(session, typedObject.type, name);
		if (forwardedClass != null)
			return typedMember(session.representation.boundaryCast(typedObject, forwardedClass), name, span);
		if (name == "length" && sameType(typedObject.type, TString))
			return new TypedExpression(TStringLength(typedObject), TInt, span);
		if (name == "code")
			switch typedObject.expression {
				case TStringLiteral(value) if (value.length == 1):
					return new TypedExpression(TIntLiteral(value.charCodeAt(0)), TInt, span);
				case TStringLiteral(_):
					fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "String literal .code requires exactly one character",
						span);
				default:
			}
		var platformField = PlatformAbi.field(typedObject.type, name);
		if (platformField != null) {
			var module = PlatformAbi.sourceModule(platformField.get);
			if (module != null)
				session.runtimeDependencyTracker.record(session.currentContext.name, module);
			return new TypedExpression(TCall(platformField.get, [typedObject]), platformField.type, span);
		}
		var nominalOwner = switch typedObject.type {
			case TInstance(Class, className, _): className.name;
			default: null;
		};
		// A property is reached by its own visibility, not its accessor's (`get_x` is usually private), and its read side decides.
		var property = ClassProperties.instanceField(session, typedObject.type, name);
		if (property != null) {
			MemberAccess.requireField(session, property.declaration, property.field, span);
			ClassProperties.requireInstanceAccess(session, typedObject.type, name, true, span);
		}
		// An interface's variable or property is read through its interface's method (`InterfaceProperties`).
		var interfaceProperty = InterfaceProperties.find(session, typedObject.type, name);
		var getter = interfaceProperty != null ? InterfaceProperties.accessor(session, interfaceProperty, true,
			span) : ClassProperties.instanceAccessor(session, typedObject.type, name, true, typedObject, span);
		if (getter != null) {
			var method = session.signatures.required(getter);
			var methodInfo = session.methodInfoOf(getter),
				owner = methodInfo == null ? requiredString(parentPath(getter)) : methodInfo.owner,
				methodResult = session.representation.resolveMethodResult(typedObject.type, owner, method),
				call = new TypedExpression(TMethodCall(typedObject, getter, []), methodResult.physical, span);
			return session.representation.memberResultBoundary(call, methodResult, typedObject.type, owner, method);
		}
		var owner = switch typedObject.type {
			case TInstance(Class, className, _), TInstance(Interface, className, _): className.name;
			default: null;
		};
		if (owner != null) {
			var resolvedMethodInfo = findMethod(owner, name);
			if (resolvedMethodInfo != null && !resolvedMethodInfo.isStatic) {
				var methodKey = resolvedMethodInfo.owner + "." + name,
					method = session.signatures.required(methodKey);
				MemberAccess.method(session, resolvedMethodInfo.owner, name, span);
				if (IntrinsicMembers.isMember(methodKey, method))
					fail(DiagnosticCode.VALUE_CONVERSION,
						'"$methodKey" is expanded by the compiler at each call and has no function value; call it in a lambda',
						span);
				if (session.relations.isValueClass(typedObject.type)
					&& !session.isPureCall(methodKey)
					&& !session.isReadOnlyReceiver(methodKey))
					ValuePlaceRules.rejectObservableMutation(session, typedObject, span);
				if (isGeneric(method))
					fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Generic instance method values are not supported yet",
						span);
				var substitutions = session.representation.nominalSubstitutions(projectNominal(typedObject.type,
					resolvedMethodInfo.owner)),
					arguments = session.declarations.types.argumentTypes(method, substitutions),
					result = session.declarations.types.resultType(method, substitutions);
				// A method value binds the dispatch entry when the method has one, as a virtual call reaches it.
				if (DefaultArguments.hasDispatchEntry(method.arguments, arguments, session.relations))
					return new TypedExpression(TMethodRef(typedObject, DefaultArguments.dispatchName(methodKey)),
						dispatchFunctionType(method, arguments, result), span);
				return new TypedExpression(TMethodRef(typedObject, methodKey),
					TFunction(arguments, result, FunctionTypes.ofArguments(method.arguments)), span);
			}
		}
		if (nominalOwner != null)
			MemberAccess.field(session, nominalOwner, name, false, span);
		var fieldRepresentation = session.representation.resolveField(typedObject.type, name, span),
			stableFlowValue = isStableFlowReceiver(typedObject) && isFinalInstanceField(typedObject.type, name);
		return session.representation.memberFieldBoundary(new TypedExpression(TField(typedObject, name),
			fieldRepresentation.physical, span, stableFlowValue), fieldRepresentation, typedObject.type, name);
	}

	static function isStableFlowReceiver(value:TypedExpression):Bool
		return switch value.expression {
			case TLocal(_), TCaptured(_): true;
			case TCast(inner), TAbiCast(inner), TParameterConversion(inner, _): isStableFlowReceiver(inner);
			case TField(_, _) if (value.stableFlowValue): true;
			default: false;
		};

	function isFinalInstanceField(type:CompilerType, name:String):Bool
		return switch type {
			case TInstance(NominalKind.Class, className, _):
				var declaration = session.classDecls.get(className.name);
				if (declaration == null) false;
				else {
					var found = false;
					for (field in declaration.fields)
						if (field.name == name && !field.isStatic) {
							found = true;
							if (field.isFinal)
								return true;
						}
					if (found || declaration.base == null)
						false;
					else
						isFinalInstanceField(session.declarations.resolve(declaration.base, declaration.span,
							session.representation.nominalSubstitutions(type)), name);
				}
			default: false;
		};

	/**
	 * `value` as its non-null type, for a use that reads it (a receiver, an iterable, an array). A nullable scalar, or an
	 * abstract over one, is a box that holds the value, so it is converted out of the box; any other nullable is the same
	 * reference as its plain type, and only its type changes.
	 */
	public static function unwrapNullable(value:TypedExpression):TypedExpression
		return switch value.type {
			case TNullable(element) if (boxedWhenNullable(element)): new TypedExpression(TCast(value), element,
				value.span);
			case TNullable(element): new TypedExpression(value.expression, element, value.span);
			default: value;
		};

	/**
	 * `declared`, the receiver of a method call, as the value the method is called on. A nullable number reads as the number,
	 * null giving its default with W1001, as it does wherever a number is needed. A nullable abstract over a number is not
	 * read as the abstract, here as in an assignment (E1002): its null has no default, so it is checked first.
	 */
	public function methodReceiver(declared:TypedExpression):TypedExpression {
		switch declared.type {
			case TNullable(element = TAbstract(_, _, _)) if (boxedWhenNullable(element)):
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'${SemanticSignature.display(declared.type)} may be null: check it before calling a method on it',
					declared.span);
			case TNullable(element) if (boxedWhenNullable(element)):
				return coerce(declared, element, "method receiver");
			default:
		}
		return unwrapNullable(declared);
	}

	static function boxedWhenNullable(type:CompilerType):Bool
		return switch type {
			case TInt | TInt64 | TBool | TFloat | TNativeScalar(_): true;
			case TAbstract(_, _, representation): boxedWhenNullable(representation);
			default: false;
		};

	/**
	 * A call of the property setter `setter` on `object` with `value`. As for a getter, the setter of a
	 * generic class takes and returns its type parameter's representation, not the substituted type.
	 */
	public function propertySetterCall(object:TypedExpression, setter:String, value:TypedExpression,
			span:SourceSpan):TypedExpression {
		var method = session.signatures.required(setter),
			methodInfo = session.methodInfoOf(setter),
			owner = methodInfo == null ? requiredString(parentPath(setter)) : methodInfo.owner,
			arguments = session.representation.adaptMethodArguments(object.type, owner, method, [value]),
			methodResult = session.representation.resolveMethodResult(object.type, owner, method);
		return new TypedExpression(TMethodCall(object, setter, arguments), methodResult.physical, span);
	}

	function fieldRepresentationType(type:CompilerType, name:String, span:SourceSpan):CompilerType
		return session.representation.resolveField(type, name, span).physical;

	public function findStaticField(className:String, name:String, span:SourceSpan):{owner:String, type:CompilerType} {
		var result = findStaticFieldNullable(className, name);
		if (result != null)
			return result;
		var leftOut = session.declarations.leftOutDeclaration(className, name);
		if (leftOut != null)
			throw MissingMember.leftOut(leftOut, span);
		throw new CompileError(new Diagnostic(DiagnosticCode.NAME_OR_MEMBER,
			'Unknown static field "${TypeStatics.displayOwner(className)}.$name"', span));
	}

	public function findStaticFieldNullable(className:String, name:String):Null<{owner:String, type:CompilerType}> {
		var found = MemberAccess.classField(session, className, name, true);
		return found == null ? null : {
			owner: found.declaration.name,
			type: session.declarations.types.fieldType(found.declaration.name, found.field, context.typeSubstitutions)
		};
	}

	public function rejectInlineFieldMutation(owner:String, name:String, span:SourceSpan):Void {
		var classDecl = session.classDecls.get(owner);
		if (classDecl == null)
			return;
		for (field in classDecl.fields)
			if (field.isStatic && field.isInline && field.name == name)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cannot assign to inline field "$owner.$name"', span);
	}

	public function typeMethodCall(object:AstExpression, name:String, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope,
			?expectedType:CompilerType):TypedExpression {
		var declared = typeReceiver(object, scope), receiver = methodReceiver(declared);
		if (callResolver.isEnumMatch(receiver, name, arguments))
			return callResolver.typeEnumMatch(object, arguments[0], span, scope);
		// A static extension may take the receiver as written, null included (`CallResolver.typeStaticExtensionCall`).
		return callResolver.typeMethodCall(receiver, name, arguments, span, scope, expectedType, true, true,
			declared == receiver ? null : declared);
	}

	static function hasColumnarNamedOrSpread(body:AstBody, start:Int, count:Int):Bool {
		for (i in 0...count)
			switch body.exprKindAt(body.poolAt(start + i)) {
				case KNamedArgument | KSpread: return true;
				default:
			}
		return false;
	}

	public function typeColumnarMethodCallId(body:AstBody, id:AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var objExprId:AstExprId = body.exprArg0At(id);
		var name = body.strings[body.exprArg1At(id)];
		var span = body.exprSpanAt(id);
		var meta = body.exprAuxAt(id);
		var argStartSrc = meta < 0 ? 0 : body.poolAt(meta);
		var argCount = meta < 0 ? 0 : body.poolAt(meta + 1);
		var objId = typeColumnarReceiverId(body, objExprId, scope);
		var plainArgs = !hasColumnarNamedOrSpread(body, argStartSrc, argCount);
		var fast = tryColumnarMethodCallOnId(objId, name, body, argStartSrc, argCount, plainArgs, span, scope,
			expectedType);
		if (fast != compiler.types.TypedBody.TypedExprId.NONE)
			return fast;
		var arguments = body.decodeExpressions(argStartSrc, argCount);
		var declared = b.decodeExpr(objId), receiver = methodReceiver(declared);
		if (callResolver.isEnumMatch(receiver, name, arguments))
			return b.encodeExpr(callResolver.typeEnumMatch(body.decodeExpression(objExprId), arguments[0], span,
				scope));
		var call = callResolver.typeMethodCall(receiver, name, arguments, span, scope, expectedType, true, true,
			declared == receiver ? null : declared);
		if (!expressionTyper.isPureCallExpression(call))
			scope.invalidateAllExpressions();
		return b.encodeExpr(call);
	}

	function tryColumnarMethodCallOnId(objId:compiler.types.TypedBody.TypedExprId, name:String, body:AstBody,
			argStartSrc:Int, argCount:Int, plainArgs:Bool, span:SourceSpan, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var objType = b.exprTypeAt(objId);
		switch objType {
			case TArray(elem) if (name == "push" && argCount == 1 && plainArgs && isFastIdentityType(elem)):
				var argId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope, elem),
					elem, "push", 1);
				scope.invalidateRegion(compiler.types.analysis.FlowPlace.FlowRegion.ArrayEntries);
				return b.emitExprDirect(KArrayPush, TInt, span, objId, argId, 0);
			case TArray(_) if (name == "copy" && argCount == 0):
				return b.emitCollectionCallIds(objId, "copy", 0, 0, objType, span);
			case TMap(keyType, valType) if (plainArgs):
				switch name {
					case "get" if (argCount == 1):
						DeclaredConformance.requireMapRuntime(session, keyType, valType, span);
						var keyId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope,
							keyType), keyType, "get", 1);
						var entry = compiler.types.analysis.FlowAnalysis.mapEntryPlaceId(b, objId, keyId, scope.places,
							false);
						var refined = entry == null ? null : scope.resolveExpression(entry);
						var resType = refined != null ? refined : (valType.match(TNullable(_)) ? valType
							: TNullable(valType));
						return b.emitMapGetIds(objId, keyId, resType, span);
					case "set" if (argCount == 2):
						DeclaredConformance.requireMapRuntime(session, keyType, valType, span);
						var keyId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope,
							keyType), keyType, "set", 1);
						var valId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc + 1), scope,
							valType), valType, "set", 2);
						var entry = compiler.types.analysis.FlowAnalysis.mapEntryPlaceId(b, objId, keyId, scope.places,
							true);
						if (entry != null)
							scope.refineExpression(entry, valType,
								compiler.types.analysis.FlowAnalysis.entryFactsSurviveCallsId(scope, b, objId));
						var mark = b.markExprs();
						b.pushExpr(keyId);
						b.pushExpr(valId);
						var argStart = b.commitExprs(mark);
						return b.emitCollectionCallIds(objId, "set", argStart, 2, TVoid, span);
					case "exists" if (argCount == 1):
						DeclaredConformance.requireMapRuntime(session, keyType, valType, span);
						var keyId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope,
							keyType), keyType, "exists", 1);
						var mark = b.markExprs();
						b.pushExpr(keyId);
						var argStart = b.commitExprs(mark);
						return b.emitCollectionCallIds(objId, "exists", argStart, 1, TBool, span);
					default:
				}
			case TString if (plainArgs):
				switch name {
					case "charAt" if (argCount == 1):
						var idxId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope,
							TInt), TInt, "charAt", 1);
						return b.emitExprDirect(KStringCharAt, TString, span, objId, idxId, 0);
					case "charCodeAt" if (argCount == 1):
						var idxId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope,
							TInt), TInt, "charCodeAt", 1);
						return b.emitExprDirect(KStringCharCodeAt, TInt, span, objId, idxId, 0);
					case "indexOf" if (argCount == 1):
						var needleId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope,
							TString), TString, "indexOf", 1);
						return b.emitExprDirect(KStringIndexOf, TInt, span, objId, needleId, 0);
					case "substring" if (argCount == 1 || argCount == 2):
						var startId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc), scope,
							TInt), TInt, "substring", 1);
						var endId = argCount == 2 ? coerceArgumentId(typeColumnarExpressionId(body,
							body.poolAt(argStartSrc + 1), scope, TInt), TInt, "substring",
							2) : compiler.types.TypedBody.TypedExprId.NONE;
						return b.emitExprDirect(KStringSubstring, TString, span, objId, startId, endId);
					default:
				}
			default:
		}
		if (b.exprKindAt(objId) == KClassRef) {
			var className = b.stringAt(b.exprArg0At(objId));
			if (session.enumDecls.exists(className) && plainArgs) {
				var enumDecl = session.enumDecls.required(className);
				if (enumDecl.typeParameters == null || enumDecl.typeParameters.length == 0) {
					for (cIdx in 0...enumDecl.cases.length) {
						var c = enumDecl.cases[cIdx];
						if (c.name == name && c.params.length == argCount) {
							var ok = true;
							var paramTypes:Array<CompilerType> = [];
							for (arg in c.params) {
								var pt = session.declarations.resolve(arg.type, span,
									TypingContext.EMPTY_SUBSTITUTIONS);
								if (pt.match(TFunction(_, _, _))) {
									ok = false;
									break;
								}
								paramTypes.push(pt);
							}
							if (ok) {
								var mark = b.markExprs();
								for (i in 0...argCount) {
									var expected = paramTypes[i];
									var argId = coerceArgumentId(typeColumnarExpressionId(body,
										body.poolAt(argStartSrc + i), scope, expected), expected,
										className + "." + name, i + 1);
									b.pushExpr(argId);
								}
								var argStart = b.commitExprs(mark);
								var enumType:CompilerType = TInstance(NominalKind.Enum, DeclarationId.of(className),
									[]);
								return b.emitEnumConstructIds(className, cIdx, argStart, argCount, enumType, span);
							}
							break;
						}
					}
				}
			}
			var methodInfo = MemberAccess.methodInfo(session, className, name);
			if (methodInfo != null && methodInfo.isStatic) {
				var methodKey = methodInfo.owner + "." + name;
				var method = session.signatures.get(methodKey);
				if (method != null && method.isExtern != true
					&& (method.typeParameters == null || method.typeParameters.length == 0)
					&& method.arguments.length == argCount
					&& DynamicMethods.declaration(session, methodInfo.owner, name, true) == null
					&& plainArgs && !hasRestParam(method)) {
					var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
					var resType = session.declarations.types.resultType(method, TypingContext.EMPTY_SUBSTITUTIONS);
					if (argTypes.length == argCount && areSimpleCallTypes(argTypes, resType)) {
						MemberAccess.method(session, methodInfo.owner, name, span);
						var mark = b.markExprs();
						for (i in 0...argCount) {
							var expected = argTypes[i];
							var argId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc + i),
								scope, expected), expected, methodKey, i + 1);
							b.pushExpr(argId);
						}
						var argStart = b.commitExprs(mark);
						var callId = b.emitCallIds(methodKey, argStart, argCount, resType, span);
						session.invalidateCallEffects(methodKey, scope);
						if (!session.isPureCall(methodKey))
							scope.invalidateAllExpressions();
						return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(callId, span) : callId;
					}
				}
			}
		}
		switch objType {
			case TInstance(NominalKind.Class | NominalKind.Interface, className, args)
				if (args.length == 0 && b.exprKindAt(objId) != KClassRef && name != "with"
				&& PlatformAbi.method(objType, name) == null):
				var methodInfo = MemberAccess.methodInfo(session, className.name, name);
				if (methodInfo != null && !methodInfo.isStatic) {
					var methodKey = methodInfo.owner + "." + name;
					var method = session.signatures.get(methodKey);
					if (method != null && method.isExtern != true
						&& (method.typeParameters == null || method.typeParameters.length == 0)
						&& method.arguments.length == argCount
						&& DynamicMethods.declaration(session, methodInfo.owner, name, false) == null
						&& plainArgs && !hasRestParam(method)) {
						var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
						var resType = session.declarations.types.resultType(method, TypingContext.EMPTY_SUBSTITUTIONS);
						if (argTypes.length == argCount && areSimpleCallTypes(argTypes, resType)) {
							MemberAccess.method(session, methodInfo.owner, name, span);
							var mark = b.markExprs();
							for (i in 0...argCount) {
								var expected = argTypes[i];
								var argId = coerceArgumentId(typeColumnarExpressionId(body,
									body.poolAt(argStartSrc + i), scope, expected), expected, methodKey, i + 1);
								b.pushExpr(argId);
							}
							var argStart = b.commitExprs(mark);
							var callId = b.emitMethodCallIds(objId, methodKey, argStart, argCount, resType, span);
							session.invalidateCallEffects(methodKey, scope);
							if (!session.isPureCall(methodKey))
								scope.invalidateAllExpressions();
							return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(callId, span) : callId;
						}
					}
				}
			default:
		}
		return compiler.types.TypedBody.TypedExprId.NONE;
	}

	public function typeMethodCallId(object:AstExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope, ?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var objId = typeReceiverId(object, scope);
		var objType = b.exprTypeAt(objId);
		// Fast path 1: Array / Map / String intrinsics.
		switch objType {
			case TArray(elem) if (name == "push" && arguments.length == 1 && !hasNamedOrSpread(arguments)
				&& isFastIdentityType(elem)):
				var argId = coerceArgumentId(typeExpressionId(arguments[0], scope, elem), elem, "push", 1);
				scope.invalidateRegion(compiler.types.analysis.FlowPlace.FlowRegion.ArrayEntries);
				return b.emitExprDirect(KArrayPush, TInt, span, objId, argId, 0);
			case TArray(_) if (name == "copy" && arguments.length == 0):
				return b.emitCollectionCallIds(objId, "copy", 0, 0, objType, span);
			case TMap(keyType, valType) if (!hasNamedOrSpread(arguments)):
				switch name {
					case "get" if (arguments.length == 1):
						DeclaredConformance.requireMapRuntime(session, keyType, valType, span);
						var keyId = coerceArgumentId(typeExpressionId(arguments[0], scope, keyType), keyType, "get", 1);
						var entry = compiler.types.analysis.FlowAnalysis.mapEntryPlaceId(b, objId, keyId, scope.places,
							false);
						var refined = entry == null ? null : scope.resolveExpression(entry);
						var resType = refined != null ? refined : (valType.match(TNullable(_)) ? valType
							: TNullable(valType));
						return b.emitMapGetIds(objId, keyId, resType, span);
					case "set" if (arguments.length == 2):
						DeclaredConformance.requireMapRuntime(session, keyType, valType, span);
						var keyId = coerceArgumentId(typeExpressionId(arguments[0], scope, keyType), keyType, "set", 1);
						var valId = coerceArgumentId(typeExpressionId(arguments[1], scope, valType), valType, "set", 2);
						var entry = compiler.types.analysis.FlowAnalysis.mapEntryPlaceId(b, objId, keyId, scope.places,
							true);
						if (entry != null)
							scope.refineExpression(entry, valType,
								compiler.types.analysis.FlowAnalysis.entryFactsSurviveCallsId(scope, b, objId));
						var mark = b.markExprs();
						b.pushExpr(keyId);
						b.pushExpr(valId);
						var argStart = b.commitExprs(mark);
						return b.emitCollectionCallIds(objId, "set", argStart, 2, TVoid, span);
					case "exists" if (arguments.length == 1):
						DeclaredConformance.requireMapRuntime(session, keyType, valType, span);
						var keyId = coerceArgumentId(typeExpressionId(arguments[0], scope, keyType), keyType, "exists",
							1);
						var mark = b.markExprs();
						b.pushExpr(keyId);
						var argStart = b.commitExprs(mark);
						return b.emitCollectionCallIds(objId, "exists", argStart, 1, TBool, span);
					default:
				}
			case TString if (!hasNamedOrSpread(arguments)):
				switch name {
					case "charAt" if (arguments.length == 1):
						var idxId = coerceArgumentId(typeExpressionId(arguments[0], scope, TInt), TInt, "charAt", 1);
						return b.emitExprDirect(KStringCharAt, TString, span, objId, idxId, 0);
					case "charCodeAt" if (arguments.length == 1):
						var idxId = coerceArgumentId(typeExpressionId(arguments[0], scope, TInt), TInt, "charCodeAt",
							1);
						return b.emitExprDirect(KStringCharCodeAt, TInt, span, objId, idxId, 0);
					case "indexOf" if (arguments.length == 1):
						var needleId = coerceArgumentId(typeExpressionId(arguments[0], scope, TString), TString,
							"indexOf", 1);
						return b.emitExprDirect(KStringIndexOf, TInt, span, objId, needleId, 0);
					case "substring" if (arguments.length == 1 || arguments.length == 2):
						var startId = coerceArgumentId(typeExpressionId(arguments[0], scope, TInt), TInt, "substring",
							1);
						var endId = arguments.length == 2 ? coerceArgumentId(typeExpressionId(arguments[1], scope,
							TInt), TInt, "substring", 2) : compiler.types.TypedBody.TypedExprId.NONE;
						return b.emitExprDirect(KStringSubstring, TString, span, objId, startId, endId);
					default:
				}
			default:
		}
		// Fast path 2: Direct static method call on a class (`Class.staticMethod(a, b)`) or enum constructor (`Enum.Ctor(a, b)`).
		if (b.exprKindAt(objId) == KClassRef) {
			var className = b.stringAt(b.exprArg0At(objId));
			if (session.enumDecls.exists(className) && !hasNamedOrSpread(arguments)) {
				var enumDecl = session.enumDecls.required(className);
				if (enumDecl.typeParameters == null || enumDecl.typeParameters.length == 0) {
					for (cIdx in 0...enumDecl.cases.length) {
						var c = enumDecl.cases[cIdx];
						if (c.name == name && c.params.length == arguments.length) {
							var ok = true;
							var paramTypes:Array<CompilerType> = [];
							for (arg in c.params) {
								var pt = session.declarations.resolve(arg.type, span,
									TypingContext.EMPTY_SUBSTITUTIONS);
								if (pt.match(TFunction(_, _, _))) {
									ok = false;
									break;
								}
								paramTypes.push(pt);
							}
							if (ok) {
								var mark = b.markExprs();
								for (i in 0...arguments.length) {
									var expected = paramTypes[i];
									var argId = coerceArgumentId(typeExpressionId(arguments[i], scope, expected),
										expected, className + "." + name, i + 1);
									b.pushExpr(argId);
								}
								var argStart = b.commitExprs(mark);
								var enumType:CompilerType = TInstance(NominalKind.Enum, DeclarationId.of(className),
									[]);
								return b.emitEnumConstructIds(className, cIdx, argStart, arguments.length, enumType,
									span);
							}
							break;
						}
					}
				}
			}
			var methodInfo = MemberAccess.methodInfo(session, className, name);
			if (methodInfo != null && methodInfo.isStatic) {
				var methodKey = methodInfo.owner + "." + name;
				var method = session.signatures.get(methodKey);
				if (method != null && method.isInline != true && method.isExtern != true
					&& (method.typeParameters == null || method.typeParameters.length == 0)
					&& method.arguments.length == arguments.length
					&& DynamicMethods.declaration(session, methodInfo.owner, name, true) == null
					&& !hasNamedOrSpread(arguments) && !hasRestParam(method)) {
					var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
					var resType = session.declarations.types.resultType(method, TypingContext.EMPTY_SUBSTITUTIONS);
					if (argTypes.length == arguments.length && areSimpleCallTypes(argTypes, resType)) {
						MemberAccess.method(session, methodInfo.owner, name, span);
						var mark = b.markExprs();
						for (i in 0...arguments.length) {
							var expected = argTypes[i];
							var argId = coerceArgumentId(typeExpressionId(arguments[i], scope, expected), expected,
								methodKey, i + 1);
							b.pushExpr(argId);
						}
						var argStart = b.commitExprs(mark);
						var callId = b.emitCallIds(methodKey, argStart, arguments.length, resType, span);
						session.invalidateCallEffects(methodKey, scope);
						if (!session.isPureCall(methodKey))
							scope.invalidateAllExpressions();
						return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(callId, span) : callId;
					}
				}
			}
		}
		// Fast path 3: Direct non-generic, non-extern, non-inline class or interface instance method with exact arg count.
		switch objType {
			case TInstance(NominalKind.Class | NominalKind.Interface, className, args)
				if (args.length == 0 && b.exprKindAt(objId) != KClassRef && name != "with"
				&& PlatformAbi.method(objType, name) == null):
				var methodInfo = MemberAccess.methodInfo(session, className.name, name);
				if (methodInfo != null && !methodInfo.isStatic) {
					var methodKey = methodInfo.owner + "." + name;
					var method = session.signatures.get(methodKey);
					if (method != null && method.isInline != true && method.isExtern != true
						&& (method.typeParameters == null || method.typeParameters.length == 0)
						&& method.arguments.length == arguments.length
						&& DynamicMethods.declaration(session, methodInfo.owner, name, false) == null
						&& !hasNamedOrSpread(arguments) && !hasRestParam(method)) {
						var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
						var resType = session.declarations.types.resultType(method, TypingContext.EMPTY_SUBSTITUTIONS);
						if (argTypes.length == arguments.length && areSimpleCallTypes(argTypes, resType)) {
							MemberAccess.method(session, methodInfo.owner, name, span);
							var mark = b.markExprs();
							for (i in 0...arguments.length) {
								var expected = argTypes[i];
								var argId = coerceArgumentId(typeExpressionId(arguments[i], scope, expected), expected,
									methodKey, i + 1);
								b.pushExpr(argId);
							}
							var argStart = b.commitExprs(mark);
							var callId = b.emitMethodCallIds(objId, methodKey, argStart, arguments.length, resType,
								span);
							session.invalidateCallEffects(methodKey, scope);
							if (!session.isPureCall(methodKey))
								scope.invalidateAllExpressions();
							return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(callId, span) : callId;
						}
					}
				}
			default:
		}
		var declared = b.decodeExpr(objId), receiver = methodReceiver(declared);
		if (callResolver.isEnumMatch(receiver, name, arguments))
			return b.encodeExpr(callResolver.typeEnumMatch(object, arguments[0], span, scope));
		var call = callResolver.typeMethodCall(receiver, name, arguments, span, scope, expectedType, true, true,
			declared == receiver ? null : declared);
		if (!expressionTyper.isPureCallExpression(call))
			scope.invalidateAllExpressions();
		return b.encodeExpr(call);
	}

	public function typeColumnarCallId(body:AstBody, id:AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var name = body.strings[body.exprArg0At(id)];
		var span = body.exprSpanAt(id);
		var argStartSrc = body.exprArg1At(id);
		var aux = body.exprAuxAt(id);
		var argCount:Int;
		var refCode:Int;
		if (aux >= 0) {
			argCount = aux >>> 1;
			refCode = aux & 1;
		} else {
			var meta = ~aux;
			argCount = body.poolAt(meta);
			refCode = body.poolAt(meta + 1);
		}
		var plainArgs = !hasColumnarNamedOrSpread(body, argStartSrc, argCount);
		var directBinding = plainArgs && name != "super" && !StringTools.startsWith(name, "super.")
			&& !StringTools.startsWith(name, "$") && name != "trace" && name != "cast"
			? referenceBinding(name, span, name, scope) : null;
		if (directBinding != null && directBinding.localFunction == null) {
			var calleeType = scope.typeOf(directBinding);
			if (calleeType != null && session.monomorphs.active())
				calleeType = compiler.types.Monomorphs.resolve(calleeType);
			switch calleeType {
				case TFunction(paramTypes, resType, flags) if (paramTypes.length == argCount):
					var ok = true;
					for (i in 0...paramTypes.length) {
						var pt = paramTypes[i];
						if (pt.match(TFunction(_, _, _))
							|| (flags != null && i < flags.length && flags[i] != 0)
							|| (session.monomorphs.active() && compiler.types.Monomorphs.contains(pt))) {
							ok = false;
							break;
						}
					}
					if (ok && (!session.monomorphs.active() || !compiler.types.Monomorphs.contains(resType))) {
						var calleeId = typeBoundVariableId(directBinding, name, span, scope, null);
						session.nullSafety.checkCalleeId(b, calleeId);
						var mark = b.markExprs();
						for (i in 0...argCount) {
							var expected = paramTypes[i];
							var argId = coerceArgumentId(typeColumnarExpressionId(body, body.poolAt(argStartSrc + i),
								scope, expected), expected, name, i + 1);
							b.pushExpr(argId);
						}
						var argStart = b.commitExprs(mark);
						session.invalidateUnknownCall(scope);
						scope.invalidateAllExpressions();
						return b.emitClosureCallIds(calleeId, argStart, argCount, resType, span);
					}
				default:
			}
		}
		if (name != "super" && !StringTools.startsWith(name, "super.") && !StringTools.startsWith(name, "$")
			&& name != "trace" && name != "cast" && plainArgs && directBinding == null) {
			var dot = name.lastIndexOf(".");
			if (dot > 0) {
				var method = session.signatures.get(name);
				if (method != null && method.isExtern != true
					&& (method.typeParameters == null || method.typeParameters.length == 0)
					&& method.arguments.length == argCount && !hasRestParam(method)
					&& session.enumAbstractDecls.get(name.substring(0, dot)) == null) {
					var info = session.methodInfoOf(name);
					if (info == null || (info.isStatic
						&& DynamicMethods.declaration(session, info.owner, name.substring(dot + 1), true) == null)) {
						var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
						var resType = session.declarations.types.resultType(method, TypingContext.EMPTY_SUBSTITUTIONS);
						if (argTypes.length == argCount && areSimpleCallTypes(argTypes, resType)) {
							if (info != null)
								MemberAccess.method(session, info.owner, name.substring(dot + 1), span);
							var mark = b.markExprs();
							for (i in 0...argCount) {
								var expected = argTypes[i];
								var argId = coerceArgumentId(typeColumnarExpressionId(body,
									body.poolAt(argStartSrc + i), scope, expected), expected, name, i + 1);
								b.pushExpr(argId);
							}
							var argStart = b.commitExprs(mark);
							var callId = b.emitCallIds(name, argStart, argCount, resType, span);
							session.invalidateCallEffects(name, scope);
							if (!session.isPureCall(name))
								scope.invalidateAllExpressions();
							return session.isNoReturnCall(name) ? b.emitNoReturnId(callId, span) : callId;
						}
					}
				}
				var prefix = name.substring(0, dot);
				var memberName = name.substring(dot + 1);
				if (session.enumDecls.exists(prefix)) {
					var enumDecl = session.enumDecls.required(prefix);
					if (enumDecl.typeParameters == null || enumDecl.typeParameters.length == 0) {
						for (cIdx in 0...enumDecl.cases.length) {
							var c = enumDecl.cases[cIdx];
							if (c.name == memberName && c.params.length == argCount) {
								var ok = true;
								var paramTypes:Array<CompilerType> = [];
								for (arg in c.params) {
									var pt = session.declarations.resolve(arg.type, span,
										TypingContext.EMPTY_SUBSTITUTIONS);
									if (pt.match(TFunction(_, _, _))) {
										ok = false;
										break;
									}
									paramTypes.push(pt);
								}
								if (ok) {
									var mark = b.markExprs();
									for (i in 0...argCount) {
										var expected = paramTypes[i];
										var argId = coerceArgumentId(typeColumnarExpressionId(body,
											body.poolAt(argStartSrc + i), scope, expected), expected, name, i + 1);
										b.pushExpr(argId);
									}
									var argStart = b.commitExprs(mark);
									var enumType:CompilerType = TInstance(NominalKind.Enum, DeclarationId.of(prefix),
										[]);
									return b.emitEnumConstructIds(prefix, cIdx, argStart, argCount, enumType, span);
								}
								break;
							}
						}
					}
				} else if (name.indexOf(".") == dot && memberName != "match") {
					if (prefix == "this" && !StringTools.endsWith(context.name, ".new") && scope.receiverType() != null) {
						var recvId = b.emitLocal(TypedLocal.RECEIVER, scope.receiverType(), span);
						var fast = tryColumnarMethodCallOnId(recvId, memberName, body, argStartSrc, argCount, plainArgs,
							span, scope, expectedType);
						if (fast != compiler.types.TypedBody.TypedExprId.NONE)
							return fast;
					} else if (prefix == "this" && scope.receiverType() != null) {
						var recvId = b.emitLocal(TypedLocal.RECEIVER, scope.receiverType(), span);
						var fast = tryColumnarMethodCallOnId(recvId, memberName, body, argStartSrc, argCount, plainArgs,
							span, scope, expectedType);
						if (fast != compiler.types.TypedBody.TypedExprId.NONE)
							return fast;
					} else if (prefix != "this" && prefix != "super") {
						if (prefix.indexOf(".") > 0) {
							var pathId = resolveColumnarReceiverPathId(prefix, span, scope);
							if (pathId != compiler.types.TypedBody.TypedExprId.NONE) {
								var fast = tryColumnarMethodCallOnId(pathId, memberName, body, argStartSrc, argCount,
									plainArgs, span, scope, expectedType);
								if (fast != compiler.types.TypedBody.TypedExprId.NONE)
									return fast;
							}
						} else {
							var binding = referenceBinding(prefix, span, prefix, scope);
							if (binding != null && binding.localFunction == null) {
								var fastReceiver = switch binding.declared {
									case TNullable(_) | TDynamic | TAbstract(_, _, _): false;
									default: true;
								};
								if (fastReceiver) {
									var objId = typeBoundVariableId(binding, prefix, span, scope, null);
									var fast = tryColumnarMethodCallOnId(objId, memberName, body, argStartSrc, argCount,
										plainArgs, span, scope, expectedType);
									if (fast != compiler.types.TypedBody.TypedExprId.NONE)
										return fast;
								}
							} else if (binding == null && !StringTools.endsWith(context.name, ".new")
								&& scope.receiverType() != null) {
								var recvType = scope.receiverType();
								switch recvType {
									case TInstance(NominalKind.Class, className, args)
										if (args.length == 0 && prefix != "rawValue" && prefix != "ref"
										&& PlatformAbi.field(recvType, prefix) == null
										&& DynamicMethods.declaration(session, className.name, prefix, false) == null
										&& ClassProperties.instanceField(session, recvType, prefix) == null):
										var fieldType = findFieldType(recvType, prefix);
										if (fieldType != null && isFastIdentityType(fieldType)) {
											MemberAccess.field(session, className.name, prefix, false, span);
											var recvId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
											var isStable = isFinalInstanceField(recvType, prefix);
											var fieldId = b.emitField(recvId, prefix, fieldType, span, isStable);
											var fast = tryColumnarMethodCallOnId(fieldId, memberName, body, argStartSrc,
												argCount, plainArgs, span, scope, expectedType);
											if (fast != compiler.types.TypedBody.TypedExprId.NONE)
												return fast;
										}
									default:
								}
							}
						}
					}
				}
			} else if (context.lexicalOwner != null && !session.declarations.abstracts.exists(context.lexicalOwner)) {
				var owner = context.lexicalOwner;
				var ownerDecl = session.classDecls.get(owner);
				if (ownerDecl != null && (ownerDecl.typeParameters == null || ownerDecl.typeParameters.length == 0)) {
					var methodInfo = MemberAccess.methodInfo(session, owner, name);
					if (methodInfo != null && (methodInfo.isStatic || scope.receiverType() != null)) {
						var methodKey = methodInfo.owner + "." + name;
						var method = session.signatures.get(methodKey);
						if (method != null && method.isExtern != true
							&& (method.typeParameters == null || method.typeParameters.length == 0)
							&& method.arguments.length == argCount && !hasRestParam(method)
							&& DynamicMethods.declaration(session, methodInfo.owner, name, methodInfo.isStatic) == null)
							{
							var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
							var resType = session.declarations.types.resultType(method,
								TypingContext.EMPTY_SUBSTITUTIONS);
							if (argTypes.length == argCount && areSimpleCallTypes(argTypes, resType)) {
								var mark = b.markExprs();
								for (i in 0...argCount) {
									var expected = argTypes[i];
									var argId = coerceArgumentId(typeColumnarExpressionId(body,
										body.poolAt(argStartSrc + i), scope, expected), expected, methodKey, i + 1);
									b.pushExpr(argId);
								}
								var argStart = b.commitExprs(mark);
								var callId = if (methodInfo.isStatic)
									b.emitCallIds(methodKey, argStart, argCount, resType, span);
								else {
									var recvType = scope.receiverType();
									var recvId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
									b.emitMethodCallIds(recvId, methodKey, argStart, argCount, resType, span);
								};
								session.invalidateCallEffects(methodKey, scope);
								if (!session.isPureCall(methodKey))
									scope.invalidateAllExpressions();
								return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(callId, span) : callId;
							}
						}
					}
				}
			}
		}
		if (name == "super" && plainArgs) {
			var owner = context.lexicalOwner;
			var baseAst = (owner != null && session.classDecls.exists(owner))
				? session.classDecls.required(owner).base : null;
			if (baseAst != null) {
				var baseInstance = session.declarations.resolve(baseAst, span, context.typeSubstitutions);
				if (!session.declarations.isToleratedSupertype(baseAst, baseInstance)) {
					switch baseInstance {
						case TInstance(NominalKind.Class, baseName, args) if (args.length == 0):
							var ctorKey = baseName.name + ".new";
							var ctor = session.signatures.get(ctorKey);
							if (ctor != null && ctor.isExtern != true
								&& (ctor.typeParameters == null || ctor.typeParameters.length == 0)
								&& ctor.arguments.length == argCount && !hasRestParam(ctor)) {
								var argTypes = argumentTypesOf(ctor, TypingContext.EMPTY_SUBSTITUTIONS);
								if (argTypes.length == argCount && areSimpleCallTypes(argTypes, TVoid)) {
									MemberAccess.method(session, baseName.name, "new", span);
									var mark = b.markExprs();
									for (i in 0...argCount) {
										var expected = argTypes[i];
										var argId = coerceArgumentId(typeColumnarExpressionId(body,
											body.poolAt(argStartSrc + i), scope, expected), expected, ctorKey, i + 1);
										b.pushExpr(argId);
									}
									var argStart = b.commitExprs(mark);
									return b.emitSuperCallIds(baseName.name, argStart, argCount, span);
								}
							}
						default:
					}
				}
			}
		}
		return typeCallId(name, body.decodeExpressions(argStartSrc, argCount), span, body.decodeReference(refCode),
			scope, expectedType);
	}

	function resolveColumnarReceiverPathId(path:String, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var firstDot = path.indexOf(".");
		if (firstDot <= 0)
			return compiler.types.TypedBody.TypedExprId.NONE;
		var seg0 = path.substring(0, firstDot);
		var curId = compiler.types.TypedBody.TypedExprId.NONE;
		if (seg0 == "this") {
			var recvType = scope.receiverType();
			if (recvType == null)
				return compiler.types.TypedBody.TypedExprId.NONE;
			curId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
		} else if (seg0 == "super") {
			return compiler.types.TypedBody.TypedExprId.NONE;
		} else {
			var binding = referenceBinding(seg0, span, seg0, scope);
			if (binding != null && binding.localFunction == null) {
				var fastReceiver = switch binding.declared {
					case TNullable(_) | TDynamic | TAbstract(_, _, _): false;
					default: true;
				};
				if (!fastReceiver)
					return compiler.types.TypedBody.TypedExprId.NONE;
				curId = typeBoundVariableId(binding, seg0, span, scope, null);
			} else if (binding == null && !StringTools.endsWith(context.name, ".new") && scope.receiverType() != null) {
				var recvType = scope.receiverType();
				switch recvType {
					case TInstance(NominalKind.Class, className, args)
						if (args.length == 0 && seg0 != "rawValue" && seg0 != "ref"
						&& PlatformAbi.field(recvType, seg0) == null
						&& DynamicMethods.declaration(session, className.name, seg0, false) == null
						&& ClassProperties.instanceField(session, recvType, seg0) == null):
						var fieldType = findFieldType(recvType, seg0);
						if (fieldType == null || !isFastIdentityType(fieldType))
							return compiler.types.TypedBody.TypedExprId.NONE;
						MemberAccess.field(session, className.name, seg0, false, span);
						var recvId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
						curId = b.emitField(recvId, seg0, fieldType, span, isFinalInstanceField(recvType, seg0));
					default:
						return compiler.types.TypedBody.TypedExprId.NONE;
				}
			} else {
				return compiler.types.TypedBody.TypedExprId.NONE;
			}
		}
		var pos = firstDot + 1;
		while (pos < path.length) {
			var nextDot = path.indexOf(".", pos);
			var seg = nextDot < 0 ? path.substring(pos) : path.substring(pos, nextDot);
			var curType = b.exprTypeAt(curId);
			switch curType {
				case TInstance(NominalKind.Class, className, args)
					if (args.length == 0 && seg != "rawValue" && seg != "ref"
					&& PlatformAbi.field(curType, seg) == null
					&& DynamicMethods.declaration(session, className.name, seg, false) == null
					&& ClassProperties.instanceField(session, curType, seg) == null):
					var fieldType = findFieldType(curType, seg);
					if (fieldType == null || !isFastIdentityType(fieldType))
						return compiler.types.TypedBody.TypedExprId.NONE;
					MemberAccess.field(session, className.name, seg, false, span);
					curId = b.emitField(curId, seg, fieldType, span, isFinalInstanceField(curType, seg));
				default:
					return compiler.types.TypedBody.TypedExprId.NONE;
			}
			if (nextDot < 0)
				break;
			pos = nextDot + 1;
		}
		return curId;
	}

	public function typeCallId(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		if (name != "super" && !StringTools.startsWith(name, "super.") && !StringTools.startsWith(name, "$")
			&& name != "trace" && name != "cast" && !hasNamedOrSpread(arguments)
			&& referenceBinding(name, span, name, scope) == null) {
			var dot = name.lastIndexOf(".");
			if (dot > 0) {
				// Direct qualified static/module function call (e.g. `Foo.bar(a, b)`).
				var method = session.signatures.get(name);
				if (method != null && method.isInline != true && method.isExtern != true
					&& (method.typeParameters == null || method.typeParameters.length == 0)
					&& method.arguments.length == arguments.length && !hasRestParam(method)
					&& session.enumAbstractDecls.get(name.substring(0, dot)) == null) {
					var info = session.methodInfoOf(name);
					if (info == null || (info.isStatic
						&& DynamicMethods.declaration(session, info.owner, name.substring(dot + 1), true) == null)) {
						var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
						var resType = session.declarations.types.resultType(method, TypingContext.EMPTY_SUBSTITUTIONS);
						if (argTypes.length == arguments.length && areSimpleCallTypes(argTypes, resType)) {
							if (info != null)
								MemberAccess.method(session, info.owner, name.substring(dot + 1), span);
							var mark = b.markExprs();
							for (i in 0...arguments.length) {
								var expected = argTypes[i];
								var argId = coerceArgumentId(typeExpressionId(arguments[i], scope, expected), expected,
									name, i + 1);
								b.pushExpr(argId);
							}
							var argStart = b.commitExprs(mark);
							var callId = b.emitCallIds(name, argStart, arguments.length, resType, span);
							session.invalidateCallEffects(name, scope);
							if (!session.isPureCall(name))
								scope.invalidateAllExpressions();
							return session.isNoReturnCall(name) ? b.emitNoReturnId(callId, span) : callId;
						}
					}
				}
			} else if (context.lexicalOwner != null && !session.declarations.abstracts.exists(context.lexicalOwner)) {
				var owner = context.lexicalOwner;
				var ownerDecl = session.classDecls.get(owner);
				if (ownerDecl != null && (ownerDecl.typeParameters == null || ownerDecl.typeParameters.length == 0)) {
					// Direct unqualified call to own class's static or instance method.
					var methodInfo = MemberAccess.methodInfo(session, owner, name);
					if (methodInfo != null && (methodInfo.isStatic || scope.receiverType() != null)) {
						var methodKey = methodInfo.owner + "." + name;
						var method = session.signatures.get(methodKey);
						if (method != null && method.isInline != true && method.isExtern != true
							&& (method.typeParameters == null || method.typeParameters.length == 0)
							&& method.arguments.length == arguments.length && !hasRestParam(method)
							&& DynamicMethods.declaration(session, methodInfo.owner, name, methodInfo.isStatic) == null)
							{
							var argTypes = argumentTypesOf(method, TypingContext.EMPTY_SUBSTITUTIONS);
							var resType = session.declarations.types.resultType(method,
								TypingContext.EMPTY_SUBSTITUTIONS);
							if (argTypes.length == arguments.length && areSimpleCallTypes(argTypes, resType)) {
								var mark = b.markExprs();
								for (i in 0...arguments.length) {
									var expected = argTypes[i];
									var argId = coerceArgumentId(typeExpressionId(arguments[i], scope, expected),
										expected, methodKey, i + 1);
									b.pushExpr(argId);
								}
								var argStart = b.commitExprs(mark);
								var callId = if (methodInfo.isStatic)
									b.emitCallIds(methodKey, argStart, arguments.length, resType, span);
								else {
									var recvType = scope.receiverType();
									var recvId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
									b.emitMethodCallIds(recvId, methodKey, argStart, arguments.length, resType, span);
								};
								session.invalidateCallEffects(methodKey, scope);
								if (!session.isPureCall(methodKey))
									scope.invalidateAllExpressions();
								return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(callId, span) : callId;
							}
						}
					}
				}
			}
		}
		var rawPointerCall = callResolver.typeRawPointerNullCall(name, arguments, span, expectedType);
		if (rawPointerCall != null)
			return b.encodeExpr(rawPointerCall);
		if (name == "super") {
			var owner = context.lexicalOwner;
			var baseAst = (owner != null && session.classDecls.exists(owner))
				? session.classDecls.required(owner).base : null;
			if (baseAst != null && !hasNamedOrSpread(arguments)) {
				var baseInstance = session.declarations.resolve(baseAst, span, context.typeSubstitutions);
				if (!session.declarations.isToleratedSupertype(baseAst, baseInstance)) {
					switch baseInstance {
						case TInstance(NominalKind.Class, baseName, args) if (args.length == 0):
							var ctorKey = baseName.name + ".new";
							var ctor = session.signatures.get(ctorKey);
							if (ctor != null && ctor.isInline != true && ctor.isExtern != true
								&& (ctor.typeParameters == null || ctor.typeParameters.length == 0)
								&& ctor.arguments.length == arguments.length && !hasRestParam(ctor)) {
								var argTypes = argumentTypesOf(ctor, TypingContext.EMPTY_SUBSTITUTIONS);
								if (argTypes.length == arguments.length && areSimpleCallTypes(argTypes, TVoid)) {
									MemberAccess.method(session, baseName.name, "new", span);
									var mark = b.markExprs();
									for (i in 0...arguments.length) {
										var expected = argTypes[i];
										var argId = coerceArgumentId(typeExpressionId(arguments[i], scope, expected),
											expected, ctorKey, i + 1);
										b.pushExpr(argId);
									}
									var argStart = b.commitExprs(mark);
									return b.emitSuperCallIds(baseName.name, argStart, arguments.length, span);
								}
							}
						default:
					}
				}
			}
			return b.encodeExpr(callResolver.typeSuperCall(arguments, span, scope));
		}
		var runtimeDataCall = callResolver.typeRuntimeDataCall(name, arguments, span, scope);
		if (runtimeDataCall != null)
			return b.encodeExpr(runtimeDataCall);
		var builtinCall = callResolver.typeBuiltinCall(name, arguments, span, scope, expectedType);
		if (builtinCall != null)
			return b.encodeExpr(builtinCall);
		return b.encodeExpr(callResolver.typeNamedCall(name, arguments, span, reference, scope, expectedType));
	}

	static function hasNamedOrSpread(arguments:Array<AstExpression>):Bool {
		for (arg in arguments)
			switch arg {
				case NamedArgument(_, _, _) | Spread(_, _): return true;
				default:
			}
		return false;
	}

	static function hasRestParam(fn:AstFunction):Bool {
		for (param in fn.arguments)
			if (RestArguments.isRest(param.type))
				return true;
		return false;
	}

	function areSimpleCallTypes(argTypes:Array<CompilerType>, resType:CompilerType):Bool {
		for (t in argTypes) {
			if (!isFastIdentityType(t) || t.match(TFunction(_, _, _)))
				return false;
		}
		return isFastIdentityType(resType) || resType.match(TVoid);
	}

	/** The type of a value of `fn`, whose arguments have `types`: the signature of its dispatch entry (`DefaultArguments`). */
	function dispatchFunctionType(fn:AstFunction, types:Array<CompilerType>, result:CompilerType):CompilerType
		return TFunction([
			for (index in 0...fn.arguments.length)
				DefaultArguments.dispatchType(fn.arguments[index], types[index], session.relations)
		], result, FunctionTypes.ofArguments(fn.arguments));

	function coerceArguments(arguments:Array<TypedExpression>, expected:Array<CompilerType>,
			name:String):Array<TypedExpression> {
		return callResolver.coerceArguments(arguments, expected, name);
	}


	/**
	 * `fn`'s argument types through the declaration query, in `substitutions` or, when none are given, the current body's: the
	 * callee-facing view, where `?x:T` and `x:T = null` are `Null<T>`.
	 */
	public function argumentTypesOf(fn:AstFunction,
			?substitutions:Map<String, CompilerType>):Array<CompilerType>
		return session.declarations.types.argumentTypes(fn,
			substitutions == null ? context.typeSubstitutions : substitutions);

	/** The type an unannotated argument's default value gives it, as the declaration query asks it (until slice 4 types it). */
	public function defaultValueType(value:AstExpression):Null<CompilerType>
		return knownExpressionType(value);

	static function isSourceLocationParameter(argument:AstArgument):Bool
		return CallResolver.isSourceLocationParameter(argument);

	public function typeDefaultExpression(argument:AstArgument, expected:CompilerType,
			declarationName:String):TypedExpression {
		var expression = argument.defaultValue;
		if (expression == null)
			throw new InternalError('Argument "${argument.name}" of "$declarationName" has no default value');
		// Defaults are resolved in the callee's scope but their substituted constants belong to the caller's artifact.
		var previousCaller = defaultArgumentCaller;
		if (defaultArgumentCaller == null)
			defaultArgumentCaller = context.name;
		var body = enterBody(TypingSession.defaultArgumentBody(requiredString(defaultArgumentCaller), declarationName),
			null,
			parentPath(declarationName));
		body.resolution = session.syntaxResolutions.ofDefault(argument);
		try {
			var typed = typeExpression(expression, new Scope(), expected);
			// The caller holds the default's syntax, with its positions in the declaration's file as that file's text has them.
			var recorder = session.declarations.reads;
			if (recorder != null) {
				recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Signature, declarationName);
				if (typed.span.generatedReason == null)
					recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Snapshot, typed.span.file.path);
			}
			leaveBody(body);
			defaultArgumentCaller = previousCaller;
			return typed;
		} catch (error:haxe.Exception) {
			leaveBody(body);
			defaultArgumentCaller = previousCaller;
			throw error;
		}
	}

	public function posInfosExpression(span:SourceSpan):AstExpression {
		var owner = parentPath(context.name),
			separator = context.name.lastIndexOf("."),
			method = separator < 0 ? context.name : context.name.substring(separator + 1, context.name.length);
		return ObjectLiteral([
			{name: "fileName", value: StringLiteral(span.file.path, span), span: span},
			{name: "lineNumber", value: IntegerLiteral(span.file.lineAt(span.start), span), span: span},
			{name: "className", value: StringLiteral(owner == null ? "" : owner, span), span: span},
			{name: "methodName", value: StringLiteral(method, span), span: span}
		], span);
	}

	function projectNominal(type:CompilerType, target:String):CompilerType {
		var projected = session.declarations.inheritance.project(type, target);
		return projected == null ? type : projected;
	}

	static function nominalName(type:CompilerType):String
		return switch type {
			case TInstance(_, name, _): name.name;
			default: "";
		};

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

	function scopedSource(value:TypedExpression):Null<String> {
		return switch value.expression {
			// Only a local: a scoped local is never captured (`ScopedEscapeChecker` rejects that before typing).
			case TLocal(local): this.context.scopedBindings.get(local);
			case TCopy(inner, _), TNullableWrap(inner), TCast(inner), TAbiCast(inner),
				TParameterConversion(inner, _): scopedSource(inner);
			default: null;
		};
	}

	public function coerce(value:TypedExpression, expected:CompilerType, context:String, ?code:DiagnosticCode,
			?use:NullSafetyUse):TypedExpression {
		rejectScopedDynamic(value, expected);
		return conversionResolver.coerce(value, expected, context,
			code == null ? DiagnosticCode.VALUE_CONVERSION : code, use);
	}

	function isFastIdentityType(type:CompilerType):Bool {
		return switch type {
			case TInt | TFloat | TBool | TString | TInt64 | TNativeScalar(_): true;
			case TInstance(NominalKind.Class, name, args):
				if (args.length > 0 && ((session.monomorphs.active() && compiler.types.Monomorphs.contains(type))
					|| TypeRepresentation.mentionsTypeParameter(type)))
					return false;
				var decl = session.classDecls.get(name.name);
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

	function fastCoerceId(valueId:compiler.types.TypedBody.TypedExprId,
			expected:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = activeBuilder;
		var actual = b.exprTypeAt(valueId);
		if (TypeRelations.equals(actual, expected) && isFastIdentityType(actual))
			return valueId;
		switch [actual, expected] {
			case [TInt, TFloat]:
				return b.emitIntToFloatId(valueId, b.exprSpanAt(valueId));
			case [TInt, TInt64]:
				return b.emitIntToInt64Id(valueId, b.exprSpanAt(valueId));
			case [TNull, TNullable(_)] if (b.exprKindAt(valueId) == KNullLiteral):
				return b.emitNullableWrapId(valueId, expected, b.exprSpanAt(valueId));
			case [_, TNullable(inner)] if (TypeRelations.equals(actual, inner) && isFastIdentityType(actual)):
				return b.emitNullableWrapId(valueId, expected, b.exprSpanAt(valueId));
			default:
		}
		return compiler.types.TypedBody.TypedExprId.NONE;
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
		if (!context.scopedBindings.keys().hasNext())
			return;
		var cur = id;
		while (true)
			switch b.exprKindAt(cur) {
				case KLocal:
					var name = context.scopedBindings.get(b.localAt(b.exprArg0At(cur)));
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
	 * Records the arguments a call passes to parameters that do not keep them, for the body's `ClosureEscapes` analysis:
	 * `arguments[i]` goes to a parameter of type `types[i]` declared with `flags`' flag `i`.
	 */
	public function recordBorrowedArguments(arguments:Array<TypedExpression>, types:Array<CompilerType>,
			flags:Array<Int>):Void {
		if (!session.inBody())
			return;
		var borrowed = session.currentContext.borrowedArguments;
		for (index in 0...arguments.length)
			if (index < types.length
				&& ClosureEscapes.isBorrowedParameter(types[index], FunctionTypes.flag(flags, index)))
				borrowed.set(ClosureEscapes.core(arguments[index]), true);
	}

	public function coerceArgument(value:TypedExpression, expected:CompilerType, callee:String, position:Int,
			?use:NullSafetyUse):TypedExpression {
		rejectScopedDynamic(value, expected);
		return conversionResolver.coerceArgument(value, expected, callee, position, use);
	}

	function rejectScopedDynamic(value:TypedExpression, expected:CompilerType):Void
		if ((switch expected {
			case TDynamic: true;
			default: false;
		})) {
			var name = scopedSource(value);
			if (name != null)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Scoped binding "$name" cannot be converted to Dynamic',
					value.span);
		}

	function isAssignable(actual:CompilerType, expected:CompilerType):Bool {
		return session.relations.isAssignable(actual, expected);
	}

	function findMethod(className:String, name:String):Null<SemanticMethodInfo> {
		return callResolver.findMethod(className, name);
	}

	function enumCaseInfo(name:String):Null<EnumConstructorInfo>
		return callResolver.enumCaseInfo(name);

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

	function expectedEnumLiteral(name:String, expectedType:Null<CompilerType>, span:SourceSpan):Null<TypedExpression> {
		var expectedEnumName = enumName(expectedType);
		if (expectedEnumName == null || !session.enumDecls.exists(expectedEnumName))
			return null;
		var declaration = session.enumDecls.get(expectedEnumName),
			caseName = lastPathSegment(name);
		for (index in 0...declaration.cases.length) {
			var enumCase = declaration.cases[index];
			if (enumCase.name == caseName && enumCase.params.length == 0) {
				return new TypedExpression(TEnumLiteral(declaration.name, index),
					enumLiteralType(declaration, expectedType, span), span);
			}
		}
		return null;
	}

	/**
	 * The enum abstract value a bare name picks out where a value of `expectedType` is wanted. Enum
	 * abstracts lower to their underlying type, so the expected type only says which underlying type the
	 * value must have; the abstracts over it that declare the name compete as in `findBareEnumAbstract`.
	 * Null when nothing is expected or the name is not such a value (an ambiguous name is left to the
	 * ordinary lookup, which reports it). Only called for a bare reference.
	 */
	function expectedEnumAbstractValue(name:String, expectedType:Null<CompilerType>,
			span:SourceSpan):Null<TypedExpression> {
		var valueName = lastPathSegment(name), expected = expectedType;
		if (expected != null)
			switch expected {
				case TNullable(inner):
					expected = inner;
				default:
			}
		var owner = expected == null ? session.constants.enumAbstractConstantOwner : switch expected {
			case TAbstract(name, _, _) if (session.enumAbstractDecls.exists(name.name)): name.name;
			default: session.constants.enumAbstractConstantOwner;
		};
		var declaration = owner == null ? null : session.enumAbstractDecls.get(owner);
		if (declaration != null)
			for (value in declaration.values)
				if (value.name == valueName)
					return EnumAbstractValues.typed(this, declaration, value, span);
		return null;
	}

	/** The enum abstract value `name` names, qualified (`Color.Blue`) or bare (`Blue`), or null when it names none. */
	public function enumAbstractValueReference(name:String, span:SourceSpan):Null<TypedExpression> {
		var dot = name.lastIndexOf("."), declaration:Null<compiler.syntax.Ast.AstAbstract> = null;
		if (dot < 0)
			declaration = findBareEnumAbstract(name, span);
		else {
			var owner = session.enumAbstractName(name.substr(0, dot));
			declaration = owner == null ? null : session.enumAbstractDecls.get(owner);
		}
		if (declaration != null) {
			var valueName = name.substr(dot + 1);
			for (value in declaration.values)
				if (value.name == valueName)
					return EnumAbstractValues.typed(this, declaration, value, span);
		}
		return null;
	}

	/**
	 * The enum abstract an uncontextualized bare value name belongs to, among those Haxe makes visible without a qualifier: in an
	 * enum abstract's own code (its methods and its statics' initializers) its values are its own members and win; then the enum
	 * abstracts declared in the same file. An imported abstract's values reach the typer qualified (name resolution installs them as
	 * the constructors of an imported enum are), and an abstract elsewhere in the program, its package's included, is not visible.
	 * Two abstracts of the file declaring the value are an error.
	 */
	function findBareEnumAbstract(name:String, span:SourceSpan):Null<compiler.syntax.Ast.AstAbstract> {
		var lexicalOwner = context.lexicalOwner,
			own = lexicalOwner == null
				? null : session.enumAbstractDecls.get(TypeStatics.displayOwner(lexicalOwner));
		if (own != null)
			for (value in own.values)
				if (value.name == name)
					return own;
		var found:Null<compiler.syntax.Ast.AstAbstract> = null,
			declaredBy:Array<String> = [];
		for (candidate in session.enumAbstractsInFile(span.file.path))
			for (value in candidate.values)
				if (value.name == name) {
					found = candidate;
					declaredBy.push(candidate.name);
				}
		if (declaredBy.length > 1) {
			declaredBy.sort(Reflect.compare);
			fail(DiagnosticCode.NAME_OR_MEMBER,
				'Ambiguous enum abstract value "$name": it is declared by ${[for (owner in declaredBy) '"$owner"'].join(", ")}'
				+ '. Qualify it with its abstract, for example "${declaredBy[0]}.$name"',
				span);
		}
		return found;
	}

	/**
	 * The case with a payload a bare `name` picks out as a value: one of the enum the expected function type returns, else
	 * the one case of that name among the enums this file sees. Null when there is none.
	 */
	function namedPayloadCase(name:String, expectedType:Null<CompilerType>,
			span:SourceSpan):Null<{
				enumName:String,
				index:Int
			}> {
		var expectedFunction = expectedFunctionType(expectedType),
			expectedEnum = expectedFunction == null ? null : enumName(expectedFunction.result);
		if (expectedEnum != null && session.enumDecls.exists(expectedEnum)) {
			var declaration = session.enumDecls.get(expectedEnum);
			for (index in 0...declaration.cases.length)
				if (declaration.cases[index].name == name && declaration.cases[index].params.length > 0)
					return {enumName: expectedEnum, index: index};
		}
		var found:Null<{enumName:String, index:Int}> = null;
		for (entry in session.enumsInFile(span.file.path)) {
			var declaration = entry.declaration;
			for (index in 0...declaration.cases.length) {
				if (declaration.cases[index].name != name || declaration.cases[index].params.length == 0)
					continue;
				if (found != null)
					fail(DiagnosticCode.NAME_OR_MEMBER, 'Ambiguous enum value "$name"', span);
				found = {enumName: entry.name, index: index};
			}
		}
		return found;
	}

	/**
	 * A case with a payload named without a call: its constructor as a function, as in Haxe (`mapErr(ConfigError.Unreadable)`).
	 * It is the lambda `(a, b) -> Case(a, b)`, typed against the expected function type, else the case's own payload types;
	 * a generic enum's case needs the expected type, which alone gives its type arguments. `written` is the enum as the source
	 * names it (an alias, or the enum itself), through which the lambda's body constructs the case.
	 */
	function enumConstructorFunction(written:String, enumName:String, index:Int, expectedType:Null<CompilerType>,
			span:SourceSpan, reference:Null<AstReference>, scope:Scope):TypedExpression {
		var declaration = session.enumDecls.required(enumName),
			enumCase = declaration.cases[index],
			arguments:Array<AstArgument> = [],
			passed:Array<AstExpression> = [];
		for (position in 0...enumCase.params.length) {
			var local = session.temporary("__haxeon_payload" + position);
			// The case keeps its payload, so the function may keep each argument.
			arguments.push({
				name: local.name,
				type: InferredType,
				span: span,
				optional: enumCase.params[position].optional,
				local: local,
				metadata: [{name: AstPredicates.ESCAPING_METADATA, arguments: [], span: span}]
			});
			passed.push(TemporaryVariable(local, span));
		}
		var expected = expectedFunctionType(expectedType) == null ? null : expectedType;
		if (expected == null) {
			if (declaration.typeParameters.length > 0)
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer the type arguments of "$written.${enumCase.name}" used as a function; give it an expected function type or call it',
					span);
			var instance = TInstance(NominalKind.Enum, DeclarationId.of(enumName), []);
			expected = TFunction([
				for (parameter in enumCase.params)
					enumParameterType(declaration.typeParameters, parameter, instance)
			], instance, FunctionTypes.ofArguments(arguments));
		}
		var call = Call(written + "." + enumCase.name, passed, span, reference);
		return typeExpression(Lambda(arguments, [Return(call, span)],
			LambdaName.declared(DeclaredLambda.Case, '$enumName.${enumCase.name}', span.start), span), scope, expected);
	}

	function uniqueEnumLiteral(name:String, span:SourceSpan):Null<TypedExpression> {
		var enumName:Null<String> = null, index = -1;
		for (entry in session.enumsInFile(span.file.path)) {
			var declaration = entry.declaration;
			for (candidateIndex in 0...declaration.cases.length) {
				var enumCase = declaration.cases[candidateIndex];
				if (enumCase.name != name || enumCase.params.length != 0)
					continue;
				if (enumName != null)
					fail(DiagnosticCode.NAME_OR_MEMBER, 'Ambiguous enum value "$name"', span);
				enumName = entry.name;
				index = candidateIndex;
			}
		}
		if (enumName == null)
			return null;
		return new TypedExpression(TEnumLiteral(enumName, index),
			enumLiteralType(session.enumDecls.required(enumName), null, span), span);
	}

	/**
	 * The type of a constructor without arguments of `declaration`: the instance `expectedType` names with every type argument,
	 * else one whose type parameters what the value meets fixes (`GenericInstantiation.constructedEnumType`).
	 */
	function enumLiteralType(declaration:compiler.syntax.Ast.AstEnum, expectedType:Null<CompilerType>,
			span:SourceSpan):CompilerType {
		var expected = enumInstance(expectedType);
		return switch expected {
			case TInstance(Enum, name, arguments) if (name.name == declaration.name
				&& arguments.length == declaration.typeParameters.length):
				expected;
			default: genericInstantiation.constructedEnumType(declaration.name, declaration.typeParameters, null, span);
		};
	}

	public function resolveReceiver(name:String, span:SourceSpan, reference:Null<AstReference>,
			scope:Scope):Null<TypedExpression> {
		if (localAt(Variable(name, span, reference), scope) != null)
			return typeExpression(Variable(name, span, reference), scope);
		var thisType = scope.receiverType();
		if (thisType != null && findFieldType(thisType, name) != null)
			return typeExpression(Variable(name, span, reference), scope);
		var owner = context.lexicalOwner,
			staticField:Null<{owner:String, type:CompilerType}> = null;
		if (owner != null)
			staticField = findStaticFieldNullable(owner, name);
		if (staticField != null) {
			var inlineValue = inlineStaticFieldExpression(staticField.owner, name, span);
			return inlineValue == null ? staticFieldValue(staticField.owner, name, staticField.type, span,
				scope) : inlineValue;
		}
		if (session.classDecls.exists(name))
			return TypeValues.classReference(name, span);
		return null;
	}

	public function findFieldType(type:CompilerType, name:String):Null<CompilerType>
		return switch type {
			case TAnonymous(_, fields):
				var found:Null<CompilerType> = null;
				for (field in fields)
					if (field.name == name)
						found = field.type;
				found;
			case TInstance(Class, className, _):
				var found:Null<CompilerType> = null;
				var classDecl = session.classDecls.get(className.name);
				if (classDecl != null) {
					for (field in classDecl.fields)
						if (field.name == name && !field.isStatic)
							found = session.declarations.types.fieldType(className.name, field,
								session.representation.nominalSubstitutions(type));
					var base = classDecl.base;
					if (found == null && base != null)
						found = findFieldType(session.declarations.resolve(base, classDecl.span,
							session.representation.nominalSubstitutions(type)), name);
				}
				found;
			case TInstance(Interface, _, _):
				var property = InterfaceProperties.find(session, type, name);
				property == null ? null : InterfaceProperties.typeOf(session, type, property);
			case TAbstract(_, _, _):
				var property = AbstractProperties.find(session, type, name);
				property == null ? null : AbstractProperties.typeOf(session, type, property);
			default: null;
		};

	/**
	 * A write of `expression` to the property `name` of `object`, a property that is only its accessors: a call to its setter, an
	 * abstract's (`AbstractProperties`) or an interface's (`InterfaceProperties`). Null when `object` has no such property.
	 */
	public function accessorPropertyWrite(object:TypedExpression, name:String, expression:AstExpression,
			span:SourceSpan,
			scope:Scope, ?assigned:AssignedValue):Null<TypedExpression> {
		var interfaceProperty = InterfaceProperties.find(session, object.type, name);
		if (interfaceProperty != null) {
			var setter = InterfaceProperties.accessor(session, interfaceProperty, false, span),
				type = InterfaceProperties.typeOf(session, object.type, interfaceProperty),
				value = coerce(typeExpression(expression, scope, type), type, 'field "$name"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING,
					Assignment(span));
			if (assigned != null)
				value = assigned.bind(value, value.type);
			// The interface's setter is any implementing class's: what it may change is unknown here.
			session.invalidateUnknownCall(scope);
			scope.invalidateField(name);
			var call = propertySetterCall(object, setter, value, span);
			return assigned == null ? call : assigned.setter(call);
		}
		var property = AbstractProperties.find(session, object.type, name);
		if (property == null)
			return null;
		var setter = AbstractProperties.accessor(session, property, false, span),
			type = AbstractProperties.typeOf(session, object.type, property),
			value = coerce(typeExpression(expression, scope, type), type, 'field "$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
		if (assigned != null)
			value = assigned.bind(value, value.type);
		var call = callResolver.typeAbstractAccessorCall(object, setter, [value], span, scope);
		return assigned == null ? call : assigned.setter(call);
	}

	public function typeAssignmentValue(assignment:AstStatement, span:SourceSpan, scope:Scope):TypedExpression
		return statementTyper.typeAssignmentValue(assignment, span, scope);

	/**
	 * The receiver of a member named without one: `this`, as the abstract's own type in an abstract's method (where `this` itself
	 * reads as the underlying value), so its properties are found.
	 */
	public function implicitReceiver(span:SourceSpan, scope:Scope):TypedExpression {
		var receiver = typeExpression(Variable("this", span), scope), thisType = scope.receiverType();
		return switch thisType {
			case TAbstract(_, _, _): session.representation.boundaryCast(receiver, thisType);
			default: receiver;
		};
	}

	/**
	 * Whether the unguarded `cases` match every value of the enum `type` that its constructor `constructorIndex` makes. It is
	 * Maranget's usefulness check over the arms' argument patterns, which are rebuilt as trees from their predicates and split
	 * one position at a time: a position of an enum, Bool or closed enum abstract is covered value by value, any other only by
	 * a wildcard, and an array or structure pattern covers no value for certain. Null is not among the values; whether one
	 * must be matched is SwitchNullCoverage's question.
	 */
	public function enumCaseCovered(type:CompilerType, constructorIndex:Int,
			cases:Array<TypedSwitchCoverageCase>):Bool {
		var argumentTypes = constructorArgumentTypes(type, constructorIndex);
		if (argumentTypes == null)
			return false;
		var rows:Array<Array<CoverageNode>> = [];
		for (switchCase in cases) {
			if (switchCase.guard != null)
				continue;
			if (switchCase.isCatchAll || switchCase.constructorIndex == constructorIndex
				&& switchCase.predicates.length == 0)
				return true;
			if (switchCase.constructorIndex != constructorIndex)
				continue;
			var row = [for (_ in argumentTypes) new CoverageNode()];
			for (predicate in switchCase.predicates)
				placeCoveragePredicate(row, predicate);
			rows.push(row);
		}
		return patternsCover(rows, argumentTypes);
	}

	/** The argument types of the enum `type`'s constructor `constructorIndex`, or null when it has none such. */
	function constructorArgumentTypes(type:CompilerType, constructorIndex:Int):Null<Array<CompilerType>> {
		var name = enumName(type),
			declaration = name == null ? null : session.enumDecls.get(name);
		if (declaration == null || constructorIndex < 0 || constructorIndex >= declaration.cases.length)
			return null;
		var instance = enumInstance(type);
		return [
			for (parameter in declaration.cases[constructorIndex].params)
				enumParameterType(declaration.typeParameters, parameter, instance)
		];
	}

	/** Records `predicate` in an arm's argument patterns `row`, at its argument and nested path. */
	function placeCoveragePredicate(row:Array<CoverageNode>, predicate:TypedSwitchPredicate):Void {
		if (predicate.index < 0 || predicate.index >= row.length)
			return;
		var node = row[predicate.index];
		for (step in predicate.path)
			switch step {
				case EnumField(_, constructorIndex, fieldIndex, _)
					if (node.key == 'enum:$constructorIndex' && fieldIndex < node.arguments.length):
					node = node.arguments[fieldIndex];
				default:
					// Arrays and objects are not split into cases: an arm constraining their parts covers what it covers.
					node.opaque = true;
					return;
			}
		if (predicate.arrayLength >= 0) {
			node.opaque = true;
			return;
		}
		var nested = predicate.nestedConstructorIndex;
		if (nested != null) {
			var arguments = constructorArgumentTypes(predicate.type, nested);
			node.key = 'enum:$nested';
			node.arguments = arguments == null ? [] : [for (_ in arguments) new CoverageNode()];
			return;
		}
		var value = predicate.value,
			literal = value == null ? null : enumLiteral(value);
		node.key = literal != null ? 'enum:${literal.index}' : value == null ? null : constantPatternKey(value);
		if (node.key == null)
			node.opaque = true;
	}

	/** Whether `rows` match every tuple of non-null values of `types`. */
	function patternsCover(rows:Array<Array<CoverageNode>>, types:Array<CompilerType>):Bool {
		if (types.length == 0)
			return rows.length > 0;
		if (rows.length == 0)
			return false;
		var rest = types.slice(1),
			values = finiteValueKeys(types[0]),
			open = [for (row in rows) if (row[0].isWildcard()) row.slice(1)];
		// A position every row leaves open, or one with infinitely many values, is covered by its wildcards alone.
		if (values == null || open.length == rows.length)
			return patternsCover(open, rest);
		for (value in values) {
			var argumentTypes = value.indexOf("enum:") == 0 ? constructorArgumentTypes(types[0],
				Std.parseInt(value.substr(5)) ?? throw new InternalError('No constructor index in "$value"')) ?? []
				: [],
				specialized:Array<Array<CoverageNode>> = [];
			for (row in rows) {
				var node = row[0];
				if (node.isWildcard() || !node.opaque && node.key == value)
					specialized.push((node.arguments.length == argumentTypes.length ? node.arguments : [
						for (_ in argumentTypes) new CoverageNode()
					]).concat(row.slice(1)));
			}
			if (!patternsCover(specialized, argumentTypes.concat(rest)))
				return false;
		}
		return true;
	}

	/**
	 * The keys of every value of a finite type, as `enumCaseCovered` matches an argument against them: `enum:N` for each
	 * constructor of an enum, `bool:true` and `bool:false`, or a closed enum abstract's declared values. Null for any other
	 * type. A null need not be among them: whether one must be matched is SwitchNullCoverage's question.
	 */
	function finiteValueKeys(type:CompilerType):Null<Array<String>> {
		switch type {
			case TBool | TNullable(TBool):
				return ["bool:true", "bool:false"];
			default:
		}
		var name = enumName(type);
		if (name != null) {
			var declaration = session.enumDecls.get(name);
			return declaration == null
				|| declaration.cases.length == 0 ? null : [for (index in 0...declaration.cases.length) 'enum:$index'];
		}
		var closed = closedEnumAbstractValues(type);
		return closed == null || closed.length == 0 ? null : [for (value in closed) if (value.key != "null") value.key];
	}

	/**
	 * The type a switch over `subject` compares its constant cases as: Int, String, Bool, or an enum abstract over Int or
	 * String, each also nullable, when `case null` is matched apart from the value. Null for subjects without constant cases.
	 */
	public function switchConstantType(subject:CompilerType):Null<CompilerType>
		return switch subject {
			case TInt | TString | TBool: subject;
			case TNullable(inner): switchConstantType(inner);
			default: EnumAbstractValues.switchable(session, subject) ? subject : null;
		};

	/**
	 * The declared values of a closed enum abstract, keyed as switch cases are (`int:N`, `string:S`), or null when `type`
	 * is not one. Flags combine their values, so their switches have no fixed set to cover.
	 */
	/**
	 * What a switch over a closed `type` throws for a value none of its cases name: an `UnmatchedValue` when the standard
	 * library has it, else its message, as a catch tests a thrown value through `haxe.Exception` only when there is one.
	 */
	public function unmatchedValue(type:CompilerType, span:SourceSpan):TypedExpression {
		var message =
			new TypedExpression(TStringLiteral('Unmatched ${compiler.semantic.SemanticSignature.display(type)} value'),
			TString, span);
		if (!session.classDecls.exists(StdlibNames.UNMATCHED_VALUE))
			return message;
		return new TypedExpression(TNew(StdlibNames.UNMATCHED_VALUE, [message], true),
			TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.UNMATCHED_VALUE), []), span);
	}

	/** What a switch over `type` that leaves out `missing` reports: a raw-value enum's are cases, as any enum's. */
	public function missingEnumAbstractValues(type:CompilerType, missing:Array<String>):String {
		var raw = switch type {
			case TAbstract(name, _, _) | TNullable(TAbstract(name, _, _)):
				var declaration = session.declarations.abstracts.get(name.name);
				declaration != null && declaration.isRawEnum == true;
			default: false;
		};
		return raw ? 'Enum switch is missing cases: ${missing.join(", ")}'
			: 'Enum abstract switch is missing values: ${missing.join(", ")}';
	}

	public function closedEnumAbstractValues(type:CompilerType):Null<Array<{name:String, key:String}>> {
		switch type {
			case TNullable(inner):
				var values = closedEnumAbstractValues(inner);
				if (values != null)
					values.push({name: "null", key: "null"});
				return values;
			default:
		}
		var name = switch type {
			case TAbstract(name, _, _): name.name;
			default: null;
		};
		var declaration = name == null ? null : session.enumAbstractDecls.get(name);
		if (declaration == null || FlagsGenerator.conforms(session, declaration))
			return null;
		var values = [];
		for (value in declaration.values) {
			var key = constantPatternKey(EnumAbstractValues.raw(this, declaration, value));
			if (key == null)
				return null;
			values.push({name: value.name, key: key});
		}
		return values;
	}

	/**
	 * Whether `cases` cover every value of an enum (each constructor) or Bool (`true` and `false`) subject. A null subject need not
	 * be matched, as in Haxe: an enum fails with a null access, and a `Null<Bool>` is read as `false`.
	 */
	public function exhaustiveSwitch(type:CompilerType, cases:Array<TypedSwitchCase>):Bool {
		switch type {
			case TBool | TNullable(TBool):
				var seen:Map<String, Bool> = [];
				for (switchCase in cases)
					for (arm in switchCase.arms)
						if (arm.guard == null) {
							if (arm.isCatchAll)
								return true;
							var key = switchCaseKey(arm.value, []);
							if (key != null)
								seen.set(key, true);
						}
				return seen.exists("bool:true") && seen.exists("bool:false");
			default:
		}
		var enumName = enumName(type);
		if (enumName == null || !session.enumDecls.exists(enumName))
			return false;
		var enumDecl = session.enumDecls.required(enumName),
			coverageCases:Array<TypedSwitchCoverageCase> = [for (switchCase in cases) for (arm in switchCase.arms)
				{
					constructorIndex: arm.constructorIndex,
					subjectBinding: arm.subjectBinding,
					isCatchAll: arm.isCatchAll,
					guard: arm.guard,
					predicates: arm.predicates
				}];
		for (index in 0...enumDecl.cases.length)
			if (!enumCaseCovered(type, index, coverageCases))
				return false;
		return true;
	}

	/** `span` is where `type` is written: a name that fails to resolve, or resolves ambiguously, is reported there. */
	/** The declared result of `fn` (DeclarationIndex.resultType) with this body's type substitutions. */
	public function functionResultType(fn:AstFunction, span:SourceSpan):CompilerType
		return session.declarations.types.resultType(fn, context.typeSubstitutions);

	public function lowerType(type:AstType, span:SourceSpan):CompilerType
		return session.representation.semanticType(type, span, context.typeSubstitutions);

	static function requiredMapValue<T>(source:Map<String, T>, name:String):T {
		if (!source.exists(name))
			throw new InternalError('Missing map entry "$name"');
		return source.get(name);
	}

	static function isGeneric(fn:AstFunction):Bool
		return functionTypeParameters(fn).length > 0;

	public static function functionTypeParameters(fn:AstFunction):Array<String> {
		var parameters = fn.typeParameters;
		if (parameters == null)
			return [];
		return parameters;
	}

	/** The index of a `Dynamic` value, which must be an Int as Haxe requires (`d["key"]` is an error there too). */
	public function dynamicIndex(index:TypedExpression):TypedExpression
		return coerce(ConversionResolver.plainValue(index, this), TInt, "array index",
			DiagnosticCode.INDEX_OR_ITERATION);

	/**
	 * `receiver[index]` read, or with `store` `receiver[index] = value` stored, through the method its abstract declares
	 * `@:arrayAccess` (`arguments` are the index and, for a store, the value); null when it declares none.
	 */
	public function abstractIndexCall(receiver:TypedExpression, store:Bool, arguments:Array<AstExpression>,
			span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		var method = AbstractForwarding.accessMethod(session, receiver.type, store);
		if (method == null && store && AbstractForwarding.accessMethod(session, receiver.type, false) != null)
			fail(DiagnosticCode.ARRAY_REQUIRED,
				'"${compiler.semantic.SemanticSignature.display(receiver.type)}" is indexed for reads only: a store needs an @:arrayAccess method taking the index and the value',
				span);
		if (method == null)
			return null;
		var call = callResolver.typeAbstractMethodCall(receiver, method, arguments, span, scope);
		if (call == null)
			throw new InternalError('@:arrayAccess method $method was not resolved');
		return call;
	}

	public function arrayElementType(type:CompilerType, span:SourceSpan):CompilerType
		return switch type {
			case TArray(element): element;
			default:
				fail(DiagnosticCode.ARRAY_REQUIRED, "Indexing requires an Array value", span);
				TVoid;
		};

	function arrayLengthType(type:CompilerType):CompilerType
		return isArray(type) ? TInt : TVoid;

	static function isArray(type:CompilerType):Bool
		return switch type {
			case TArray(_): true;
			default: false;
		};

	static function isIterator(type:CompilerType):Bool
		return switch type {
			case TIterator(_): true;
			default: false;
		};

	static function isMap(type:CompilerType):Bool
		return switch type {
			case TMap(_, _): true;
			default: false;
		};

	public static function isEnum(type:CompilerType):Bool
		return switch type {
			case TInstance(Enum, _, _): true;
			case TNullable(inner), TAbstract(_, _, inner): isEnum(inner);
			default: false;
		};

	public static function isNullableEnum(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isEnum(inner);
			default: false;
		};

	static function isNullable(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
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

	/** Generates the `Dynamic` to structure copies requested and not in `generated` yet (`DynamicStructureGenerator`). */
	public function generateDynamicStructures(generated:Map<String, TypedFunction>):Array<TypedFunction>
		return DynamicStructureGenerator.generate(session, conversionResolver, generated);

	function registerAnonymousTypes(type:CompilerType):Void
		anonymousTypeRegistry.register(type);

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

/** One position of a switch arm's pattern, as `BodyTyper.enumCaseCovered` reads it. */
private class CoverageNode {
	/** The value matched there: `enum:N` for a constructor, a constant's key; null for a wildcard or binding. */
	public var key:Null<String> = null;

	/** A constructor's argument patterns, by field index. */
	public var arguments:Array<CoverageNode> = [];

	/** A pattern the check does not take apart (an array or structure pattern), which covers no value for certain. */
	public var opaque = false;

	public function new() {}

	public function isWildcard():Bool
		return !opaque && key == null;
}
