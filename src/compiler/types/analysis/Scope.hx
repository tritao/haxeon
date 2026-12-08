package compiler.types.analysis;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import haxe.ds.ObjectMap;

/** Resolved local binding identity and its declared semantic type. */
/** A local declared as a function that is never reassigned, so a call through it runs exactly this body. */
typedef LocalFunction = {
	final arguments:Array<AstArgument>;
	final body:Array<AstStatement>;

	/** Locals visible where it was declared: assigning one of them changes no object, so it is no effect on flow facts. */
	final outerLocals:Array<String>;

	/** The scope it was declared in, where the free names of its body resolve. */
	final ?declaredIn:Scope;

	/** Declared `inline`: it has no value, and each call is its body (`LocalInlineFunctions`). */
	final ?isInline:Bool;

	/** An inline function's declared result type, when it has one. */
	final ?result:AstType;

	/** An inline function's span, which a call of it from its own body is in. */
	final ?span:SourceSpan;

	final ?generic:compiler.types.typing.LocalGenericFunction;
}

/** A local as the typer knows it: its name, declaration, binding id and the facts recorded about it. */
typedef LocalBinding = {
	final source:String;

	/** The declaration's identity, as `BindingWalker` names it; see `MapPrivacy`. */
	final declaration:String;

	final declared:CompilerType;
	final id:String;

	/** The local the typed tree names this binding by. */
	final local:TypedLocal;

	final receiver:Bool;
	final localFunction:Null<LocalFunction>;
	var scoped:Bool;
	var keyPathConstant:Null<String>;

	/** The index of the constructor without arguments a never-reassigned local holds, or null. */
	var knownConstructor:Null<Int>;

	/**
	 * Whether this is a parameter declared as an iteration structure that a specialized body holds as the concrete
	 * collection it was given (`GenericInstantiation.ITERATION_ARGUMENT`).
	 */
	var iterationParameter:Bool;

	/** The temporary the typer declared this local as, which generated syntax reads it by; null for a source local. */
	final temporary:Null<TemporaryLocal>;
}

/**
 * The locals a scope defines, in definition order, found by name or binding id. Most scopes define a few, which a scan finds
 * sooner than a hash; a scope with more gets maps.
 */
private class ScopeDefinitions {
	static inline final SCAN_LIMIT = 8;

	public final valueList:Array<LocalBinding> = [];

	var byName:Null<Map<String, LocalBinding>> = null;

	/** The first value defined with each binding id. */
	var byId:Null<Map<String, LocalBinding>> = null;

	public function new() {}

	public function named(name:String):Null<LocalBinding> {
		var map = byName;
		if (map != null)
			return map.get(name);
		for (value in valueList)
			if (value.source == name)
				return value;
		return null;
	}

	public function withId(id:String):Null<LocalBinding> {
		var map = byId;
		if (map != null)
			return map.get(id);
		for (value in valueList)
			if (value.id == id)
				return value;
		return null;
	}

	/** Adds `value`, whose name this scope does not define yet. */
	public function add(value:LocalBinding):Void {
		valueList.push(value);
		var names = byName, ids = byId;
		if (names != null && ids != null) {
			names.set(value.source, value);
			if (!ids.exists(value.id))
				ids.set(value.id, value);
		} else if (valueList.length > SCAN_LIMIT) {
			names = [];
			ids = [];
			for (each in valueList) {
				names.set(each.source, each);
				if (!ids.exists(each.id))
					ids.set(each.id, each);
			}
			byName = names;
			byId = ids;
		}
	}
}

/** The locals a scope (a lambda's) captures, and how they are stored. */
private class ScopeCaptures {
	public final captures:Map<String, Bool> = [];
	public final storageTypes:Map<String, CompilerType> = [];
	public final cellCaptures:Map<String, Bool> = [];
	public final cellClasses:Map<String, String> = [];

	public function new() {}
}

/**
 * Lexical bindings, definite assignment, flow facts, and capture decisions.
 * Child scopes preserve stable binding IDs while maintaining branch-local facts.
 */
/** The visible locals as a loop sees them on entry (`Scope.loopLocals`). */
typedef LoopLocals = {
	/** The innermost binding of each name, innermost first (as `Scope.visibleBindings`). */
	final innermost:Array<LocalBinding>;

	/** The source name of every visible local, outermost first (as `Scope.visibleLocalNames`). */
	final names:Array<String>;

	/** The names of the visible locals that are maps only this function can reach. */
	final privateMaps:Array<String>;

	/** The names whose innermost binding is declared an array. */
	final arrays:Array<String>;

	/** The names whose innermost binding is declared a map with String or Int keys. */
	final primitiveMaps:Array<String>;
}

class Scope {
	final parent:Null<Scope>;
	final facts:FlowFacts;

	/** The outermost scope of the function or lambda, which holds its bindings by declaration (`bindingOf`). */
	final root:Scope;

	/** On the root: every binding defined in the function or lambda, by declaration key; the last definition wins. */
	var byDeclaration:Null<Map<String, LocalBinding>> = null;

	/** On the root: the binding of each temporary the typer introduced (`TemporaryLocal`), by the temporary itself. */
	var byTemporary:Null<ObjectMap<TemporaryLocal, LocalBinding>> = null;

	/** On the root: the receiver (`this`), a method's or the one a lambda captures. */
	var receiver:Null<LocalBinding> = null;

	/** False for a scope whose bindings nothing reads by declaration (`alternative`). */
	var entersBindings = true;

	/**
	 * The scope of a later pattern of a case with several: it binds the names the first pattern does, and the case's guard
	 * and body read the first pattern's bindings (`SwitchCaseTyper`), so its own are not entered by declaration.
	 */
	public static function alternative(outer:Scope):Scope {
		var scope = new Scope(outer);
		scope.entersBindings = false;
		return scope;
	}
	var nextLocalId:Int = 0;
	/*
		Most scopes define, assign, capture and track nothing, so each kind of record is made with its first entry (`own...`);
		until then the field is null.
	*/
	var definitions:Null<ScopeDefinitions> = null;

	/** Locals assigned in this scope, by binding id: its own and its parents'. */
	var assigned:Null<Map<String, Bool>> = null;

	var captured:Null<ScopeCaptures> = null;
	var mapKeySources:Null<Map<String, TypedExpression>> = null;

	function ownDefinitions():ScopeDefinitions {
		var current = definitions;
		if (current == null) {
			current = new ScopeDefinitions();
			definitions = current;
		}
		return current;
	}

	function ownAssigned():Map<String, Bool> {
		var current = assigned;
		if (current == null) {
			current = [];
			assigned = current;
		}
		return current;
	}

	function ownCaptured():ScopeCaptures {
		var current = captured;
		if (current == null) {
			current = new ScopeCaptures();
			captured = current;
		}
		return current;
	}

	public function new(?parent:Scope) {
		this.parent = parent;
		root = parent == null ? this : parent.root;
		facts = new FlowFacts(parent == null ? null : parent.facts);
	}

	/** The receiver (`this`) as this scope sees it, or null outside a method. */
	public function receiverBinding():Null<LocalBinding>
		return root.receiver;

	/**
	 * The binding a typed node names: a `TLocal`'s binding id, or the field of a `TCaptured`, which is the capture of that name
	 * in the lambda this scope is in.
	 */
	public function typedBinding(identity:String):Null<LocalBinding> {
		// The receiver is read as `TLocal(TypedLocal.RECEIVER)`.
		if (identity == "this")
			return root.receiver;
		var found = resolveById(identity);
		if (found != null)
			return found;
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured, values = scope.definitions;
			if (own != null && values != null)
				for (value in values.valueList)
					if (value.source == identity && own.captures.exists(value.id))
						return value;
			scope = scope.parent;
		}
		return null;
	}

	/**
	 * Whether a local named `name` is visible here. A question about names, which a pattern asks: a bare name that is no
	 * constructor binds when a local of that name is visible, rather than being read as an enum abstract's value.
	 */
	public function hasVisibleLocal(name:String):Bool {
		for (value in visibleValues())
			if (value.source == name)
				return true;
		return false;
	}

	/** The visible bindings, the innermost of each name, innermost first. */
	public function visibleBindings():Array<LocalBinding> {
		var values = visibleValues(),
			seen:Map<String, Bool> = [],
			result:Array<LocalBinding> = [],
			index = values.length;
		while (index > 0) {
			var value = values[--index];
			if (seen.exists(value.source))
				continue;
			seen.set(value.source, true);
			result.push(value);
		}
		return result;
	}

	/** The bindings and capture state at the declaration of a deferred closure variant. */
	public function captureSnapshot(span:SourceSpan):Scope {
		var snapshot = new Scope();
		for (value in visibleValues()) {
			var copy = if (isCaptured(value))
				snapshot.defineCapture(value.source, typeOf(value), span, isCellCaptured(value), cellClassOf(value),
				value.local, declaredTypeOf(value), value.localFunction, value.declaration, value.temporary)
				else snapshot.define(value.source, declaredTypeOf(value), span, isAssignedBinding(value), value.local,
				value.receiver, value.localFunction, value.declaration, value.temporary);
			copy.keyPathConstant = value.keyPathConstant;
			if (!isCaptured(value))
				snapshot.refineBinding(copy, typeOf(value));
		}
		return snapshot;
	}

	/** The receiver's type here, or null outside a method. */
	public function receiverType():Null<CompilerType> {
		var value = root.receiver;
		return value == null ? null : refinedType(value);
	}

	/** `value`'s type here: its flow-refined type, or the declared one. */
	public function typeOf(value:LocalBinding):CompilerType
		return refinedType(value);

	/** The type `value` is stored as: a capture's storage type, or its declared type. */
	public function declaredTypeOf(value:LocalBinding):CompilerType {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured;
			if (own != null && own.storageTypes.exists(value.id))
				return own.storageTypes.get(value.id);
			scope = scope.parent;
		}
		return value.declared;
	}

	public function isAssignedBinding(value:LocalBinding):Bool
		return isAssignedId(value.id);

	public function markAssignedBinding(value:LocalBinding):Void
		ownAssigned().set(value.id, true);

	public function setMapKeySourceOf(value:LocalBinding, source:Null<TypedExpression>):Void {
		if (source == null) {
			var sources = mapKeySources;
			if (sources != null)
				sources.remove(value.id);
		} else
			(mapKeySources == null ? mapKeySources = [] : mapKeySources).set(value.id, source);
	}

	public function recordAssignmentOf(value:LocalBinding, type:CompilerType):Void
		facts.recordAssignment(value.id, type);

	public function refineBinding(value:LocalBinding, type:CompilerType):Void
		facts.refine(value.id, type);

	/** Forgets the expression and map-key facts derived from `value`'s old value. */
	public function invalidateExpressionsForBinding(value:LocalBinding):Void {
		facts.invalidatePrefix('$' + 'expression:' + value.id);
		// Map entries keyed by this local are filed under the map, so they only mention it.
		facts.invalidateMentioning(':' + value.id);
	}

	/** A possibly reassigned local also loses field and map-key facts derived from its old value. */
	public function invalidateBinding(value:LocalBinding):Void {
		facts.invalidate(value.id);
		invalidateExpressionsForBinding(value);
	}

	/** The map key source recorded for `value` in this scope or an enclosing one. */
	public function mapKeySourceOf(value:LocalBinding):Null<TypedExpression> {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var sources = scope.mapKeySources;
			if (sources != null && sources.exists(value.id))
				return sources.get(value.id);
			scope = scope.parent;
		}
		return null;
	}

	/** `privateMapUseIsKnown` for the use of `value`, written `name`, at `span`. */
	public function privateMapUseIsKnownFor(value:LocalBinding, name:String, span:SourceSpan):Bool {
		var found = mapPrivacy();
		if (found == null || !found.isPrivate(value.declaration))
			return true;
		return found.isOperandUse(name, span);
	}


	/**
	 * Whether this scope itself, not an enclosing one, defines `name`. A local may be declared again in the same block, the
	 * later declaration shadowing the earlier, as in Haxe; a pattern may not bind a name twice.
	 */
	public function definesHere(name:String):Bool {
		var own = definitions;
		return own != null && own.named(name) != null;
	}

	/** The binding of `temporary`, or null before its declaration is typed. */
	public function bindingOfTemporary(temporary:TemporaryLocal):Null<LocalBinding> {
		var temporaries = root.byTemporary;
		return temporaries == null ? null : temporaries.get(temporary);
	}

	/** The binding of the declaration with key `declaration` (`BindingWalker.key`), or null when none was defined. */
	public function bindingOf(declaration:String):Null<LocalBinding> {
		var table = root.byDeclaration;
		return table == null ? null : table.get(declaration);
	}

	/**
	 * Defines `name` here. With `existing`, the binding is one already defined elsewhere (a snapshot's copy, or a capture
	 * inside a lambda), which keeps that local and its spelling; otherwise it is a new local spelt `$lN:name`.
	 */
	public function define(name:String, type:CompilerType, span:SourceSpan, initialized:Bool = true,
			?existing:TypedLocal, receiver:Bool = false,
			?localFunction:LocalFunction, ?declaration:String, ?temporary:TemporaryLocal):LocalBinding {
		var local = existing ?? new TypedLocal('$' + 'l${allocateLocalId()}:$name', name), id = local.text;
		var value:LocalBinding = {
			source: name,
			declaration: declaration == null ? BindingWalker.key(name, span) : declaration,
			declared: type,
			id: id,
			local: local,
			receiver: receiver,
			localFunction: localFunction,
			scoped: false,
			keyPathConstant: null,
			knownConstructor: null,
			iterationParameter: false,
			temporary: temporary
		};
		ownDefinitions().add(value);
		ownAssigned().set(value.id, initialized);
		if (name == "this")
			root.receiver = value;
		if (entersBindings) {
			var table = root.byDeclaration;
			if (table == null)
				table = root.byDeclaration = [];
			table.set(value.declaration, value);
			if (temporary != null) {
				var temporaries = root.byTemporary;
				if (temporaries == null)
					temporaries = root.byTemporary = new ObjectMap();
				temporaries.set(temporary, value);
			}
		}
		return value;
	}

	public function defineReceiver(type:CompilerType, span:SourceSpan):LocalBinding
		return define("this", type, span, true, null, true);

	/** The constructor without arguments the local with binding `id` is known to hold, or -1. */
	public function knownConstructor(id:String):Int {
		var value = resolveById(id);
		return value == null || value.knownConstructor == null ? -1 : value.knownConstructor;
	}

	/** For speculative typing: every visible local counts as assigned in this scope, not in its parents. */
	public function assumeAllAssigned():Void
		for (value in visibleValues())
			ownAssigned().set(value.id, true);

	/**
	 * Where control flow from `paths` rejoins this scope (after an if, a switch, a try, a do-while body, a conditional or a
	 * logical operator):
	 * a local is assigned when every path assigned it, and keeps a narrowing only where every path agrees on it, so what one
	 * branch assigned is no longer known to hold its earlier value. With no path, the code after is unreachable.
	 *
	 * Each path is this scope or a scope below it, and differs from this scope only in what the scopes between them recorded,
	 * so only the locals and expression facts those name are merged; a join whose branches recorded nothing changes nothing.
	 */
	public function join(paths:Array<Scope>):Void {
		if (paths.length == 0) {
			assumeAllAssigned();
			return;
		}
		var assignedIds:Null<Map<String, Bool>> = null,
			factKeys:Null<Map<String, Bool>> = null,
			forgotWholesale = false;
		for (path in paths) {
			var current:Null<Scope> = path;
			while (current != this) {
				if (current == null)
					throw new InternalError('Scope.join: a path is not this scope or below it');
				var ownAssignments = current.assigned;
				if (ownAssignments != null)
					for (id in ownAssignments.keys()) {
						if (assignedIds == null)
							assignedIds = [];
						assignedIds.set(id, true);
					}
				if (!current.facts.recordsNothing()) {
					if (factKeys == null)
						factKeys = [];
					if (current.facts.collectOwnKeys(factKeys))
						forgotWholesale = true;
				}
				current = current.parent;
			}
		}
		if (assignedIds != null)
			for (id in assignedIds.keys()) {
				if (isAssignedId(id) || resolveById(id) == null)
					continue;
				var allAssigned = true;
				for (path in paths)
					if (!path.isAssignedId(id)) {
						allAssigned = false;
						break;
					}
				if (allAssigned)
					ownAssigned().set(id, true);
			}
		if (factKeys == null)
			return;
		var expressionPrefix = '$' + 'expression:';
		if (forgotWholesale)
			for (key in facts.keys())
				if (StringTools.startsWith(key, expressionPrefix))
					factKeys.set(key, true);
		for (key in factKeys.keys()) {
			if (StringTools.startsWith(key, expressionPrefix)) {
				joinExpressionFact(key, paths);
				continue;
			}
			var value = resolveById(key);
			if (value == null)
				continue;
			var merged = paths[0].refinedType(value);
			for (index in 1...paths.length)
				if (!TypeRelations.equals(merged, paths[index].refinedType(value))) {
					merged = value.declared;
					break;
				}
			facts.refine(value.id, merged);
		}
	}

	/** An expression fact holds after a join when every path holds the same one; otherwise it is forgotten. */
	function joinExpressionFact(key:String, paths:Array<Scope>):Void {
		var merged = paths[0].facts.resolve(key),
			consistent = merged != null,
			stable = paths[0].facts.isStable(key);
		for (index in 1...paths.length) {
			var candidate = paths[index].facts.resolve(key);
			if (candidate == null || merged == null || !TypeRelations.equals(merged, candidate)) {
				consistent = false;
				break;
			}
			stable = stable && paths[index].facts.isStable(key);
		}
		if (consistent)
			facts.refine(key, merged, stable);
		else
			facts.invalidate(key);
	}

	public function defineCapture(name:String, type:CompilerType, span:SourceSpan, cell:Bool = false, ?cellClass:String,
			?existing:TypedLocal,
			?storageType:CompilerType, ?localFunction:LocalFunction, ?declaration:String,
			?temporary:TemporaryLocal):LocalBinding {
		// A capture is the same variable as the one it captures, so it keeps that declaration's identity, and a captured
		// temporary is read by the same temporary inside the lambda.
		var value = define(name, type, span, true, existing, false, localFunction, declaration, temporary);
		var own = ownCaptured();
		own.captures.set(value.id, true);
		if (storageType != null)
			own.storageTypes.set(value.id, storageType);
		if (cell) {
			own.cellCaptures.set(value.id, true);
			if (cellClass != null)
				own.cellClasses.set(value.id, cellClass);
		}
		return value;
	}

	public function trackInvalidations():FlowFacts
		return facts.trackInvalidations();

	public function applyInvalidations(summary:FlowFacts):Void
		facts.applyInvalidations(summary);

	/** Which local maps only this function can reach; see MapEscapeAnalysis. Set on the function's outermost scope. */
	var privacy:Null<MapPrivacy> = null;

	public function setMapPrivacy(value:MapPrivacy):Void
		privacy = value;

	function mapPrivacy():Null<MapPrivacy> {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var found = scope.privacy;
			if (found != null)
				return found;
			scope = scope.parent;
		}
		return null;
	}

	/** Whether the local with binding `id` is a map that calls cannot reach. */
	public function isPrivateMap(id:String):Bool {
		var value = resolveById(id), found = mapPrivacy();
		return value != null && found != null && found.isPrivate(value.declaration);
	}

	public function refineExpression(path:String, type:CompilerType, stable:Bool = false):Void
		facts.refine('$' + 'expression:$path', type, stable);

	public function resolveExpression(path:String):Null<CompilerType>
		return facts.resolve('$' + 'expression:$path');

	/** The refined type of the place `access` reads (`FlowAnalysis.accessPath`), or null; spells the path only when a fact may match. */
	public function resolveAccess(access:TypedExpression):Null<CompilerType> {
		if (!facts.mayResolveExpressions())
			return null;
		var path = FlowAnalysis.accessPath(access);
		return path == null ? null : resolveExpression(path);
	}

	/** Whether the place `access` reads had a null check or other refinement here that an assignment or call cleared. */
	/** What `access` (a field path) resolves to when calls are taken to change no field (`FlowFacts.resolveAcrossCalls`). */
	public function resolveAccessAcrossCalls(access:TypedExpression):Null<CompilerType> {
		var path = FlowAnalysis.accessPath(access);
		return path == null ? null : facts.resolveAcrossCalls('$' + 'expression:$path');
	}

	public function accessWasCleared(access:TypedExpression):Bool {
		var path = FlowAnalysis.accessPath(access);
		return path != null && facts.wasCleared('$' + 'expression:$path');
	}

	public function invalidateExpression(path:String):Void
		facts.invalidatePrefix('$' + 'expression:$path');

	public function invalidateExpressionValue(path:String):Void
		facts.invalidate('$' + 'expression:$path');

	public function invalidateExpressionNamespace(path:String):Void
		facts.invalidateNamespace('$' + 'expression:$path');

	/** Unlike the namespace form, also forgets facts that calls cannot change. */
	public function invalidateExpressionNamespaceCompletely(path:String):Void
		facts.invalidateNamespaceCompletely('$' + 'expression:$path');

	/** Calls may mutate any reachable object, but cannot directly reassign uncaptured locals. */
	public function invalidateAllExpressions():Void
		facts.invalidateAllExpressions();

	/** A store to some object's `field` may falsify any fact read through a field of that name. */
	public function invalidateField(field:String):Void
		facts.invalidateField(field);

	/** Whether `value` is a capture of the lambda this scope is in. */
	public function isCaptured(value:LocalBinding):Bool {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured;
			if (own != null && own.captures.exists(value.id))
				return true;
			scope = scope.parent;
		}
		return false;
	}

	public function isCellCaptured(value:LocalBinding):Bool {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured;
			if (own != null && own.cellCaptures.exists(value.id))
				return true;
			scope = scope.parent;
		}
		return false;
	}

	public function cellClassOf(value:LocalBinding):Null<String> {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured;
			if (own != null && own.cellClasses.exists(value.id))
				return own.cellClasses.get(value.id);
			scope = scope.parent;
		}
		return null;
	}

	function resolveById(id:String):Null<LocalBinding> {
		var own = definitions, found = own == null ? null : own.withId(id);
		if (found != null)
			return found;
		var outer = parent;
		return outer == null ? null : outer.resolveById(id);
	}

	function isAssignedId(id:String):Bool {
		var own = assigned;
		if (own != null && own.exists(id))
			return own.get(id);
		var outer = parent;
		return outer != null && outer.isAssignedId(id);
	}

	/** `value` as this scope sees it: its flow-refined type, or the declared one. */
	function refinedType(value:LocalBinding):CompilerType {
		var refined = facts.resolve(value.id);
		return refined == null ? value.declared : refined;
	}

	/** Every visible local's name with its declaration; where a name is declared more than once, the innermost wins. */
	public function visibleDeclarations():Map<String, String> {
		var result:Map<String, String> = [];
		for (value in visibleValues())
			result.set(value.source, value.declaration);
		return result;
	}

	/** Source names of every local visible here, including `this`. */
	public function visibleLocalNames():Array<String>
		return [for (value in visibleValues()) value.source];

	/** What a loop entered here needs of the visible locals (`LoopFlow.enter`), from one walk of them. */
	public function loopLocals():LoopLocals {
		var values = visibleValues(),
			result:LoopLocals = {
				innermost: [],
				names: [],
				privateMaps: [],
				arrays: [],
				primitiveMaps: []
			};
		for (value in values) {
			result.names.push(value.source);
			if (isPrivateMap(value.id))
				result.privateMaps.push(value.source);
		}
		var seen:Map<String, Bool> = [], index = values.length;
		while (index > 0) {
			var value = values[--index];
			if (seen.exists(value.source))
				continue;
			seen.set(value.source, true);
			result.innermost.push(value);
			switch declaredTypeOf(value) {
				case TArray(_):
					result.arrays.push(value.source);
				case TMap(TString, _), TMap(TInt, _):
					result.primitiveMaps.push(value.source);
				default:
			}
		}
		return result;
	}

	/** Every visible value, outermost scope first. */
	public function visibleValues():Array<LocalBinding> {
		var result:Array<LocalBinding> = [];
		addVisibleValues(result);
		return result;
	}

	function addVisibleValues(result:Array<LocalBinding>):Void {
		var outer = parent, own = definitions;
		if (outer != null)
			outer.addVisibleValues(result);
		if (own != null)
			for (binding in own.valueList)
				result.push(binding);
	}

	function allocateLocalId():Int {
		var outer = parent;
		return outer == null ? nextLocalId++ : outer.allocateLocalId();
	}
}
