package compiler.semantic;

import compiler.core.InternalError;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Token;
import compiler.syntax.TokenTable;
import compiler.syntax.Token.TokenKind;
import compiler.types.DeclarationIndex;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.Type.CompilerType;
import compiler.types.DeclarationTypes.InferredSignature;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstFunction;
import compiler.core.CancellationToken;

@:nullSafety(Strict)
abstract SemanticSymbolId(String) from String to String {
	public inline function new(module:String, declaration:String)
		this = module + ":" + declaration;
}

typedef IndexedSemanticSymbol = {
	final id:SemanticSymbolId;
	final name:String;
	final kind:DeclarationKind;
	final declaration:SourceSpan;
}

private typedef PositionBinding = {
	final span:SourceSpan;
	final symbol:SemanticSymbolId;
}

typedef SemanticCompletionLocal = {
	final name:String;
	final type:CompilerType;
	final declaration:SourceSpan;
	final scope:SourceSpan;
	final depth:Int;
}

typedef SemanticCompletionContext = {
	final locals:Array<SemanticCompletionLocal>;
	final receiver:Null<CompilerType>;
	final expected:Null<CompilerType>;
}

typedef SemanticSignatureInfo = {
	final label:String;
	final parameters:Array<String>;
	final result:String;
}

typedef SemanticCallEdge = {
	final caller:SemanticSymbolId;
	final callee:SemanticSymbolId;
	final span:SourceSpan;
}

/** Where a lambda's capture comes from (`SemanticIndex.captureSources`): a local of `from`, or a capture of `from`, a lambda too. */
private typedef CaptureSource = {
	final from:String;
	final local:Null<String>;
	final capture:Null<String>;
}

/** Revision-local declaration and resolved-local facts emitted by the compiler. */
@:nullSafety(Strict)
class SemanticIndex {
	public final revision:Int;
	public final symbols:Map<String, IndexedSemanticSymbol> = [];
	public var indexingMs(default, null):Float = 0.0;

	final bindings:Array<PositionBinding> = [];

	/**
	 * Where each value a lambda captured comes from, by the lambda's name and the capture's name in it (`TLambda`'s captures, met
	 * in the function the lambda is written in): a local of that function, or a capture of it when it is a lambda too.
	 */
	final captureSources:Map<String, CaptureSource> = [];

	/**
	 * The captures a lambda used before the function it is written in was indexed, which `bindCaptured` binds once it is: a
	 * lambda can be indexed first.
	 */
	final pendingCaptures:Array<{lambda:String, name:String, span:SourceSpan}> = [];
	final references:Map<String, Array<SourceSpan>> = [];
	/** Each symbol's references by start offset, to bind a span once: no key built from the file's path. */
	final referenceStarts:Map<String, Map<Int, Array<SourceSpan>>> = [];
	final signatures:Map<String, SemanticSignatureInfo> = [];
	final callEdges:Array<SemanticCallEdge> = [];
	final completionLocals:Array<SemanticCompletionLocal> = [];
	final functionReceivers:Array<{span:SourceSpan, type:CompilerType}> = [];
	final completionTypes:Array<{span:SourceSpan, type:CompilerType}> = [];
	final declarationTypes:Map<SemanticSymbolId, CompilerType> = [];

	/** The fields declared without a type: theirs is their initializer's, indexed from the typed program (`indexTypedInitializer`). */
	final inferredFields:Map<SemanticSymbolId, Bool> = [];

	/**
	 * The types typing gave this module's unannotated fields, by key (`Owner.field`), as `DeclarationTypeTable` gave them: what the
	 * editor shows for a field declared without a type, also after a typing that failed elsewhere (`recordInferredField`).
	 */
	public final inferredFieldTypes:Map<String, CompilerType> = [];

	/** The signatures typing gave this module's unannotated functions, by key, as `DeclarationTypeTable` gave them. */
	public final inferredSignatures:Map<String, InferredSignature> = [];

	/** The module's methods and constructors by key, for the signature of one whose types typing gave (`recordInferredSignature`). */
	final declaredFunctions:Map<String, AstFunction> = [];
	final declarationSymbolsBySpan:Map<String, SemanticSymbolId> = [];

	/** The module's tokens, which bind its uses; empty in a model of its declarations alone (`EditorModels.declared`). */
	public final tokens:TokenTable;
	/** The module's name, which a program has once: the prefix of the ids of its symbols. */
	final module:String;
	var cancellation:Null<CancellationToken>;
	var currentCaller:Null<SemanticSymbolId>;
	var checkpointCount:Int = 0;

	public function new(module:String, revision:Int, declarations:DeclarationIndex, tokens:TokenTable) {
		this.module = module;
		this.revision = revision;
		this.tokens = tokens;
		var keys = [for (key in declarations.symbols.keys()) key];
		keys.sort(Reflect.compare);
		for (key in keys) {
			var declaration = declarations.symbols.get(key);
			if (declaration == null)
				throw new InternalError('Missing semantic declaration "$key"');
			var id = new SemanticSymbolId(module, declaration.id);
			symbols.set(id, {
				id: id,
				name: declaration.name,
				kind: declaration.kind,
				declaration: declaration.span
			});
			declarationSymbolsBySpan.set(spanKey(declaration.span), id);
			var binding = declarationToken(tokens, declaration.span, sourceName(declaration.name));
			if (binding != null)
				bind(id, binding.span);
		}
		for (enumDecl in declarations.enums.withoutReads())
			for (enumCase in enumDecl.cases) {
				var parameters = [for (index in 0...enumCase.params.length) {
					var parameter = enumCase.params[index];
					(parameter.name == null ? "arg" + index : parameter.name) + ":" + displayAstType(parameter.type);
				}];
				setDeclaredSignature(enumDecl.name + "." + enumCase.name,
					enumDecl.name + "." + enumCase.name + "(" + parameters.join(", ") + ")", parameters,
					enumDecl.name);
			}
		for (classDecl in declarations.classes.withoutReads())
			for (method in classDecl.methods)
				if (method.name == "new") {
					var parameters = [
						for (argument in method.arguments)
							argument.name + ":" + displayAstType(argument.type)
					];
					setDeclaredSignature(classDecl.name, classDecl.name + "(" + parameters.join(", ") + ")", parameters,
						classDecl.name);
				}
		for (fn in declarations.classes.withoutReads())
			indexDeclarationTypes(fn.name, fn.fields, fn.methods, declarations);
		for (fn in declarations.interfaces.withoutReads())
			indexDeclarationTypes(fn.name, [], fn.methods, declarations);
		for (fn in declarations.abstracts.withoutReads())
			indexDeclarationTypes(fn.name, [], fn.methods, declarations);
	}

	function indexDeclarationTypes(owner:String, fields:Array<compiler.syntax.Ast.AstField>,
			methods:Array<compiler.syntax.Ast.AstFunction>,
			declarations:DeclarationIndex):Void {
		for (field in fields) {
			var fieldType = field.type;
			if (fieldType == null)
				for (id in declarationIds(owner + "." + field.name, field.span))
					inferredFields.set(id, true);
			else
				try
					setDeclarationType(owner + "." + field.name, field.span,
						declarations.resolve(fieldType, field.span))
				catch (_:Dynamic)
					setDeclarationType(owner + "." + field.name, field.span, writtenType(fieldType));
		}
		for (method in methods) {
			declaredFunctions.set(owner + "." + method.name, method);
			// An unannotated result is the body's: typing gives it (`indexTypedFunction`, `recordInferredSignature`).
			if (!compiler.syntax.AstFunctions.isInferred(method.result))
				try
					setDeclarationType(owner + "." + method.name, method.span,
						declarations.types.resultType(method))
				catch (_:Dynamic)
					setDeclarationType(owner + "." + method.name, method.span, writtenType(method.result));
		}
	}

	/** Records the type typing gave the unannotated field `key` of this module, and indexes it as the field's type. */
	public function recordInferredField(key:String, type:CompilerType):Void {
		inferredFieldTypes.set(key, type);
		for (symbol in symbols)
			if (symbol.name == key && inferredFields.exists(symbol.id))
				declarationTypes.set(symbol.id, type);
	}

	/**
	 * Records the signature typing gave the unannotated function `key` of this module, and indexes it as the function's signature
	 * where its body was not indexed (it failed, or this build did not type it); a constructor's is also its class's.
	 */
	public function recordInferredSignature(key:String, signature:InferredSignature):Void {
		inferredSignatures.set(key, signature);
		var fn = declaredFunctions.get(key);
		if (fn == null || signature.arguments.length != fn.arguments.length)
			return;
		var parameters = [for (index in 0...fn.arguments.length) {
			var argument = fn.arguments[index], inferred = signature.arguments[index];
			sourceLocalName(argument.name) + ":"
				+ (inferred == null ? displayAstType(argument.type) : displayType(inferred));
		}],
			inferredResult = signature.result,
			result = inferredResult == null ? displayAstType(fn.result) : displayType(inferredResult);
		for (id in declarationIds(key, fn.span))
			if (!signatures.exists(id)) {
				signatures.set(id, {
					label: sourceName(key) + "(" + parameters.join(", ") + "):" + result,
					parameters: parameters,
					result: result
				});
				if (inferredResult != null)
					declarationTypes.set(id, inferredResult);
			}
		if (StringTools.endsWith(key, ".new")) {
			var owner = key.substr(0, key.length - 4);
			setDeclaredSignature(owner, owner + "(" + parameters.join(", ") + ")", parameters, owner);
		}
	}

	function setDeclarationType(name:String, span:SourceSpan, type:CompilerType):Void
		for (id in declarationIds(name, span))
			declarationTypes.set(id, type);

	/** The symbols of the declaration `name` at `span`: the one declared there, or else every symbol of that name. */
	function declarationIds(name:String, span:SourceSpan):Array<SemanticSymbolId> {
		var id = declarationSymbolsBySpan.get(spanKey(span));
		return id != null ? [id] : [for (symbol in symbols) if (symbol.name == name) symbol.id];
	}

	static inline function spanKey(span:SourceSpan):String
		return span.start + ":" + span.end;

	function setDeclaredSignature(symbolName:String, label:String, parameters:Array<String>, result:String):Void
		for (symbol in symbols)
			if (symbol.name == symbolName)
				signatures.set(symbol.id, {label: label, parameters: parameters, result: result});

	function indexInheritedConstructor(fn:TypedFunction, classId:Null<SemanticSymbolId>):Void {
		if (classId == null || signatures.exists(classId))
			return;
		var owner = fn.owner == null ? "" : fn.owner,
			parameters = [
				for (argument in fn.arguments)
					sourceLocalName(argument.local.text) + ":" + displayType(argument.type)
			];
		signatures.set(classId, {
			label: sourceName(owner) + "(" + parameters.join(", ") + ")",
			parameters: parameters,
			result: sourceName(owner)
		});
	}

	/**
	 * A call to a generic specialization depends on the generic function it was made from: editing or re-laying-out that
	 * origin drops the specialization, and only callers that know the edge are retyped to request it again.
	 */
	static function specializationOrigin(name:String):String
		return GeneratedNames.specializationOrigin(name);

	/**
		Indexes what the typed function `fn` declares, without its body: its signature and result type, which call hierarchy,
		semantic tokens and completion read of a function whose body was left out (`AnalysisRequest.indexedBodyModules`). Returns its
		symbol, if it has one.
	**/
	public function indexTypedSignature(fn:TypedFunction,
			resolve:String->Null<SemanticSymbolId>):Null<SemanticSymbolId> {
		var functionId = resolve(fn.name);
		if (functionId == null && fn.isConstructor && fn.owner != null)
			// A constructor the class inherits is not written anywhere in the module, so the class stands for it.
			indexInheritedConstructor(fn, resolve(fn.owner));
		if (functionId != null) {
			declarationTypes.set(functionId, fn.result);
			var parameters = [
				for (argument in fn.arguments)
					sourceLocalName(argument.local.text) + ":" + displayType(argument.type)
			],
				name = sourceName(fn.name);
			signatures.set(functionId, {
				label: name + "(" + parameters.join(", ") + "):" + displayType(fn.result),
				parameters: parameters,
				result: displayType(fn.result)
			});
		}
		return functionId;
	}

	/** Indexes the typed body `fn`, whose `this` is an instance of its owner, of kind `ownerKind` (an interface's for a default). */
	public function indexTypedFunction(fn:TypedFunction, resolve:String->Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>,
			?token:CancellationToken, ownerKind:compiler.types.Type.NominalKind = Class):Void {
		var started = Sys.time();
		if (token != null)
			token.check();
		cancellation = token;
		checkpoint();
		for (argument in fn.arguments) {
			declareLocal(fn, argument.local.text, fn.span);
			addCompletionLocal(argument.local.text, argument.type, fn.span, fn.span, 0);
		}
		if (fn.owner != null)
			functionReceivers.push({span: fn.span, type: TInstance(ownerKind, DeclarationId.of(fn.owner), [])});
		var functionId = indexTypedSignature(fn, resolve);
		var fnStatements = compiler.types.TypedAst.TypedAstTools.statementsOf(fn);
		declareLocals(fn, fnStatements);
		indexCompletionLocals(fnStatements, fn.span, 0);
		currentCaller = functionId;
		indexStatements(fn, fnStatements, resolve, resolveEnumCase);
		currentCaller = null;
		// The captures of lambdas indexed earlier that this function declares, or one it is written in.
		var index = pendingCaptures.length;
		while (index-- > 0) {
			var pending = pendingCaptures[index];
			if (bindCaptured(pending.lambda, pending.name, pending.span))
				pendingCaptures.splice(index, 1);
		}
		bindings.sort((left, right) -> Reflect.compare(left.span.start, right.span.start));
		checkpoint();
		cancellation = null;
		indexingMs += (Sys.time() - started) * 1000.0;
	}

	/**
	 * A declared type as it is written, where the module's own declarations do not resolve it (an imported type): its name, which
	 * navigation resolves in the workspace.
	 */
	static function writtenType(type:AstType):CompilerType
		return switch type {
			case IntType: TInt;
			case BoolType: TBool;
			case FloatType: TFloat;
			case StringType: TString;
			case VoidType: TVoid;
			case ArrayType(element): TArray(writtenType(element));
			case MapType(key, value): TMap(writtenType(key), writtenType(value));
			case NullableType(element): TNullable(writtenType(element));
			case NamedType(name),
				AppliedType(name, _): TInstance(compiler.types.Type.NominalKind.Class, DeclarationId.of(name), []);
			default: TDynamic;
		};

	public function symbolIdAt(position:Int):Null<SemanticSymbolId> {
		for (binding in bindings)
			if (position >= binding.span.start && position <= binding.span.end)
				return binding.symbol;
		return null;
	}

	public function symbolAt(position:Int):Null<IndexedSemanticSymbol> {
		var id = symbolIdAt(position);
		return id == null ? null : symbols.get(id);
	}

	public function symbol(id:SemanticSymbolId):Null<IndexedSemanticSymbol>
		return symbols.get(id);

	public function signature(id:SemanticSymbolId):Null<SemanticSignatureInfo> {
		var signature = signatures.get(id);
		if (signature != null)
			return signature;
		var symbol = symbols.get(id), declaration = symbol == null ? null : declaredFunctions.get(symbol.name);
		if (declaration == null)
			return null;
		var typeParameters = declaration.typeParameters ?? [],
			name = typeParameters.length == 0
				? declaration.name : declaration.name + "<" + typeParameters.join(", ") + ">",
			parameters = [
				for (argument in declaration.arguments)
					(argument.optional || argument.defaultValue != null ? "?" : "") + argument.name + ":"
					+ displayAstType(argument.type)
			],
			result = displayAstType(declaration.result);
		return {
			label: name + "(" + parameters.join(", ") + "):" + result,
			parameters: parameters,
			result: result
		};
	}

	public function calls():Array<SemanticCallEdge> {
		var result = callEdges.copy();
		for (caller in symbols) {
			if (caller.kind != DeclarationKind.Function && caller.kind != DeclarationKind.Member)
				continue;
			var declarationBinding = locations(caller.id);
			for (index in 0...tokens.length) {
				var token = TokenId.ofRow(index);
				if (tokens.start(token) < caller.declaration.start
					|| tokens.end(token) > caller.declaration.end
					|| tokens.kind(token) != TokenKind.Identifier
					|| index + 1 >= tokens.length
					|| tokens.kind(TokenId.ofRow(index + 1)) != TokenKind.LeftParen
					|| declarationBinding.length > 0
					&& tokens.start(token) == declarationBinding[0].start)
					continue;
				var callee = symbolIdAt(tokens.start(token));
				if (callee == null)
					continue;
				var resolvedCallee:SemanticSymbolId = callee;
				var duplicate = false;
				for (edge in result)
					if (edge.caller == caller.id && edge.callee == resolvedCallee
						&& edge.span.start == tokens.start(token)) {
						duplicate = true;
						break;
					}
				if (!duplicate)
					result.push({caller: caller.id, callee: resolvedCallee, span: tokens.span(token)});
			}
		}
		return result;
	}

	/** Index a typed field initializer under its field declaration identity. */
	/**
	 * Indexes the typed initializer of field `owner`, whose type is `type`. An unannotated field has no declared type to index
	 * before typing: its type is its initializer's, known from here.
	 */
	public function indexTypedInitializer(owner:String, type:CompilerType, expression:TypedExpression,
			resolve:String->Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>):Void {
		currentCaller = resolve(owner);
		var field = currentCaller;
		if (field != null && inferredFields.exists(field)) {
			declarationTypes.set(field, type);
			inferredFieldTypes.set(owner, type);
		}
		var synthetic:TypedFunction = {
			name: owner, role: UserFunction,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [],
			result: expression.type,
			statements: [],
			cells: [],
			cellCaptures: [],
			span: expression.span
		};
		indexExpression(synthetic, expression, resolve, resolveEnumCase);
		currentCaller = null;
	}

	public function indexTypeReferences(resolve:String->Null<SemanticSymbolId>, ?token:CancellationToken):Void {
		var started = Sys.time();
		if (token != null)
			token.check();
		cancellation = token;
		for (index in 0...tokens.length) {
			checkpoint();
			var token = TokenId.ofRow(index);
			if (tokens.kind(token) != TokenKind.Identifier || !isTypeReferenceToken(index))
				continue;
			var name = qualifiedTokenName(index), id = resolve(name);
			if (id == null)
				id = resolve(tokens.text(token));
			if (id != null)
				bind(id, tokens.span(token));
		}
		bindings.sort((left, right) -> Reflect.compare(left.span.start, right.span.start));
		checkpoint();
		cancellation = null;
		indexingMs += (Sys.time() - started) * 1000.0;
	}

	public function locations(id:SemanticSymbolId):Array<SourceSpan> {
		var result = references.get(id);
		return result == null ? [] : result.copy();
	}

	public function completionContext(position:Int, ?qualifier:String):SemanticCompletionContext {
		var visible:Map<String, SemanticCompletionLocal> = [];
		for (local in completionLocals)
			if (position >= local.declaration.start && position <= local.scope.end) {
				var existing = visible.get(local.name);
				if (existing == null
					|| local.depth > existing.depth
					|| (local.depth == existing.depth && local.declaration.start > existing.declaration.start))
					visible.set(local.name, local);
			}
		var locals = [for (local in visible) local];
		locals.sort((left, right) -> Reflect.compare(left.name, right.name));
		var receiver:Null<CompilerType> = null;
		if (qualifier != null) {
			if (qualifier == "this")
				for (candidate in functionReceivers)
					if (position >= candidate.span.start && position <= candidate.span.end)
						receiver = candidate.type;
			if (receiver == null)
				for (local in locals)
					if (local.name == qualifier)
						receiver = local.type;
		}
		var expected:Null<CompilerType> = null, expectedWidth = 0x3fffffff;
		for (candidate in completionTypes)
			if (position >= candidate.span.start && position <= candidate.span.end) {
				var width = candidate.span.end - candidate.span.start;
				if (width < expectedWidth) {
					expected = candidate.type;
					expectedWidth = width;
				}
			}
		return {locals: locals, receiver: receiver, expected: expected};
	}

	public function typeAt(position:Int):Null<CompilerType> {
		var result:Null<CompilerType> = null, width = 0x3fffffff;
		for (candidate in completionTypes)
			if (position >= candidate.span.start && position <= candidate.span.end
				&& candidate.span.end - candidate.span.start < width) {
				result = candidate.type;
				width = candidate.span.end - candidate.span.start;
			}
		for (local in completionLocals)
			if (position >= local.declaration.start && position <= local.declaration.end)
				return local.type;
		if (result != null)
			return result;
		var symbol = symbolIdAt(position);
		return symbol == null ? null : declarationTypes.get(symbol);
	}

	function addCompletionLocal(identity:String, type:CompilerType, declaration:SourceSpan, scope:SourceSpan,
			depth:Int):Void {
		var token = declarationToken(tokens, declaration, sourceLocalName(identity));
		if (token != null)
			completionLocals.push({
				name: sourceLocalName(identity),
				type: type,
				declaration: token.span,
				scope: scope,
				depth: depth
			});
	}

	function indexCompletionLocals(statements:Array<TypedStatement>, scope:SourceSpan, depth:Int):Void {
		for (statement in statements) {
			checkpoint();
			switch statement {
				case TDeclare(local, type, span):
					addCompletionLocal(local.text, type, span, scope, depth);
				case TVar(local, value, span):
					addCompletionLocal(local.text, value.type, span, scope, depth);
				case TIf(_, yes, no, span):
					indexCompletionLocals(yes, span, depth + 1);
					indexCompletionLocals(no, span, depth + 1);
				case TWhile(_, body, span), TDoWhile(body, _, span):
					indexCompletionLocals(body, span, depth + 1);
				case TForIn(keyLocal, valueLocal, iterable, body, span):
					var keyType = switch iterable.type {
						case TArray(element), TMap(element, _): element;
						default: TDynamic;
					};
					if (keyLocal != null)
						addCompletionLocal(keyLocal.text, keyType, span, span, depth + 1);
					if (valueLocal != null) {
						var valueType = switch iterable.type {
							case TMap(_, value): value;
							default: TDynamic;
						};
						addCompletionLocal(valueLocal.text, valueType, span, span, depth + 1);
					}
					indexCompletionLocals(body, span, depth + 1);
				case TTry(body, catches, span):
					indexCompletionLocals(body, span, depth + 1);
					for (caught in catches) {
						addCompletionLocal(caught.local.text, caught.type, caught.span, caught.span, depth + 1);
						indexCompletionLocals(caught.statements, caught.span, depth + 1);
					}
				case TDefer(body, span, _):
					indexCompletionLocals(body, span, depth + 1);
				case TSwitch(_, cases, fallback, _, span):
					for (item in cases) {
						// The patterns of a case bind the same names to the same locals: the first's are the case's.
						var first = item.arms[0];
						for (binding in first.bindings)
							addCompletionLocal(binding.local.text, binding.type, first.span, first.span, depth + 1);
						indexCompletionLocals(item.statements, first.span, depth + 1);
					}
					indexCompletionLocals(fallback, span, depth + 1);
				default:
			}
		}
	}

	function declareLocals(fn:TypedFunction, statements:Array<TypedStatement>):Void {
		for (statement in statements)
			switch statement {
				case TDeclare(local, _, span), TVar(local, _, span):
					declareLocal(fn, local.text, span);
				case TIf(_, yes, no, _):
					declareLocals(fn, yes);
					declareLocals(fn, no);
				case TWhile(_, body, _), TDoWhile(body, _, _), TForIn(_, _, _, body, _):
					declareLocals(fn, body);
				case TDefer(body, _, _):
					declareLocals(fn, body);
				case TTry(body, catches, _):
					declareLocals(fn, body);
					for (caught in catches)
						declareLocals(fn, caught.statements);
				case TSwitch(_, cases, fallback, _, _):
					for (item in cases)
						declareLocals(fn, item.statements);
					declareLocals(fn, fallback);
				default:
			}
	}

	function declareLocal(fn:TypedFunction, identity:String, within:SourceSpan):Void {
		if (identity == "this")
			return;
		var id = localId(fn, identity);
		if (symbols.exists(id))
			return;
		var token = declarationToken(tokens, within, sourceLocalName(identity));
		if (token == null)
			return;
		symbols.set(id, {
			id: id,
			name: sourceLocalName(identity),
			kind: DeclarationKind.Member,
			declaration: token.span
		});
		bind(id, token.span);
	}

	function indexStatements(fn:TypedFunction, statements:Array<TypedStatement>, resolve:String->Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>):Void {
		for (statement in statements)
			switch statement {
				case TVar(_, value, _), TReturn(value, _), TThrow(value, _), TExpression(value, _):
					indexExpression(fn, value, resolve, resolveEnumCase);
				case TAssign(local, value, span):
					bindLocalUse(fn, local.text, span);
					indexExpression(fn, value, resolve, resolveEnumCase);
				case TCapturedAssign(name, value, span):
					bindCapturedUse(fn, name, span);
					indexExpression(fn, value, resolve, resolveEnumCase);
				case TIncrement(local, _, _, span):
					bindLocalUse(fn, local.text, span);
				case TCapturedIncrement(name, _, _, span):
					bindCapturedUse(fn, name, span);
				case TFieldAssign(object, name, value, span):
					bindMember(resolve, object.type, name, span);
					indexExpression(fn, object, resolve, resolveEnumCase);
					indexExpression(fn, value, resolve, resolveEnumCase);
				case TIndexAssign(object, _, value, _), TMapAssign(object, _, value, _):
					indexExpression(fn, object, resolve, resolveEnumCase);
					indexExpression(fn, value, resolve, resolveEnumCase);
				case TStaticFieldAssign(owner, name, value, span):
					bindNamed(resolve, owner + "." + name, span);
					indexExpression(fn, value, resolve, resolveEnumCase);
				case TIf(condition, yes, no, _):
					indexExpression(fn, condition, resolve, resolveEnumCase);
					indexStatements(fn, yes, resolve, resolveEnumCase);
					indexStatements(fn, no, resolve, resolveEnumCase);
				case TWhile(condition, body, _):
					indexExpression(fn, condition, resolve, resolveEnumCase);
					indexStatements(fn, body, resolve, resolveEnumCase);
				case TDoWhile(body, condition, _):
					indexStatements(fn, body, resolve, resolveEnumCase);
					indexExpression(fn, condition, resolve, resolveEnumCase);
				case TForIn(_, _, iterable, body, _):
					indexExpression(fn, iterable, resolve, resolveEnumCase);
					indexStatements(fn, body, resolve, resolveEnumCase);
				case TTry(body, catches, _):
					indexStatements(fn, body, resolve, resolveEnumCase);
					for (caught in catches)
						indexStatements(fn, caught.statements, resolve, resolveEnumCase);
				case TDefer(body, _, _):
					indexStatements(fn, body, resolve, resolveEnumCase);
				case TSwitch(value, cases, fallback, _, _):
					indexExpression(fn, value, resolve, resolveEnumCase);
					for (item in cases) {
						for (arm in item.arms) {
							indexExpression(fn, arm.value, resolve, resolveEnumCase);
							bindEnumCase(resolveEnumCase, arm.enumName, arm.constructorIndex, arm.span);
						}
						indexStatements(fn, item.statements, resolve, resolveEnumCase);
					}
					indexStatements(fn, fallback, resolve, resolveEnumCase);
				default:
			}
	}

	function indexExpression(fn:TypedFunction, expression:TypedExpression, resolve:String->Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>):Void {
		var semanticReference = expression.semanticReference;
		if (semanticReference != null)
			bindNamed(resolve, semanticReference, expression.span);
		completionTypes.push({span: expression.span, type: expression.type});
		switch expression.expression {
			case TLocal(local):
				var id = localId(fn, local.text);
				var token = referenceToken(tokens, expression.span, sourceLocalName(local.text));
				if (symbols.exists(id) && token != null)
					bind(id, token.span);
			case TCaptured(name):
				bindCapturedUse(fn, name, expression.span);
			case TLambda(lambda, _, captures):
				for (capture in captures) {
					var source:Null<CaptureSource> = switch capture.source {
						case CaptureLocal(local), CaptureCellLocal(local, _): {
							from: fn.name,
							local: local.text,
							capture: null
						};
						case CaptureEnvironmentField(field), CaptureCellEnvironmentField(field, _):
							{from: fn.name, local: null, capture: field};
						case CaptureReceiver, CaptureExpression(_): null;
					}
					if (source != null)
						captureSources.set(captureKey(lambda, capture.field), source);
				}
			case TEnumDynamicBox(value, _), TEnumDynamicView(value, _), TCopy(value, _), TNullableWrap(value),
				TIntToFloat(value), TIntToInt64(value), TFloatToInt(value), TToDynamic(value), TNegate(value),
				TNot(value), TThrowExpression(value), TNoReturn(value), TCast(value), TAbiCast(value),
				TToInterface(value, _), TParameterConversion(value, _), TArrayLength(value),
				TStringLength(value):
				indexExpression(fn, value, resolve, resolveEnumCase);
			case TAdd(left, right), TSub(left, right), TMul(left, right), TDiv(left, right), TMod(left, right),
				TBitAnd(left, right), TBitXor(left, right),
				TBitOr(left, right), TShiftLeft(left, right), TShiftRight(left, right),
				TUnsignedShiftRight(left, right), TLess(left, right),
				TLessEqual(left, right), TEqual(left, right), TAnd(left, right), TOr(left, right), TIndex(left, right),
				TMapGet(left, right),
				TStringIndexOf(left, right), TStringCharAt(left, right), TStringCharCodeAt(left, right),
				TArrayPush(left, right), TArrayUnshift(left, right):
				indexExpression(fn, left, resolve, resolveEnumCase);
				indexExpression(fn, right, resolve, resolveEnumCase);
			case TConditional(condition, yes, no):
				indexExpression(fn, condition, resolve, resolveEnumCase);
				indexExpression(fn, yes, resolve, resolveEnumCase);
				indexExpression(fn, no, resolve, resolveEnumCase);
			case TBlockExpression(statements, result):
				indexStatements(fn, statements, resolve, resolveEnumCase);
				indexExpression(fn, result, resolve, resolveEnumCase);
			case TField(object, name):
				bindMember(resolve, object.type, name, expression.span);
				indexExpression(fn, object, resolve, resolveEnumCase);
			case TPostfixField(object, name, _):
				bindMember(resolve, object.type, name, expression.span);
				indexExpression(fn, object, resolve, resolveEnumCase);
			case TMethodCall(object, method, arguments):
				addCall(bindNamed(resolve, method, expression.span), expression.span, method);
				indexExpression(fn, object, resolve, resolveEnumCase);
				for (argument in arguments)
					indexExpression(fn, argument, resolve, resolveEnumCase);
			case TCollectionCall(object, _, arguments):
				indexExpression(fn, object, resolve, resolveEnumCase);
				for (argument in arguments)
					indexExpression(fn, argument, resolve, resolveEnumCase);
			case TCall(name, arguments), TCNativeCall(name, arguments):
				addCall(bindNamed(resolve, specializationOrigin(name), expression.span), expression.span, name);
				for (argument in arguments)
					indexExpression(fn, argument, resolve, resolveEnumCase);
			case TFunctionRef(name):
				bindNamed(resolve, name, expression.span);
			case TMethodRef(object, name):
				bindNamed(resolve, name, expression.span);
				indexExpression(fn, object, resolve, resolveEnumCase);
			case TClassRef(name):
				bindNamed(resolve, name, expression.span);
			case TTypeTest(value, target, _):
				indexExpression(fn, value, resolve, resolveEnumCase);
				switch target {
					case TInstance(_, declaration, _): bindNamed(resolve, declaration.name, expression.span);
					default:
				}
			case TStaticField(owner, name):
				bindNamed(resolve, owner + "." + name, expression.span);
			case TPostfixStaticField(owner, name, _):
				bindNamed(resolve, owner + "." + name, expression.span);
			case TNew(name, arguments, _):
				addCall(bindNamed(resolve, name, expression.span), expression.span, name);
				for (argument in arguments)
					indexExpression(fn, argument, resolve, resolveEnumCase);
			case TEnumLiteral(name, index):
				bindEnumCase(resolveEnumCase, name, index, expression.span);
			case TEnumConstruct(name, index, arguments):
				bindEnumCase(resolveEnumCase, name, index, expression.span);
				for (argument in arguments)
					indexExpression(fn, argument, resolve, resolveEnumCase);
			case TEnumIndex(value), TEnumField(value, _, _):
				indexExpression(fn, value, resolve, resolveEnumCase);
			case TSwitchExpression(value, cases, fallback):
				indexExpression(fn, value, resolve, resolveEnumCase);
				for (item in cases) {
					for (arm in item.arms) {
						bindEnumCase(resolveEnumCase, arm.enumName, arm.constructorIndex, arm.value.span);
						indexExpression(fn, arm.value, resolve, resolveEnumCase);
					}
					var guard = item.arms[0].guard;
					if (guard != null)
						indexExpression(fn, guard, resolve, resolveEnumCase);
					indexExpression(fn, item.result, resolve, resolveEnumCase);
				}
				if (fallback != null)
					indexExpression(fn, fallback, resolve, resolveEnumCase);
			case TClosureCall(callee, arguments):
				indexExpression(fn, callee, resolve, resolveEnumCase);
				for (argument in arguments)
					indexExpression(fn, argument, resolve, resolveEnumCase);
			case TArrayLiteral(values), TTuple(values):
				for (value in values)
					indexExpression(fn, value, resolve, resolveEnumCase);
			default:
		}
	}

	function addCall(callee:Null<SemanticSymbolId>, expression:SourceSpan, name:String):Void {
		var caller = currentCaller;
		if (caller == null || callee == null)
			return;
		var resolvedCaller:SemanticSymbolId = caller;
		var resolvedCallee:SemanticSymbolId = callee;
		var token = referenceToken(tokens, expression, sourceName(name));
		var span = token == null ? expression : token.span;
		for (edge in callEdges)
			if (edge.caller == resolvedCaller && edge.callee == resolvedCallee && edge.span.start == span.start
				&& edge.span.end == span.end)
				return;
		callEdges.push({caller: resolvedCaller, callee: resolvedCallee, span: span});
	}

	function bind(id:SemanticSymbolId, span:SourceSpan):Void {
		checkpoint();
		var locations = references.get(id);
		if (locations == null) {
			locations = [];
			references.set(id, locations);
		}
		var byStart = referenceStarts.get(id);
		if (byStart == null) {
			byStart = [];
			referenceStarts.set(id, byStart);
		}
		var known = byStart.get(span.start);
		if (known == null)
			byStart.set(span.start, known = []);
		else
			for (other in known)
				if (other.end == span.end && other.file.path == span.file.path)
					return;
		known.push(span);
		bindings.push({span: span, symbol: id});
		locations.push(span);
	}

	inline function checkpoint():Void {
		checkpointCount++;
		if ((checkpointCount & 127) == 0 && cancellation != null)
			cancellation.check();
	}

	function isTypeReferenceToken(index:Int):Bool {
		if (index <= 0)
			return false;
		var previous = tokens.kind(TokenId.ofRow(index - 1));
		if (previous == TokenKind.Colon
			|| previous == TokenKind.Extends
			|| previous == TokenKind.Implements
			|| previous == TokenKind.Less)
			return true;
		if (previous == TokenKind.Assign)
			return precededBy(TokenKind.Typedef, index);
		if (previous == TokenKind.Dot)
			return typePathStartsInContext(index);
		if (previous == TokenKind.Comma)
			return insideTypeArguments(index) || precededByEither(TokenKind.Extends, TokenKind.Implements, index);
		return precededBy(TokenKind.Import, index) && followedBy(TokenKind.Semicolon, index);
	}

	function qualifiedTokenName(index:Int):String {
		var start = index;
		while (start >= 2 && tokens.kind(TokenId.ofRow(start - 1)) == TokenKind.Dot
			&& tokens.kind(TokenId.ofRow(start - 2)) == TokenKind.Identifier)
			start -= 2;
		var parts:Array<String> = [];
		for (cursor in start...index + 1)
			if (tokens.kind(TokenId.ofRow(cursor)) == TokenKind.Identifier)
				parts.push(tokens.text(TokenId.ofRow(cursor)));
		return parts.join(".");
	}

	function typePathStartsInContext(index:Int):Bool {
		var start = index;
		while (start >= 2 && tokens.kind(TokenId.ofRow(start - 1)) == TokenKind.Dot
			&& tokens.kind(TokenId.ofRow(start - 2)) == TokenKind.Identifier)
			start -= 2;
		if (start == 0)
			return false;
		var kind = tokens.kind(TokenId.ofRow(start - 1));
		return kind == TokenKind.Colon
			|| kind == TokenKind.Extends
			|| kind == TokenKind.Implements
			|| kind == TokenKind.Less
			|| (kind == TokenKind.Assign && precededBy(TokenKind.Typedef, start))
			|| precededBy(TokenKind.Import, start);
	}

	function insideTypeArguments(index:Int):Bool {
		var depth = 0, cursor = index - 1;
		while (cursor >= 0) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case TokenKind.Greater:
					depth++;
				case TokenKind.Less:
					if (depth == 0)
						return true;
					depth--;
				case TokenKind.Semicolon, TokenKind.LeftBrace, TokenKind.RightBrace, TokenKind.Assign:
					return false;
				default:
			}
			cursor--;
		}
		return false;
	}

	function precededBy(kind:TokenKind, index:Int):Bool {
		var cursor = index - 1;
		while (cursor >= 0) {
			var candidate = tokens.kind(TokenId.ofRow(cursor));
			if (candidate == kind)
				return true;
			if (candidate == TokenKind.Semicolon || candidate == TokenKind.LeftBrace
				|| candidate == TokenKind.RightBrace)
				return false;
			cursor--;
		}
		return false;
	}

	function precededByEither(left:TokenKind, right:TokenKind, index:Int):Bool
		return precededBy(left, index) || precededBy(right, index);

	function followedBy(kind:TokenKind, index:Int):Bool {
		var cursor = index + 1;
		while (cursor < tokens.length) {
			var candidate = tokens.kind(TokenId.ofRow(cursor));
			if (candidate == kind)
				return true;
			if (candidate != TokenKind.Dot && candidate != TokenKind.Identifier)
				return false;
			cursor++;
		}
		return false;
	}

	function bindLocalUse(fn:TypedFunction, identity:String, span:SourceSpan):Void {
		var id = localId(fn, identity),
			token = referenceToken(tokens, span, sourceLocalName(identity));
		if (symbols.exists(id) && token != null)
			bind(id, token.span);
	}

	function bindNamed(resolve:String->Null<SemanticSymbolId>, name:String, span:SourceSpan):Null<SemanticSymbolId> {
		var id = resolve(name),
			token = referenceToken(tokens, span, sourceName(name));
		if (id != null) {
			if (token != null)
				bind(id, token.span);
		}
		return id;
	}

	function bindMember(resolve:String->Null<SemanticSymbolId>, type:CompilerType, name:String, span:SourceSpan):Void {
		var owner = switch type {
			case TNullable(element): memberOwner(element);
			default: memberOwner(type);
		};
		if (owner != null)
			bindNamed(resolve, owner + "." + name, span);
	}

	function bindEnumCase(resolve:(String, Int) -> Null<SemanticSymbolId>, enumName:Null<String>, index:Int,
			span:SourceSpan):Void {
		if (enumName == null || index < 0)
			return;
		var id = resolve(enumName, index);
		if (id != null) {
			var token = enumReferenceToken(tokens, span, sourceName(Std.string(id)));
			if (token != null)
				bind(id, token.span);
		}
	}

	static function enumReferenceToken(tokens:TokenTable, expression:SourceSpan, name:String):Null<Token> {
		var token = referenceToken(tokens, expression, name);
		if (token != null)
			return token;
		for (candidate in 0...tokens.length)
			if (tokens.kind(TokenId.ofRow(candidate)) == TokenKind.Identifier
				&& tokens.text(TokenId.ofRow(candidate)) == name
				&& tokens.start(TokenId.ofRow(candidate)) >= expression.end
				&& tokens.start(TokenId.ofRow(candidate)) <= expression.end + 2)
				return tokens.token(TokenId.ofRow(candidate));
		return null;
	}

	static function memberOwner(type:CompilerType):Null<String>
		return switch type {
			case TInstance(_, name, _): name.name;
			default: null;
		};

	function localId(fn:TypedFunction, identity:String):SemanticSymbolId
		return localIdIn(fn.name, identity);

	function localIdIn(functionName:String, identity:String):SemanticSymbolId
		return new SemanticSymbolId(module, 'local:$functionName:$identity');

	static function captureKey(lambda:String, name:String):String
		return lambda + "\n" + name;

	/** Binds a use of the capture `name` in `fn` (within `span`) to the local it captured, now or once that local is indexed. */
	function bindCapturedUse(fn:TypedFunction, name:String, span:SourceSpan):Void {
		var token = referenceToken(tokens, span, sourceLocalName(name));
		if (token != null && !bindCaptured(fn.name, name, token.span))
			pendingCaptures.push({lambda: fn.name, name: name, span: token.span});
	}

	/**
	 * Binds `span` to the local the capture `name` of `lambda` stands for, through the captures of the lambdas it is written in;
	 * a function's own captured local (a cell) is its local. False when that local is not indexed yet.
	 */
	function bindCaptured(lambda:String, name:String, span:SourceSpan):Bool {
		var source = captureSources.get(captureKey(lambda, name));
		if (source == null) {
			var id = localIdIn(lambda, name);
			if (!symbols.exists(id))
				return false;
			bind(id, span);
			return true;
		}
		var sourceLocal = source.local;
		if (sourceLocal != null) {
			var id = localIdIn(source.from, sourceLocal);
			if (!symbols.exists(id))
				return false;
			bind(id, span);
			return true;
		}
		var sourceCapture = source.capture;
		if (sourceCapture == null)
			return false;
		return bindCaptured(source.from, sourceCapture, span);
	}

	static inline function sourceLocalName(identity:String):String
		return compiler.ir.gen.DebugNames.stripLocalPrefix(identity);

	static function declarationToken(tokens:TokenTable, declaration:SourceSpan, name:String):Null<Token> {
		var index = tokenIndexAtOrAfter(tokens, declaration.start);
		while (index < tokens.length) {
			var token = TokenId.ofRow(index++);
			if (tokens.start(token) >= declaration.end)
				break;
			if (tokens.end(token) <= declaration.end && tokens.kind(token) == TokenKind.Identifier
				&& tokens.text(token) == name)
				return tokens.token(token);
		}
		return null;
	}

	static function referenceToken(tokens:TokenTable, expression:SourceSpan, name:String):Null<Token> {
		var index = tokenIndexAtOrAfter(tokens, expression.start);
		while (index < tokens.length) {
			var token = TokenId.ofRow(index++);
			if (tokens.start(token) >= expression.end)
				break;
			if (tokens.end(token) <= expression.end && tokens.kind(token) == TokenKind.Identifier
				&& tokens.text(token) == name)
				return tokens.token(token);
		}
		return null;
	}

	/** Find the first token whose source range starts at or after an offset. */
	static function tokenIndexAtOrAfter(tokens:TokenTable, offset:Int):Int {
		var low = 0, high = tokens.length;
		while (low < high) {
			var middle = low + ((high - low) >> 1);
			if (tokens.start(TokenId.ofRow(middle)) < offset)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	static function sourceName(name:String):String {
		var separator = name.lastIndexOf(".");
		return separator < 0 ? name : name.substr(separator + 1);
	}

	static inline function displayType(type:CompilerType):String
		return SemanticSignature.display(type);

	static function displayAstType(type:AstType):String
		return switch type {
			case IntType: "Int";
			case BoolType: "Bool";
			case FloatType: "Float";
			case StringType: "String";
			case VoidType: "Void";
			case InferredType | ErrorType(_): "_";
			case NativeAbstractType(declaration, tag): '$declaration<"$tag">';
			case NamedType(name): name;
			case AppliedType(name,
				arguments): name + "<" + [for (argument in arguments) displayAstType(argument)].join(",") + ">";
			case ArrayType(element): 'Array<${displayAstType(element)}>';
			case MapType(key, value): 'Map<${displayAstType(key)},${displayAstType(value)}>';
			case NullableType(element): 'Null<${displayAstType(element)}>';
			case FunctionType(arguments, result,
				_): "(" + [for (argument in arguments) displayAstType(argument)].join(",")
				+ ")->" + displayAstType(result);
			case AnonymousType(fields): "{"
				+ [for (field in fields)(field.optional ? "?" : "") + field.name + ":" + displayAstType(field.type)]
				.join(",")
				+ "}";
		};
}
