package compiler.semantic;

import compiler.core.QualifiedName;
import compiler.core.InternalError;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Token;
import compiler.syntax.TokenTable;
import compiler.syntax.Token.TokenKind;
import compiler.types.DeclarationIndex;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCapture;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.Type.CompilerType;
import compiler.types.DeclarationTypes.InferredSignature;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstFunction;
import compiler.core.CancellationToken;
import std.time.Clock;
import runtime.ValueText;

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

/** How a local is bound, which says what it is in scope in. */
private enum LocalBindingForm {
	Argument;
	/** In the block that holds it. */
	Declared;
	/** In the block after the parentheses that hold it. */
	Heading;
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

/**
 * What a workspace resolved each name an index read to (`SemanticIndex.keepResolutions`): what its bindings and call edges are
 * of besides its own module's tokens and typing, so a model kept across input revisions (`EditorModels`) is still what indexing
 * it again would make while each name resolves as it did.
 */
class SemanticResolutions {
	/** By name, the symbol a use, a call or a typed signature resolved to (`SemanticWorkspace.resolveSymbolId`), or null for none. */
	final symbols:Map<String, Null<SemanticSymbolId>> = [];

	/** By name, the type a type reference of the tokens resolved to (`SemanticWorkspace.resolveTypeSymbolId`). */
	final types:Map<String, Null<SemanticSymbolId>> = [];

	/** By enum name and case index (`enumKey`), the case a use resolved to (`SemanticWorkspace.resolveEnumCaseId`). */
	final enumCases:Map<String, {name:String, index:Int, id:Null<SemanticSymbolId>}> = [];

	/**
	 * Whether a name resolved to another symbol at a later read (the workspace's resolution moved between two bodies' indexing):
	 * the index binds both, and no one resolution checks it.
	 */
	var moved = false;

	public function new() {}

	public function symbol(resolve:(String) -> Null<SemanticSymbolId>, name:String):Null<SemanticSymbolId> {
		var id = resolve(name);
		note(symbols, name, id);
		return id;
	}

	public function type(resolve:(String) -> Null<SemanticSymbolId>, name:String):Null<SemanticSymbolId> {
		var id = resolve(name);
		note(types, name, id);
		return id;
	}

	public function enumCase(resolve:(String, Int) -> Null<SemanticSymbolId>, name:String,
			index:Int):Null<SemanticSymbolId> {
		var id = resolve(name, index), key = name + "\n" + index, known = enumCases.get(key);
		if (known == null)
			enumCases.set(key, {name: name, index: index, id: id});
		else if (known.id != id)
			moved = true;
		return id;
	}

	/** Whether each name read resolves as it did with these resolvers: the workspace's, the ones the index was given. */
	public function hold(resolveSymbol:(String) -> Null<SemanticSymbolId>,
			resolveType:(String) -> Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>):Bool {
		if (moved)
			return false;
		for (name => id in symbols)
			if (resolveSymbol(name) != id)
				return false;
		for (name => id in types)
			if (resolveType(name) != id)
				return false;
		for (read in enumCases)
			if (resolveEnumCase(read.name, read.index) != read.id)
				return false;
		return true;
	}

	function note(reads:Map<String, Null<SemanticSymbolId>>, name:String, id:Null<SemanticSymbolId>):Void {
		if (!reads.exists(name))
			reads.set(name, id);
		else if (reads.get(name) != id)
			moved = true;
	}
}

/** Revision-local declaration and resolved-local facts emitted by the compiler. */
class SemanticIndex {
	public var typeReferencesIndexed:Bool = false;
	public final revision:Int;
	public var symbols(get, never):Map<String, IndexedSemanticSymbol>;

	final declaredSymbols:Map<String, IndexedSemanticSymbol> = [];

	/** The declarations still to index (`indexDeclarations`); null once they are. */
	var pendingDeclarations:Null<DeclarationIndex>;
	public var indexingMs(default, null):Float = 0.0;

	final bindings:Array<PositionBinding> = [];

	/** How many of `bindings`, from the first, are in order of start (`orderBindings`); the rest were bound since. */
	var orderedBindings = 0;

	/** For each ordered binding, the greatest end of it and those before it: what a search by position (`symbolIdAt`) stops at. */
	final bindingReach:Array<Int> = [];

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
	final callEdgesByStart:Map<Int, Array<SemanticCallEdge>> = [];
	final completionLocals:Array<SemanticCompletionLocal> = [];

	/** Where the function being indexed ends: no block of it reaches further. */
	var completionFunctionEnd = 0;

	/** What the declaration part of a local's id starts with. */
	static inline final LOCAL_ID = "local:";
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

	/** What the workspace resolved each name this index read to, once kept (`keepResolutions`); null for an index that keeps none. */
	public var resolutions(default, null):Null<SemanticResolutions> = null;
	var checkpointCount:Int = 0;

	public function new(module:String, revision:Int, declarations:DeclarationIndex, tokens:TokenTable) {
		this.module = module;
		this.revision = revision;
		this.tokens = tokens;
		pendingDeclarations = declarations;
	}

	// Pure to its readers: every read finds the declarations indexed.
	@:pure function get_symbols():Map<String, IndexedSemanticSymbol> {
		indexDeclarations();
		return declaredSymbols;
	}

	/**
	 * Indexes the module's declarations before the first read of them: typing writes into the index of every module of a
	 * program (`indexTypedSignature`, `indexTypeReferences`), and an editor reads few, so indexing all of them was a fifth of its
	 * first analysis of a large workspace. What typing wrote before comes out as it would have over indexed declarations:
	 * after them in the bindings, and in place of the signatures and types they give.
	 */
	function indexDeclarations():Void {
		var pending = pendingDeclarations;
		if (pending == null)
			return;
		pendingDeclarations = null;
		var started = Clock.unixTime();
		var earlierBindings = bindings.copy(),
			earlierSignatures = [for (id => signature in signatures) {id: id, signature: signature}],
			earlierTypes = [for (id => type in declarationTypes) {id: id, type: type}],
			token = cancellation;
		bindings.truncate(0);
		references.clear();
		referenceStarts.clear();
		cancellation = null;
		addDeclarations(pending);
		for (binding in earlierBindings)
			bind(binding.symbol, binding.span);
		for (entry in earlierSignatures)
			signatures.set(entry.id, entry.signature);
		for (entry in earlierTypes)
			declarationTypes.set(entry.id, entry.type);
		cancellation = token;
		indexingMs += (Clock.unixTime() - started) * 1000.0;
	}

	function addDeclarations(declarations:DeclarationIndex):Void {
		var keys = [for (key in declarations.symbols.keys()) key];
		std.Comparison.sort(keys);
		for (key in keys) {
			var declaration = declarations.symbols.get(key);
			if (declaration == null)
				throw new InternalError('Missing semantic declaration "$key"');
			var id = new SemanticSymbolId(module, declaration.id);
			declaredSymbols.set(id, {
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

	/**
	 * Records from now on what each name this index reads resolves to (`resolutions`), for a model kept while they resolve as they
	 * did (`EditorModels`). Before any typed body, initializer or type reference is indexed: the index reads no name before.
	 */
	public function keepResolutions():Void
		resolutions = new SemanticResolutions();

	/** The symbol `resolve` resolves `name` to, recorded in `resolutions` when the index keeps them. */
	function symbolOf(resolve:(String) -> Null<SemanticSymbolId>, name:String):Null<SemanticSymbolId> {
		var kept = resolutions;
		return kept == null ? resolve(name) : kept.symbol(resolve, name);
	}

	/** The type `resolve` resolves the type reference `name` to, recorded in `resolutions` when the index keeps them. */
	function typeOf(resolve:(String) -> Null<SemanticSymbolId>, name:String):Null<SemanticSymbolId> {
		var kept = resolutions;
		return kept == null ? resolve(name) : kept.type(resolve, name);
	}

	/** The case `index` of the enum `name` as `resolve` resolves it, recorded in `resolutions` when the index keeps them. */
	function enumCaseOf(resolve:(String, Int) -> Null<SemanticSymbolId>, name:String,
			index:Int):Null<SemanticSymbolId> {
		var kept = resolutions;
		return kept == null ? resolve(name, index) : kept.enumCase(resolve, name, index);
	}

	function indexDeclarationTypes(owner:String, fields:Array<compiler.syntax.Ast.AstField>,
			methods:Array<compiler.syntax.Ast.AstFunction>,
			declarations:DeclarationIndex):Void {
		for (field in fields) {
			var fieldType = field.type;
			if (fieldType == null)
				for (id in declarationIds(owner + "." + field.name, field.span))
					inferredFields.set(id, true);
			else if (namesUndeclared(fieldType, declarations))
				setDeclarationType(owner + "." + field.name, field.span, writtenType(fieldType));
			else
				try
					setDeclarationType(owner + "." + field.name, field.span,
						declarations.resolve(fieldType, field.span))
				catch (_:Exception)
					setDeclarationType(owner + "." + field.name, field.span, writtenType(fieldType));
		}
		for (method in methods) {
			declaredFunctions.set(owner + "." + method.name, method);
			// An unannotated result is the body's: typing gives it (`indexTypedFunction`, `recordInferredSignature`).
			if (compiler.syntax.AstFunctions.isInferred(method.result))
				continue;
			if (namesUndeclared(method.result, declarations))
				setDeclarationType(owner + "." + method.name, method.span, writtenType(method.result));
			else
				try
					setDeclarationType(owner + "." + method.name, method.span,
						declarations.types.resultType(method))
				catch (_:Exception)
					setDeclarationType(owner + "." + method.name, method.span, writtenType(method.result));
		}
	}

	/**
	 * Whether `type` surely does not resolve in `declarations`, a module's own: it names a type that is neither the module's
	 * nor built in, as an imported one is, and the type as written stands for it. Asking the index to resolve it raised an
	 * error for each, which cost an editor's first analysis more than the rest of these declarations' types.
	 */
	static function namesUndeclared(type:AstType, declarations:DeclarationIndex):Bool
		return switch type {
			case ArrayType(element) | NullableType(element): namesUndeclared(element, declarations);
			case MapType(key, value): namesUndeclared(key, declarations) || namesUndeclared(value, declarations);
			case NamedType(name):
				switch name {
					case "Dynamic" | "Int64" | "Flat" | "Portable": false;
					default: name != compiler.core.StdlibNames.INT64 && name != compiler.core.StdlibNames.BYTES
						&& name != compiler.core.StdlibNames.RAW_BYTES
						&& compiler.ffi.NativeLayout.scalarTag(name) == null
						&& !compiler.runtime.PlatformAbi.isType(name)
						&& !declarations.classes.withoutReads().exists(name)
						&& !declarations.interfaces.withoutReads().exists(name)
						&& !declarations.enums.withoutReads().exists(name)
						&& !declarations.abstracts.withoutReads().exists(name)
						&& !declarations.aliases.withoutReads().exists(name)
						&& !declarations.enumAbstracts.withoutReads().exists(name);
				}
			default: false;
		};

	/** Records the type typing gave the unannotated field `key` of this module, and indexes it as the field's type. */
	public function recordInferredField(key:String, type:CompilerType):Void {
		indexDeclarations();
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
		indexDeclarations();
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
		if (key.endsWith(".new")) {
			var owner = key.removeSuffix(".new");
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
			resolve:(String) -> Null<SemanticSymbolId>):Null<SemanticSymbolId> {
		var functionId = symbolOf(resolve, fn.name);
		if (functionId == null && fn.isConstructor && fn.owner != null)
			// A constructor the class inherits is not written anywhere in the module, so the class stands for it.
			indexInheritedConstructor(fn, symbolOf(resolve, fn.owner));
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
	public function indexTypedFunction(fn:TypedFunction, resolve:(String) -> Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>,
			?token:CancellationToken, ownerKind:compiler.types.Type.NominalKind = Class):Void {
		indexDeclarations();
		var started = Clock.unixTime();
		if (token != null)
			token.check();
		cancellation = token;
		checkpoint();
		completionFunctionEnd = fn.span.end;
		for (argument in fn.arguments) {
			declareLocal(fn, argument.local.text, fn.span);
			addCompletionLocal(argument.local.text, argument.type, fn.span, fn.span, 0, Argument);
		}
		if (fn.owner != null)
			functionReceivers.push({span: fn.span, type: TInstance(ownerKind, DeclarationId.of(fn.owner), [])});
		var functionId = indexTypedSignature(fn, resolve);
		TypedAstTools.withBody(fn, body -> {
			declareLocals(fn, body, body.rootStart, body.rootCount);
			indexCompletionLocals(body, body.rootStart, body.rootCount, fn.span, 0);
			currentCaller = functionId;
			indexStatements(fn, body, body.rootStart, body.rootCount, resolve, resolveEnumCase);
			currentCaller = null;
		});
		// The captures of lambdas indexed earlier that this function declares, or one it is written in.
		var index = pendingCaptures.length;
		while (index-- > 0) {
			var pending = pendingCaptures[index];
			if (bindCaptured(pending.lambda, pending.name, pending.span))
				pendingCaptures.splice(index, 1);
		}
		checkpoint();
		cancellation = null;
		indexingMs += (Clock.unixTime() - started) * 1000.0;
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

	/**
	 * The symbol bound at `position`, a span's end included: of several spans that hold it, the one that starts first, and of
	 * those that start together, the one bound first.
	 */
	public function symbolIdAt(position:Int):Null<SemanticSymbolId> {
		indexDeclarations();
		orderBindings();
		// `bindingReach` never falls, so the first binding that reaches `position` is found by halves, and no binding before it
		// holds the position. It holds it unless it starts after it, as every binding from there on then does.
		var low = 0, high = bindings.length;
		while (low < high) {
			var middle = low + ((high - low) >> 1);
			if (bindingReach[middle] >= position)
				high = middle;
			else
				low = middle + 1;
		}
		return low < bindings.length && bindings[low].span.start <= position ? bindings[low].symbol : null;
	}

	/**
	 * Puts what was bound since the last call in its place: `bindings` by start, those of one start as they were bound. The first
	 * search does it, not the indexing: a module's bodies are indexed one at a time, and most indexes are never searched.
	 */
	function orderBindings():Void {
		if (orderedBindings == bindings.length)
			return;
		// A merge sort, for the order of equal starts.
		bindings.sort((left, right) -> left.span.start - right.span.start);
		bindingReach.truncate(0);
		var reach = -1;
		for (binding in bindings) {
			if (binding.span.end > reach)
				reach = binding.span.end;
			bindingReach.push(reach);
		}
		orderedBindings = bindings.length;
	}

	public function symbolAt(position:Int):Null<IndexedSemanticSymbol> {
		indexDeclarations();
		var id = symbolIdAt(position);
		return id == null ? null : symbols.get(id);
	}

	public function symbol(id:SemanticSymbolId):Null<IndexedSemanticSymbol>
		return symbols.get(id);

	/** Whether `symbol`, a member this module declares, is a method or a constructor rather than a field. */
	public function declaresMethod(symbol:IndexedSemanticSymbol):Bool {
		indexDeclarations();
		return declaredFunctions.exists(symbol.name);
	}

	public function signature(id:SemanticSymbolId):Null<SemanticSignatureInfo> {
		indexDeclarations();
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
		indexDeclarations();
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
					|| (declarationBinding.length > 0
					&& tokens.start(token) == declarationBinding[0].start))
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
	public function indexTypedInitializer(owner:String, type:CompilerType, initializer:TypedBody,
			resolve:(String) -> Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>):Void {
		indexDeclarations();
		currentCaller = symbolOf(resolve, owner);
		var field = currentCaller;
		if (field != null && inferredFields.exists(field)) {
			declarationTypes.set(field, type);
			inferredFieldTypes.set(owner, type);
		}
		var rootExpr = TypedBody.initializerExpr(initializer),
			synthetic:TypedFunction = {
				name: owner, role: UserFunction,
				owner: null,
				isStatic: true,
				isConstructor: false,
				arguments: [],
				result: initializer.types[initializer.exprTypeAt(rootExpr)],
				cells: [],
				cellCaptures: [],
				span: initializer.decodeExprSpan(rootExpr)
			};
		indexExpression(synthetic, initializer, rootExpr, resolve, resolveEnumCase);
		currentCaller = null;
	}

	public function indexTypeReferences(resolve:(String) -> Null<SemanticSymbolId>, ?token:CancellationToken):Void {
		typeReferencesIndexed = true;
		var started = Clock.unixTime();
		if (token != null)
			token.check();
		cancellation = token;
		for (index in 0...tokens.length) {
			checkpoint();
			var token = TokenId.ofRow(index);
			if (tokens.kind(token) != TokenKind.Identifier || !isTypeReferenceToken(index))
				continue;
			var name = qualifiedTokenName(index), id = typeOf(resolve, name);
			if (id == null)
				id = typeOf(resolve, tokens.text(token));
			if (id != null)
				bind(id, tokens.span(token));
		}
		checkpoint();
		cancellation = null;
		indexingMs += (Clock.unixTime() - started) * 1000.0;
	}

	/** Where the symbol `id` was bound first, which for one this module declares is its name there; null when nothing is bound to it. */
	public function firstLocation(id:SemanticSymbolId):Null<SourceSpan> {
		indexDeclarations();
		var bound = references.get(id);
		return bound == null || bound.length == 0 ? null : bound[0];
	}

	public function locations(id:SemanticSymbolId):Array<SourceSpan> {
		indexDeclarations();
		var result = references.get(id);
		return result == null ? [] : result.copy();
	}

	/** Locals declared in typed bodies, with their declaration name spans and inferred/declared types. */
	public function declaredLocals():Array<SemanticCompletionLocal>
		return completionLocals;

	public function completionContext(position:Int, ?qualifier:String):SemanticCompletionContext {
		indexDeclarations();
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
		locals.sort((left, right) -> std.Comparison.compare(left.name, right.name));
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
			if (receiver == null)
				receiver = bareFieldType(position, qualifier);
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

	/** The type of the field `name` of the class whose function holds `position`, which is read there without `this`. */
	function bareFieldType(position:Int, name:String):Null<CompilerType> {
		var owner = classAt(position);
		return owner == null ? null : memberType(owner, name);
	}

	/** The class or other nominal type whose function holds `position`, by its declaration's name; null outside any. */
	public function classAt(position:Int):Null<String> {
		indexDeclarations();
		var owner:Null<String> = null;
		for (candidate in functionReceivers)
			if (position >= candidate.span.start && position <= candidate.span.end)
				switch candidate.type {
					case TInstance(_, declaration, _): owner = declaration.name;
					default:
				}
		return owner;
	}

	/** The type of the field `name` that `owner`, a type of this module, declares; null for none, and for a method. */
	public function memberType(owner:String, name:String):Null<CompilerType> {
		indexDeclarations();
		var field = owner + "." + name;
		// A method of that name is no value: its declared type is its result.
		if (declaredFunctions.exists(field))
			return null;
		for (symbol in symbols)
			if (symbol.name == field && symbol.kind == DeclarationKind.Member)
				return declarationTypes.get(symbol.id);
		return null;
	}

	/**
	 * The types recorded for exactly the source from `start` to `end`: an expression's own, those of the conversions to what
	 * takes it, which come first, and those of what lowering wrote there.
	 */
	public function typesAcross(start:Int, end:Int):Array<CompilerType> {
		indexDeclarations();
		return [
			for (candidate in completionTypes)
				if (candidate.span.start == start && candidate.span.end == end)
				candidate.type
		];
	}

	public function typeAt(position:Int):Null<CompilerType> {
		indexDeclarations();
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

	function addCompletionLocal(identity:String, type:CompilerType, declaration:SourceSpan, statement:SourceSpan,
			depth:Int, binding:LocalBindingForm):Void {
		var token = declarationToken(tokens, declaration, sourceLocalName(identity));
		if (token == null)
			return;
		var end = switch binding {
			// An argument is in scope in the whole function.
			case Argument: statement.end;
			case Declared: blockEnd(token.span.end, statement.end);
			case Heading: headedBlockEnd(token.span.end, statement.end);
		};
		completionLocals.push({
			name: sourceLocalName(identity),
			type: type,
			declaration: token.span,
			scope: new SourceSpan(token.span.file, token.span.start, end),
			depth: depth
		});
	}

	/**
	 * Where the block holding `offset` ends: at the brace closing it, or at the next case of the switch it is a case of. A
	 * statement's span ends with its last statement, before that brace. `otherwise` for a block that is not closed in the
	 * function.
	 */
	function blockEnd(offset:Int, otherwise:Int):Int {
		var index = tokenIndexAtOrAfter(tokens, offset), depth = 0;
		while (index < tokens.length) {
			var token = TokenId.ofRow(index++);
			if (tokens.start(token) >= completionFunctionEnd)
				break;
			switch tokens.kind(token) {
				case LeftBrace:
					depth++;
				case RightBrace:
					if (depth == 0)
						return tokens.start(token);
					depth--;
				case Case | Default if (depth == 0):
					return tokens.start(token);
				default:
			}
		}
		return otherwise;
	}

	/**
	 * Where the scope of a name bound in the parentheses of a `for` or a `catch` ends: with the block that follows them, or
	 * with the statement (`otherwise`) when no block does.
	 */
	function headedBlockEnd(offset:Int, otherwise:Int):Int {
		var index = tokenIndexAtOrAfter(tokens, offset), depth = 0;
		while (index < tokens.length) {
			var token = TokenId.ofRow(index++);
			switch tokens.kind(token) {
				case LeftParen:
					depth++;
				case RightParen:
					if (depth == 0)
						return index < tokens.length && tokens.kind(TokenId.ofRow(index)) == LeftBrace
							? blockEnd(tokens.end(TokenId.ofRow(index)), otherwise) : otherwise;
					depth--;
				default:
			}
		}
		return otherwise;
	}

	function indexCompletionLocals(body:TypedBody, start:Int, count:Int, scope:SourceSpan, depth:Int):Void {
		for (i in 0...count) {
			checkpoint();
			var id:TypedStmtId = body.poolAt(start + i);
			switch body.stmtKindAt(id) {
				case SDeclare:
					addCompletionLocal(body.locals[body.stmtArg0At(id)].text, body.types[body.stmtArg1At(id)],
						body.decodeStmtSpan(id), scope, depth, Declared);
				case SVar:
					addCompletionLocal(body.locals[body.stmtArg0At(id)].text,
						body.types[body.exprTypeAt(body.stmtArg1At(id))], body.decodeStmtSpan(id), scope, depth,
						Declared);
				case SIf:
					var span = body.decodeStmtSpan(id);
					var meta = body.stmtArg1At(id);
					indexCompletionLocals(body, body.poolAt(meta), body.poolAt(meta + 1), span, depth + 1);
					indexCompletionLocals(body, body.poolAt(meta + 2), body.poolAt(meta + 3), span, depth + 1);
				case SWhile | SDoWhile:
					indexCompletionLocals(body, body.stmtArg1At(id), body.stmtArg2At(id), body.decodeStmtSpan(id),
						depth + 1);
				case SForIn:
					var span = body.decodeStmtSpan(id);
					var iterableType = body.types[body.exprTypeAt(body.stmtArg0At(id))];
					var meta = body.stmtArg1At(id);
					var kId = body.poolAt(meta), vId = body.poolAt(meta + 1);
					if (kId >= 0) {
						var keyType = switch iterableType {
							case TArray(element), TMap(element, _): element;
							default: TDynamic;
						};
						addCompletionLocal(body.locals[kId].text, keyType, span, span, depth + 1, Heading);
					}
					if (vId >= 0) {
						var valueType = switch iterableType {
							case TMap(_, value): value;
							default: TDynamic;
						};
						addCompletionLocal(body.locals[vId].text, valueType, span, span, depth + 1, Heading);
					}
					indexCompletionLocals(body, body.poolAt(meta + 2), body.poolAt(meta + 3), span, depth + 1);
				case STry:
					var span = body.decodeStmtSpan(id);
					indexCompletionLocals(body, body.stmtArg0At(id), body.stmtArg1At(id), span, depth + 1);
					var meta = body.stmtArg2At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var caught = catchTable[cStart + j];
							var caughtSpan = new SourceSpan(body.files[caught.spanFile], caught.spanStart,
								caught.spanEnd);
							addCompletionLocal(body.locals[caught.local].text, body.types[caught.type], caughtSpan,
								caughtSpan, depth + 1, Heading);
							indexCompletionLocals(body, caught.stmtsStart, caught.stmtsCount, caughtSpan, depth + 1);
						}
				case SDefer:
					indexCompletionLocals(body, body.stmtArg0At(id), body.stmtArg1At(id), body.decodeStmtSpan(id),
						depth + 1);
				case SSwitch:
					var span = body.decodeStmtSpan(id);
					var meta = body.stmtArg1At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchCases;
					var armTable = coldData == null ? null : coldData.switchArms;
					if (caseTable != null && armTable != null)
						for (j in 0...cCount) {
							var item = caseTable[cStart + j];
							// The patterns of a case bind the same names to the same locals: the first's are the case's.
							var first = armTable[item.armsStart];
							var firstSpan = new SourceSpan(body.files[first.spanFile], first.spanStart, first.spanEnd);
							for (binding in first.bindings)
								addCompletionLocal(binding.local.text, binding.type, firstSpan, firstSpan, depth + 1,
									Declared);
							indexCompletionLocals(body, item.stmtsStart, item.stmtsCount, firstSpan, depth + 1);
						}
					indexCompletionLocals(body, body.poolAt(meta + 2), body.poolAt(meta + 3), span, depth + 1);
				default:
			}
		}
	}

	function declareLocals(fn:TypedFunction, body:TypedBody, start:Int, count:Int):Void {
		for (i in 0...count) {
			var id:TypedStmtId = body.poolAt(start + i);
			switch body.stmtKindAt(id) {
				case SDeclare | SVar:
					declareLocal(fn, body.locals[body.stmtArg0At(id)].text, body.decodeStmtSpan(id));
				case SIf:
					var meta = body.stmtArg1At(id);
					declareLocals(fn, body, body.poolAt(meta), body.poolAt(meta + 1));
					declareLocals(fn, body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				case SWhile | SDoWhile:
					declareLocals(fn, body, body.stmtArg1At(id), body.stmtArg2At(id));
				case SForIn:
					var meta = body.stmtArg1At(id);
					declareLocals(fn, body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				case SDefer:
					declareLocals(fn, body, body.stmtArg0At(id), body.stmtArg1At(id));
				case STry:
					declareLocals(fn, body, body.stmtArg0At(id), body.stmtArg1At(id));
					var meta = body.stmtArg2At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var caught = catchTable[cStart + j];
							declareLocals(fn, body, caught.stmtsStart, caught.stmtsCount);
						}
				case SSwitch:
					var meta = body.stmtArg1At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchCases;
					if (caseTable != null)
						for (j in 0...cCount) {
							var item = caseTable[cStart + j];
							declareLocals(fn, body, item.stmtsStart, item.stmtsCount);
						}
					declareLocals(fn, body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				default:
			}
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

	function indexStatements(fn:TypedFunction, body:TypedBody, start:Int, count:Int,
			resolve:(String) -> Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>):Void {
		for (i in 0...count) {
			var id:TypedStmtId = body.poolAt(start + i);
			switch body.stmtKindAt(id) {
				case SVar:
					indexExpression(fn, body, body.stmtArg1At(id), resolve, resolveEnumCase);
				case SReturn | SThrow | SExpression:
					indexExpression(fn, body, body.stmtArg0At(id), resolve, resolveEnumCase);
				case SAssign:
					bindLocalUse(fn, body.locals[body.stmtArg0At(id)].text, body.decodeStmtSpan(id));
					indexExpression(fn, body, body.stmtArg1At(id), resolve, resolveEnumCase);
				case SCapturedAssign:
					bindCapturedUse(fn, body.strings[body.stmtArg0At(id)], body.decodeStmtSpan(id));
					indexExpression(fn, body, body.stmtArg1At(id), resolve, resolveEnumCase);
				case SIncrement:
					bindLocalUse(fn, body.locals[body.stmtArg0At(id)].text, body.decodeStmtSpan(id));
				case SCapturedIncrement:
					bindCapturedUse(fn, body.strings[body.stmtArg0At(id)], body.decodeStmtSpan(id));
				case SFieldAssign:
					var objId:TypedExprId = body.stmtArg0At(id);
					bindMember(resolve, body.types[body.exprTypeAt(objId)], body.strings[body.stmtArg1At(id)],
						body.decodeStmtSpan(id));
					indexExpression(fn, body, objId, resolve, resolveEnumCase);
					indexExpression(fn, body, body.stmtArg2At(id), resolve, resolveEnumCase);
				case SIndexAssign | SMapAssign:
					indexExpression(fn, body, body.stmtArg0At(id), resolve, resolveEnumCase);
					indexExpression(fn, body, body.stmtArg2At(id), resolve, resolveEnumCase);
				case SStaticFieldAssign:
					bindNamed(resolve, body.strings[body.stmtArg0At(id)] + "." + body.strings[body.stmtArg1At(id)],
						body.decodeStmtSpan(id));
					indexExpression(fn, body, body.stmtArg2At(id), resolve, resolveEnumCase);
				case SIf:
					indexExpression(fn, body, body.stmtArg0At(id), resolve, resolveEnumCase);
					var meta = body.stmtArg1At(id);
					indexStatements(fn, body, body.poolAt(meta), body.poolAt(meta + 1), resolve, resolveEnumCase);
					indexStatements(fn, body, body.poolAt(meta + 2), body.poolAt(meta + 3), resolve, resolveEnumCase);
				case SWhile:
					indexExpression(fn, body, body.stmtArg0At(id), resolve, resolveEnumCase);
					indexStatements(fn, body, body.stmtArg1At(id), body.stmtArg2At(id), resolve, resolveEnumCase);
				case SDoWhile:
					indexStatements(fn, body, body.stmtArg1At(id), body.stmtArg2At(id), resolve, resolveEnumCase);
					indexExpression(fn, body, body.stmtArg0At(id), resolve, resolveEnumCase);
				case SForIn:
					indexExpression(fn, body, body.stmtArg0At(id), resolve, resolveEnumCase);
					var meta = body.stmtArg1At(id);
					indexStatements(fn, body, body.poolAt(meta + 2), body.poolAt(meta + 3), resolve, resolveEnumCase);
				case STry:
					indexStatements(fn, body, body.stmtArg0At(id), body.stmtArg1At(id), resolve, resolveEnumCase);
					var meta = body.stmtArg2At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var caught = catchTable[cStart + j];
							indexStatements(fn, body, caught.stmtsStart, caught.stmtsCount, resolve, resolveEnumCase);
						}
				case SDefer:
					indexStatements(fn, body, body.stmtArg0At(id), body.stmtArg1At(id), resolve, resolveEnumCase);
				case SSwitch:
					indexExpression(fn, body, body.stmtArg0At(id), resolve, resolveEnumCase);
					var meta = body.stmtArg1At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchCases;
					var armTable = coldData == null ? null : coldData.switchArms;
					if (caseTable != null)
						for (j in 0...cCount) {
							var item = caseTable[cStart + j];
							if (armTable != null)
								for (k in 0...item.armsCount) {
									var arm = armTable[item.armsStart + k];
									indexExpression(fn, body, arm.valueExpr, resolve, resolveEnumCase);
									var enumName = arm.enumName < 0 ? null : body.strings[arm.enumName];
									var armSpan = new SourceSpan(body.files[arm.spanFile], arm.spanStart, arm.spanEnd);
									bindEnumCase(resolveEnumCase, enumName, arm.constructorIndex, armSpan);
								}
							indexStatements(fn, body, item.stmtsStart, item.stmtsCount, resolve, resolveEnumCase);
						}
					indexStatements(fn, body, body.poolAt(meta + 2), body.poolAt(meta + 3), resolve, resolveEnumCase);
				default:
			}
		}
	}

	function indexExpression(fn:TypedFunction, body:TypedBody, id:TypedExprId,
			resolve:(String) -> Null<SemanticSymbolId>,
			resolveEnumCase:(String, Int) -> Null<SemanticSymbolId>):Void {
		var span = body.decodeExprSpan(id);
		var extraIdx = body.exprExtraAt(id);
		if (extraIdx >= 0) {
			var coldData = body.cold;
			if (coldData != null && coldData.extras != null) {
				var semRef = coldData.extras[extraIdx].semanticReference;
				if (semRef >= 0)
					bindNamed(resolve, body.strings[semRef], span);
			}
		}
		completionTypes.push({span: span, type: body.types[body.exprTypeAt(id)]});
		switch body.exprKindAt(id) {
			case KLocal:
				var local = body.locals[body.exprArg0At(id)];
				var sym = localId(fn, local.text);
				var localName = sourceLocalName(local.text);
				var token = referenceToken(tokens, span, localName);
				if (symbols.exists(sym)) {
					if (token != null)
						bind(sym, token.span);
					else if (span.end - span.start == localName.byteLength()
						&& span.file.utf8LengthAt(span.start, localName) == localName.byteLength())
						bind(sym, span);
				}
			case KCaptured:
				bindCapturedUse(fn, body.strings[body.exprArg0At(id)], span);
			case KLambda:
				var lambda = body.strings[body.exprArg0At(id)];
				var meta = body.exprAuxAt(id);
				var coldData = body.cold;
				var capTable = coldData == null ? null : coldData.captures;
				if (meta >= 0 && capTable != null) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					for (i in 0...cCount) {
						var capture = capTable[cStart + i];
						var source:Null<CaptureSource> = switch capture.sourceKind {
							case TypedBodyCapture.SRC_LOCAL | TypedBodyCapture.SRC_CELL_LOCAL: {
								from: fn.name,
								local: body.locals[capture.sourceArg0].text,
								capture: null
							};
							case TypedBodyCapture.SRC_ENV_FIELD | TypedBodyCapture.SRC_CELL_ENV_FIELD:
								{from: fn.name, local: null, capture: body.strings[capture.sourceArg0]};
							default: null;
						};
						if (source != null)
							captureSources.set(captureKey(lambda, body.strings[capture.field]), source);
					}
				}
			case KEnumDynamicBox | KEnumDynamicView | KCopy | KNullableWrap | KIntToFloat | KIntToInt64 | KFloatToInt
				| KToDynamic | KNegate | KNot | KThrowExpression | KNoReturn | KCast | KAbiCast | KToInterface
				| KParameterConversion | KArrayLength | KStringLength | KEnumIndex | KEnumField:
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KEqual | KAnd | KOr | KIndex | KMapGet | KStringIndexOf
				| KStringCharAt | KStringCharCodeAt | KArrayPush | KArrayUnshift:
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
				indexExpression(fn, body, body.exprArg1At(id), resolve, resolveEnumCase);
			case KConditional:
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
				indexExpression(fn, body, body.exprArg1At(id), resolve, resolveEnumCase);
				indexExpression(fn, body, body.exprAuxAt(id), resolve, resolveEnumCase);
			case KBlockExpression:
				indexStatements(fn, body, body.exprArg0At(id), body.exprArg1At(id), resolve, resolveEnumCase);
				indexExpression(fn, body, body.exprAuxAt(id), resolve, resolveEnumCase);
			case KField | KPostfixField:
				var objId:TypedExprId = body.exprArg0At(id);
				bindMember(resolve, body.types[body.exprTypeAt(objId)], body.strings[body.exprArg1At(id)], span);
				indexExpression(fn, body, objId, resolve, resolveEnumCase);
			case KMethodCall:
				var method = body.strings[body.exprArg1At(id)];
				addCall(bindNamed(resolve, method, span), span, method);
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						indexExpression(fn, body, body.poolAt(aStart + i), resolve, resolveEnumCase);
				}
			case KCollectionCall:
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						indexExpression(fn, body, body.poolAt(aStart + i), resolve, resolveEnumCase);
				}
			case KCall | KCNativeCall:
				var name = body.strings[body.exprArg0At(id)];
				addCall(bindNamed(resolve, specializationOrigin(name), span), span, name);
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					indexExpression(fn, body, body.poolAt(aStart + i), resolve, resolveEnumCase);
			case KFunctionRef | KClassRef:
				bindNamed(resolve, body.strings[body.exprArg0At(id)], span);
			case KMethodRef:
				bindNamed(resolve, body.strings[body.exprArg1At(id)], span);
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
			case KTypeTest:
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
				switch body.types[body.exprArg1At(id)] {
					case TInstance(_, declaration, _): bindNamed(resolve, declaration.name, span);
					default:
				}
			case KStaticField | KPostfixStaticField:
				bindNamed(resolve, body.strings[body.exprArg0At(id)] + "." + body.strings[body.exprArg1At(id)], span);
			case KNew:
				var name = body.strings[body.exprArg0At(id)];
				addCall(bindNamed(resolve, name, span), span, name);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						indexExpression(fn, body, body.poolAt(aStart + i), resolve, resolveEnumCase);
				}
			case KEnumLiteral:
				bindEnumCase(resolveEnumCase, body.strings[body.exprArg0At(id)], body.exprArg1At(id), span);
			case KEnumConstruct:
				bindEnumCase(resolveEnumCase, body.strings[body.exprArg0At(id)], body.exprArg1At(id), span);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						indexExpression(fn, body, body.poolAt(aStart + i), resolve, resolveEnumCase);
				}
			case KSwitchExpression:
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
				var meta = body.exprAuxAt(id);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchExprCases;
				var armTable = coldData == null ? null : coldData.switchArms;
				if (meta >= 0 && caseTable != null) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					for (i in 0...cCount) {
						var item = caseTable[cStart + i];
						if (armTable != null) {
							for (j in 0...item.armsCount) {
								var arm = armTable[item.armsStart + j];
								var enumName = arm.enumName < 0 ? null : body.strings[arm.enumName];
								bindEnumCase(resolveEnumCase, enumName, arm.constructorIndex,
									body.decodeExprSpan(arm.valueExpr));
								indexExpression(fn, body, arm.valueExpr, resolve, resolveEnumCase);
							}
							var guard = armTable[item.armsStart].guardExpr;
							if (guard != TypedExprId.NONE)
								indexExpression(fn, body, guard, resolve, resolveEnumCase);
						}
						indexExpression(fn, body, item.resultExpr, resolve, resolveEnumCase);
					}
				}
				var fallback = body.exprArg1At(id);
				if (fallback != TypedExprId.NONE)
					indexExpression(fn, body, fallback, resolve, resolveEnumCase);
			case KClosureCall:
				indexExpression(fn, body, body.exprArg0At(id), resolve, resolveEnumCase);
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					indexExpression(fn, body, body.poolAt(aStart + i), resolve, resolveEnumCase);
			case KArrayLiteral | KTuple:
				var aStart = body.exprArg0At(id), aCount = body.exprArg1At(id);
				for (i in 0...aCount)
					indexExpression(fn, body, body.poolAt(aStart + i), resolve, resolveEnumCase);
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
		var atStart = callEdgesByStart.get(span.start);
		if (atStart == null) {
			atStart = [];
			callEdgesByStart.set(span.start, atStart);
		} else {
			for (edge in atStart)
				if (edge.caller == resolvedCaller && edge.callee == resolvedCallee && edge.span.end == span.end)
					return;
		}
		var edge:SemanticCallEdge = {caller: resolvedCaller, callee: resolvedCallee, span: span};
		atStart.push(edge);
		callEdges.push(edge);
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

	function bindNamed(resolve:(String) -> Null<SemanticSymbolId>, name:String,
			span:SourceSpan):Null<SemanticSymbolId> {
		var id = symbolOf(resolve, name),
			shortName = sourceName(name),
			token = referenceToken(tokens, span, shortName);
		if (id != null) {
			if (token != null)
				bind(id, token.span);
			else if (span.end - span.start == shortName.byteLength()
				&& span.file.utf8LengthAt(span.start, shortName) == shortName.byteLength())
				bind(id, span);
		}
		return id;
	}

	function bindMember(resolve:(String) -> Null<SemanticSymbolId>, type:CompilerType, name:String,
			span:SourceSpan):Void {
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
		var id = enumCaseOf(resolve, enumName, index);
		if (id != null) {
			var token = enumReferenceToken(tokens, span, sourceName(ValueText.of(id)));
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
		return new SemanticSymbolId(module, LOCAL_ID + '$functionName:$identity');

	/** Whether `id` is a local or a parameter of a function, which is no declaration of its module. */
	public static function isLocal(id:SemanticSymbolId):Bool
		return (id:String).contains(":" + LOCAL_ID);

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
		return QualifiedName.last(name);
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
