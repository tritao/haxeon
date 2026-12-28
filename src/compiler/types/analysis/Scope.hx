package compiler.types.analysis;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.FlowPlace.FlowPlaces;
import compiler.types.analysis.FlowPlace.FlowRegion;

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
	final ?span:Null<SourceSpan>;

	/** Declared `@:borrowed`: another owner disposes of what its calls give (`UnclosedDisposables`). */
	final ?borrowed:Bool;

	final ?generic:compiler.types.typing.LocalGenericFunction;
}

/** A local as the typer knows it: its name, declaration, local and the facts recorded about it. */
typedef LocalBinding = {
	final source:String;

	/** The declaration's identity, as `BindingWalker` numbers it; see `MapPrivacy`. */
	final declaration:Int;

	final declared:CompilerType;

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

	/**
	 * Whether the source declares it `var`, so that it may be written again. False for a `final` local, a parameter and what a
	 * loop, a `catch` or a pattern binds; one of those a body does write is captured by its cell (`ClosureTyper`).
	 */
	var declaredVar:Bool;
}

/**
 * The locals a scope defines, in definition order, found by name or by local. Most scopes define a few, which a scan finds
 * sooner than a hash; a scope with more gets maps.
 */
private class ScopeDefinitions {
	static inline final SCAN_LIMIT = 8;

	/** Inline storage when this scope defines a single local (avoids allocating `valueList`). */
	var first:Null<LocalBinding> = null;
	var valueList:Null<Array<LocalBinding>> = null;

	/** An empty list for `valueList` (`reset`). */
	var spareList:Null<Array<LocalBinding>> = null;

	var byName:Null<Map<String, LocalBinding>> = null;

	/** The first value defined with each local. */
	var byLocal:Null<Map<TypedLocal, LocalBinding>> = null;

	public function new() {}

	public function named(name:String):Null<LocalBinding> {
		var single = first;
		if (single != null)
			return single.source == name ? single : null;
		var map = byName;
		if (map != null)
			return map.get(name);
		var list = valueList;
		if (list == null)
			return null;
		if (list.length > SCAN_LIMIT) {
			map = [];
			for (each in list)
				map.set(each.source, each);
			byName = map;
			return map.get(name);
		}
		for (value in list)
			if (value.source == name)
				return value;
		return null;
	}

	public function withLocal(local:TypedLocal):Null<LocalBinding> {
		var single = first;
		if (single != null)
			return single.local == local ? single : null;
		var map = byLocal;
		if (map != null)
			return map.get(local);
		var list = valueList;
		if (list == null)
			return null;
		if (list.length > SCAN_LIMIT) {
			map = [];
			for (each in list)
				if (!map.exists(each.local))
					map.set(each.local, each);
			byLocal = map;
			return map.get(local);
		}
		for (value in list)
			if (value.local == local)
				return value;
		return null;
	}

	/** Forgets every value, for another scope's. */
	public function reset():Void {
		first = null;
		var list = valueList;
		if (list != null) {
			list.truncate(0);
			spareList = list;
			valueList = null;
		}
		byName = null;
		byLocal = null;
	}

	/** Adds `value`, whose name this scope does not define yet. */
	public function add(value:LocalBinding):Void {
		var list = valueList;
		if (list == null) {
			var single = first;
			if (single == null) {
				first = value;
				return;
			}
			list = spareList;
			if (list == null)
				list = [single, value];
			else {
				spareList = null;
				list.push(single);
				list.push(value);
			}
			valueList = list;
			first = null;
			return;
		}
		list.push(value);
		var names = byName;
		if (names != null)
			names.set(value.source, value);
		var locals = byLocal;
		if (locals != null && !locals.exists(value.local))
			locals.set(value.local, value);
	}

	public function findCaptured(field:String, captures:Map<TypedLocal, Bool>):Null<LocalBinding> {
		var single = first;
		if (single != null)
			return single.source == field && captures.exists(single.local) ? single : null;
		var list = valueList;
		if (list != null)
			for (value in list)
				if (value.source == field && captures.exists(value.local))
					return value;
		return null;
	}

	public function appendTo(result:Array<LocalBinding>):Void {
		var single = first;
		if (single != null) {
			result.push(single);
			return;
		}
		var list = valueList;
		if (list != null)
			for (binding in list)
				result.push(binding);
	}
}

/**
 * Locals assigned in one scope. Most scopes assign a few locals, so flat parallel arrays avoid allocating an
 * `ObjectMap` and its iterators; a scope with more than `SCAN_LIMIT` promotes to a map.
 */
private class ScopeAssigned {
	static inline final SCAN_LIMIT = 8;

	var local0:Null<TypedLocal> = null;
	var value0:Bool = false;
	var locals:Null<Array<TypedLocal>> = null;
	var values:Null<Array<Bool>> = null;
	var map:Null<Map<TypedLocal, Bool>> = null;

	/** Empty lists for `locals` and `values` (`reset`). */
	var spareLocals:Null<Array<TypedLocal>> = null;
	var spareValues:Null<Array<Bool>> = null;

	public function new() {}

	/** Forgets every local, for another scope's. */
	public function reset():Void {
		local0 = null;
		value0 = false;
		var list = locals, flags = values;
		if (list != null && flags != null) {
			list.truncate(0);
			flags.truncate(0);
			spareLocals = list;
			spareValues = flags;
		}
		locals = null;
		values = null;
		map = null;
	}

	public function set(local:TypedLocal, value:Bool):Void {
		var m = map;
		if (m != null) {
			m.set(local, value);
			return;
		}
		var list = locals;
		if (list == null) {
			var first = local0;
			if (first == null || first == local) {
				local0 = local;
				value0 = value;
				return;
			}
			var flags = spareValues;
			list = spareLocals;
			if (list == null || flags == null) {
				locals = [first, local];
				values = [value0, value];
			} else {
				spareLocals = null;
				spareValues = null;
				list.push(first);
				list.push(local);
				flags.push(value0);
				flags.push(value);
				locals = list;
				values = flags;
			}
			local0 = null;
			return;
		}
		var vals = values;
		if (vals == null)
			throw new InternalError("Missing ScopeAssigned values");
		for (i in 0...list.length)
			if (list[i] == local) {
				vals[i] = value;
				return;
			}
		if (list.length < SCAN_LIMIT) {
			list.push(local);
			vals.push(value);
		} else {
			m = [];
			for (i in 0...list.length)
				m.set(list[i], vals[i]);
			m.set(local, value);
			map = m;
			locals = null;
			values = null;
		}
	}

	/** Returns `1` if assigned true, `0` if assigned false, `-1` if absent. */
	public function lookup(local:TypedLocal):Int {
		var first = local0;
		if (first != null)
			return first == local ? (value0 ? 1 : 0) : -1;
		var m = map;
		if (m != null) {
			var found = m.get(local);
			return found != null ? (found ? 1 : 0) : -1;
		}
		var list = locals, vals = values;
		if (list != null && vals != null) {
			for (i in 0...list.length)
				if (list[i] == local)
					return vals[i] ? 1 : 0;
		}
		return -1;
	}

	public function collectInto(out:Array<TypedLocal>, seen:Null<Map<TypedLocal, Bool>>):Null<Map<TypedLocal, Bool>> {
		var first = local0;
		if (first != null)
			return addUnique(out, seen, first);
		var m = map;
		if (m != null) {
			for (local in m.keys())
				seen = addUnique(out, seen, local);
			return seen;
		}
		var list = locals;
		if (list != null)
			for (local in list)
				seen = addUnique(out, seen, local);
		return seen;
	}

	static function addUnique(out:Array<TypedLocal>, seen:Null<Map<TypedLocal, Bool>>,
			local:TypedLocal):Null<Map<TypedLocal, Bool>> {
		if (seen != null) {
			if (!seen.exists(local)) {
				seen.set(local, true);
				out.push(local);
			}
			return seen;
		}
		for (existing in out)
			if (existing == local)
				return null;
		if (out.length < SCAN_LIMIT) {
			out.push(local);
			return null;
		}
		var promoted:Map<TypedLocal, Bool> = [];
		for (existing in out)
			promoted.set(existing, true);
		promoted.set(local, true);
		out.push(local);
		return promoted;
	}
}

/** The locals a scope (a lambda's) captures, and how they are stored. */
private class ScopeCaptures {
	public final captures:Map<TypedLocal, Bool> = [];
	public final storageTypes:Map<TypedLocal, CompilerType> = [];
	public final cellCaptures:Map<TypedLocal, Bool> = [];
	public final cellClasses:Map<TypedLocal, String> = [];

	public function new() {}
}

/**
 * Lexical bindings, definite assignment, flow facts, and capture decisions.
 * Child scopes share their function's locals and flow places while keeping branch-local facts.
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
	var parent:Null<Scope>;
	final facts:FlowFacts;

	/** The places the function's flow facts name, shared by every scope of it (`FlowPlaces`). */
	public var places(default, null):FlowPlaces;

	/** A recycled scope's own places, emptied, for when it is a function's outermost scope again. */
	var sparePlaces:Null<FlowPlaces> = null;

	/** The outermost scope of the function or lambda, which holds its bindings by declaration (`bindingOf`); null on the root itself. */
	var rootScope:Null<Scope>;

	inline function root():Scope
		return rootScope == null ? this : rootScope;

	/**
	 * On the root: every binding defined in the function or lambda, by its declaration's identity, a temporary's included;
	 * the last definition wins.
	 */
	var byDeclaration:Null<Map<Int, LocalBinding>> = null;

	/** On the root: the receiver (`this`), a method's or the one a lambda captures. */
	var receiver:Null<LocalBinding> = null;

	/** False for a scope whose bindings nothing reads by declaration (`alternative`). */
	var entersBindings = true;

	/**
	 * The scope of a later pattern of a case with several: it binds the names the first pattern does, and the case's guard
	 * and body read the first pattern's bindings (`SwitchCaseTyper`), so its own are not entered by declaration.
	 */
	public static function alternative(outer:Scope):Scope {
		var scope = open(outer);
		scope.entersBindings = false;
		return scope;
	}
	var nextLocalId:Int = 0;
	/*
		Most scopes define, assign, capture and track nothing, so each kind of record is made with its first entry (`own...`);
		until then the field is null.
	*/
	var definitions:Null<ScopeDefinitions> = null;

	/** Locals assigned in this scope: its own and its parents'. */
	var assigned:Null<ScopeAssigned> = null;

	var captured:Null<ScopeCaptures> = null;
	var mapKeySources:Null<Map<TypedLocal, compiler.types.TypedBody.TypedExprId>> = null;

	/** Emptied records for the next scope this is reused for (`recycle`). */
	var spareDefinitions:Null<ScopeDefinitions> = null;

	var spareAssigned:Null<ScopeAssigned> = null;
	var spareByDeclaration:Null<Map<Int, LocalBinding>> = null;

	function ownDefinitions():ScopeDefinitions {
		var current = definitions;
		if (current == null) {
			current = spareDefinitions;
			if (current == null)
				current = new ScopeDefinitions();
			else
				spareDefinitions = null;
			definitions = current;
		}
		return current;
	}

	function ownAssigned():ScopeAssigned {
		var current = assigned;
		if (current == null) {
			current = spareAssigned;
			if (current == null)
				current = new ScopeAssigned();
			else
				spareAssigned = null;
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
		places = parent == null ? new FlowPlaces() : parent.places;
		facts = new FlowFacts(parent == null ? null : parent.facts);
		rootScope = parent == null ? null : parent.root();
	}

	/**
	 * A scope below `parent`, or a function's outermost: one an earlier function is done with while the thread types a body that
	 * lends its scopes (`ScopePool`), else a new one. What may keep a scope past its function makes it with `new`.
	 */
	public static function open(?parent:Scope):Scope {
		var pooled = ScopePool.worker().take();
		if (pooled == null)
			return new Scope(parent);
		pooled.reuse(parent);
		return pooled;
	}

	/** Makes this, recycled, what `new Scope(parent)` is. */
	function reuse(parent:Null<Scope>):Void {
		this.parent = parent;
		if (parent == null) {
			var own = sparePlaces;
			if (own != null) {
				places = own;
				sparePlaces = null;
			} else
				places = new FlowPlaces();
			rootScope = null;
			facts.reuse(null);
		} else {
			places = parent.places;
			rootScope = parent.root();
			facts.reuse(parent.facts);
		}
	}

	/** The places of a scope between functions, which has none of its own to name. */
	@:processWide("stands in for the places of recycled scopes, which nothing reads or writes until they are reused")
	static final NO_PLACES = new FlowPlaces();

	/**
	 * Makes this, which nothing refers to any more, empty for `open`. It keeps its emptied records, and refers to nothing of the
	 * function it was in.
	 */
	@:allow(compiler.types.analysis.ScopePool)
	function recycle():Void {
		var defined = definitions;
		if (defined != null) {
			defined.reset();
			spareDefinitions = defined;
			definitions = null;
		}
		var written = assigned;
		if (written != null) {
			written.reset();
			spareAssigned = written;
			assigned = null;
		}
		var declared = byDeclaration;
		if (declared != null) {
			declared.clear();
			spareByDeclaration = declared;
			byDeclaration = null;
		}
		if (rootScope == null && places != NO_PLACES) {
			places.reset();
			sparePlaces = places;
		}
		places = NO_PLACES;
		facts.recycle();
		parent = null;
		rootScope = null;
		receiver = null;
		entersBindings = true;
		nextLocalId = 0;
		captured = null;
		mapKeySources = null;
		privacy = null;
	}

	/** The receiver (`this`) as this scope sees it, or null outside a method. */
	public function receiverBinding():Null<LocalBinding>
		return root().receiver;

	public function typedBindingId(b:TypedBodyBuilder, id:TypedExprId):Null<LocalBinding>
		return switch b.exprKindAt(id) {
			case KLocal: localBinding(b.localAt(b.exprArg0At(id)));
			case KCaptured: captureBinding(b.stringAt(b.exprArg0At(id)));
			default: null;
		};

	/** The binding of `local` visible here, the receiver's for `TypedLocal.RECEIVER`. */
	public function localBinding(local:TypedLocal):Null<LocalBinding>
		return local == TypedLocal.RECEIVER ? root().receiver : resolveLocal(local);

	/** The capture read as environment field `field` (`TCaptured`) in the lambda this scope is in. */
	public function captureBinding(field:String):Null<LocalBinding> {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured, values = scope.definitions;
			if (own != null && values != null) {
				var found = values.findCaptured(field, own.captures);
				if (found != null)
					return found;
			}
			scope = scope.parent;
		}
		return null;
	}

	/**
	 * Whether a local named `name` is visible here. A question about names, which a pattern asks: a bare name that is no
	 * constructor binds when a local of that name is visible, rather than being read as an enum abstract's value.
	 */
	public function hasVisibleLocal(name:String):Bool {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.definitions;
			if (own != null && own.named(name) != null)
				return true;
			scope = scope.parent;
		}
		return false;
	}

	/** The visible bindings, the innermost of each name, innermost first, of those whose declaration `wanted` accepts. */
	public function visibleBindings(wanted:(declaration:Int) -> Bool):Array<LocalBinding> {
		var scratch = ScopeScratch.worker(), result:Array<LocalBinding> = [];
		eachInnermost(scratch, value -> {
			if (wanted(value.declaration))
				result.push(value);
		});
		return result;
	}

	/** Gives `visit` the innermost visible binding of each name, innermost first. */
	inline function eachInnermost(scratch:ScopeScratch, visit:(value:LocalBinding) -> Void):Void {
		var values = fillVisible(scratch), seen = scratch.names, index = values.length;
		if (index <= 8) {
			while (index > 0) {
				var value = values[--index], shadowed = false;
				for (nearer in index + 1...values.length)
					if (values[nearer].source == value.source) {
						shadowed = true;
						break;
					}
				if (!shadowed)
					visit(value);
			}
		} else {
			while (index > 0) {
				var value = values[--index];
				if (!seen.exists(value.source)) {
					seen.set(value.source, true);
					visit(value);
				}
			}
			seen.clear();
		}
		values.truncate(0);
	}

	/** Every visible value, outermost scope first, in `scratch.visible`, for the caller to empty. */
	function fillVisible(scratch:ScopeScratch):Array<LocalBinding> {
		var values = scratch.visible;
		values.truncate(0);
		addVisibleValues(values);
		return values;
	}

	/** The bindings and capture state at the declaration of a deferred closure variant. */
	public function captureSnapshot():Scope {
		var snapshot = new Scope();
		for (value in visibleValues()) {
			var copy = if (isCaptured(value))
				snapshot.defineCapture(value.source, typeOf(value), value.declaration, isCellCaptured(value),
				cellClassOf(value), value.local, declaredTypeOf(value), value.localFunction)
				else snapshot.defineAs(value.declaration, value.source, declaredTypeOf(value), isAssignedBinding(value),
				value.local, value.receiver, value.localFunction);
			copy.keyPathConstant = value.keyPathConstant;
			copy.declaredVar = value.declaredVar;
			var views = viewsOf(value);
			if (views != null || !isCaptured(value))
				snapshot.refineBinding(copy, typeOf(value), views);
		}
		return snapshot;
	}

	/** The receiver's type here, or null outside a method. */
	public function receiverType():Null<CompilerType> {
		var value = root().receiver;
		return value == null ? null : refinedType(value);
	}

	/** `value`'s type here: its flow-refined type, or the declared one. */
	public function typeOf(value:LocalBinding):CompilerType
		return refinedType(value);

	/** The other types `value` has here, beside `typeOf` (`FlowFacts.views`), or null. */
	public function viewsOf(value:LocalBinding):Null<Array<CompilerType>> {
		var place = places.binding(value.local, false);
		return place == null ? null : facts.views(place);
	}

	/** The type `value` is stored as: a capture's storage type, or its declared type. */
	public function declaredTypeOf(value:LocalBinding):CompilerType {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured;
			if (own != null) {
				var stored = own.storageTypes.get(value.local);
				if (stored != null)
					return stored;
			}
			scope = scope.parent;
		}
		return value.declared;
	}

	public function isAssignedBinding(value:LocalBinding):Bool
		return isAssignedLocal(value.local);

	public function markAssignedBinding(value:LocalBinding):Void
		ownAssigned().set(value.local, true);

	public function setMapKeySourceOf(value:LocalBinding, source:compiler.types.TypedBody.TypedExprId):Void {
		if (source == compiler.types.TypedBody.TypedExprId.NONE) {
			var sources = mapKeySources;
			if (sources != null)
				sources.remove(value.local);
		} else
			(mapKeySources == null ? mapKeySources = [] : mapKeySources).set(value.local, source);
	}

	function bindingPlace(local:TypedLocal):FlowPlace {
		var place = places.binding(local, true);
		if (place == null)
			throw new InternalError("Missing binding place");
		return place;
	}

	public function recordAssignmentOf(value:LocalBinding,
			type:CompilerType):Void // Outside a try nothing keeps the write, so the binding needs no place for it.
		if (facts.recordsAssignments())
			facts.recordAssignment(bindingPlace(value.local), type);

	public function refineBinding(value:LocalBinding, type:CompilerType, ?views:Array<CompilerType>):Void
		facts.refine(bindingPlace(value.local), type, false, views);

	/** Forgets the expression and map-key facts derived from `value`'s old value. */
	public function invalidateExpressionsForBinding(value:LocalBinding):Void
		invalidateLocalPaths(value.local);

	/** Forgets every expression fact about `local` or a place read through it. */
	public function invalidateLocalPaths(local:TypedLocal):Void {
		// A place never named has no fact anywhere: no branch along the chain, nor one a merge replays this into, can hold one.
		var root = places.local(local, false);
		if (root != null)
			facts.invalidateUnder(root);
		// Map entries keyed by this local are filed under the map, so they only mention it.
		facts.invalidateMentioning(local);
	}

	/** A possibly reassigned local also loses field and map-key facts derived from its old value. */
	public function invalidateBinding(value:LocalBinding):Void {
		facts.invalidate(bindingPlace(value.local));
		invalidateExpressionsForBinding(value);
	}

	/** The map key source recorded for `value` in this scope or an enclosing one. */
	public function mapKeySourceOf(value:LocalBinding):compiler.types.TypedBody.TypedExprId {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var sources = scope.mapKeySources;
			if (sources != null) {
				var found = sources.get(value.local);
				if (found != null)
					return found;
			}
			scope = scope.parent;
		}
		return compiler.types.TypedBody.TypedExprId.NONE;
	}

	/** Whether the use of `value` at `span` is one `MapPrivacy` saw, when `value` is a map it found private. */
	public function privateMapUseIsKnownFor(value:LocalBinding, span:SourceSpan):Bool {
		var found = mapPrivacy();
		if (found == null || !found.isPrivate(value.declaration))
			return true;
		return found.isOperandUse(value.declaration, span.start);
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
	public inline function bindingOfTemporary(temporary:TemporaryLocal):Null<LocalBinding>
		return bindingOf(temporary.declaration);

	/** The binding of the declaration with identity `declaration` (`BindingWalker`), or null when none was defined. */
	public function bindingOf(declaration:Int):Null<LocalBinding> {
		var table = root().byDeclaration;
		return table == null ? null : table.get(declaration);
	}

	/**
	 * Defines `name` here. With `existing`, the binding is one already defined elsewhere (a snapshot's copy, or a capture
	 * inside a lambda), which keeps that local and its spelling; otherwise it is a new local spelt `$lN:name`.
	 */
	public function define(name:String, type:CompilerType, span:SourceSpan, initialized:Bool = true,
			?existing:TypedLocal, receiver:Bool = false, ?localFunction:LocalFunction,
			?temporary:TemporaryLocal):LocalBinding
		return defineAs(temporary != null ? temporary.declaration : receiver ? BindingWalker.RECEIVER : span.start,
			name,
			type, initialized, existing, receiver, localFunction);

	/**
	 * `define` with the declaration's identity given (`BindingWalker`): a binding defined again elsewhere, as a snapshot's copy
	 * or a capture is, keeps the identity of the one it copies.
	 */
	public function defineAs(declaration:Int, name:String, type:CompilerType, initialized:Bool,
			existing:Null<TypedLocal>,
			receiver:Bool, localFunction:Null<LocalFunction>):LocalBinding {
		var local = existing ?? new TypedLocal(localIdentity(name), name);
		var value:LocalBinding = {
			source: name,
			declaration: declaration,
			declared: type,
			local: local,
			receiver: receiver,
			localFunction: localFunction,
			scoped: false,
			keyPathConstant: null,
			knownConstructor: null,
			iterationParameter: false,
			declaredVar: false
		};
		ownDefinitions().add(value);
		ownAssigned().set(value.local, initialized);
		if (name == "this")
			root().receiver = value;
		if (entersBindings) {
			var r = root(), table = r.byDeclaration;
			if (table == null) {
				table = r.spareByDeclaration;
				if (table == null)
					table = [];
				else
					r.spareByDeclaration = null;
				r.byDeclaration = table;
			}
			table.set(value.declaration, value);
		}
		return value;
	}

	public function defineReceiver(type:CompilerType, span:SourceSpan):LocalBinding
		return define("this", type, span, true, null, true);

	/** The constructor without arguments `local` is known to hold, or -1. */
	public function knownConstructor(local:TypedLocal):Int {
		var value = resolveLocal(local);
		return value == null || value.knownConstructor == null ? -1 : value.knownConstructor;
	}

	/** For speculative typing: every visible local counts as assigned in this scope, not in its parents. */
	public function assumeAllAssigned():Void
		for (value in visibleValues())
			ownAssigned().set(value.local, true);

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
		var assignedLocals:Null<Array<TypedLocal>> = null,
			assignedSeen:Null<Map<TypedLocal, Bool>> = null,
			factKeys = ScopeScratch.worker().joined,
			mergesFacts = false,
			forgotWholesale = false;
		for (path in paths) {
			var current:Null<Scope> = path;
			while (current != this) {
				if (current == null)
					throw new InternalError('Scope.join: a path is not this scope or below it');
				var ownAssignments = current.assigned;
				if (ownAssignments != null) {
					if (assignedLocals == null)
						assignedLocals = [];
					assignedSeen = ownAssignments.collectInto(assignedLocals, assignedSeen);
				}
				if (!current.facts.recordsNothing()) {
					mergesFacts = true;
					if (current.facts.collectOwnKeys(factKeys))
						forgotWholesale = true;
				}
				current = current.parent;
			}
		}
		if (assignedLocals != null)
			for (local in assignedLocals) {
				if (isAssignedLocal(local) || resolveLocal(local) == null)
					continue;
				var allAssigned = true;
				for (path in paths)
					if (!path.isAssignedLocal(local)) {
						allAssigned = false;
						break;
					}
				if (allAssigned)
					ownAssigned().set(local, true);
			}
		if (!mergesFacts)
			return;
		if (forgotWholesale)
			for (key in facts.keys())
				if (!key.isBinding())
					factKeys.set(key, true);
		for (key in factKeys.keys()) {
			var local = key.bindingLocal();
			if (local == null) {
				joinExpressionFact(key, paths);
				continue;
			}
			var value = resolveLocal(local);
			if (value == null)
				continue;
			var merged = paths[0].refinedType(value), views = paths[0].viewsOf(value);
			for (index in 1...paths.length) {
				if (!TypeRelations.equals(merged, paths[index].refinedType(value))) {
					merged = value.declared;
					views = null;
					break;
				}
				views = commonViews(views, paths[index].viewsOf(value));
			}
			facts.refine(key, merged, false, views);
		}
		factKeys.clear();
	}

	/** An expression fact holds after a join when every path holds the same one; otherwise it is forgotten. */
	function joinExpressionFact(key:FlowPlace, paths:Array<Scope>):Void {
		var merged = paths[0].facts.resolve(key);
		if (merged == null) {
			facts.invalidate(key);
			return;
		}
		var consistent = true,
			stable = paths[0].facts.isStable(key),
			views = paths[0].facts.views(key);
		for (index in 1...paths.length) {
			var candidate = paths[index].facts.resolve(key);
			if (candidate == null || !TypeRelations.equals(merged, candidate)) {
				consistent = false;
				break;
			}
			stable = stable && paths[index].facts.isStable(key);
			views = commonViews(views, paths[index].facts.views(key));
		}
		if (consistent)
			facts.refine(key, merged, stable, views);
		else
			facts.invalidate(key);
	}

	/** The types in both `left` and `right`, or null for none. */
	public static function commonViews(left:Null<Array<CompilerType>>,
			right:Null<Array<CompilerType>>):Null<Array<CompilerType>> {
		if (left == null || right == null)
			return null;
		var others:Array<CompilerType> = right,
			common = [for (type in left) if (Lambda.exists(others, other -> TypeRelations.equals(type, other))) type];
		return common.length == 0 ? null : common;
	}

	public function defineCapture(name:String, type:CompilerType, declaration:Int, cell:Bool, cellClass:Null<String>,
			existing:TypedLocal, storageType:Null<CompilerType>, localFunction:Null<LocalFunction>):LocalBinding {
		// A capture is the same variable as the one it captures, so it keeps that declaration's identity, a captured
		// temporary's too, so the lambda reads it by the same temporary.
		var value = defineAs(declaration, name, type, true, existing, false, localFunction);
		var own = ownCaptured();
		own.captures.set(value.local, true);
		if (storageType != null)
			own.storageTypes.set(value.local, storageType);
		if (cell) {
			own.cellCaptures.set(value.local, true);
			if (cellClass != null)
				own.cellClasses.set(value.local, cellClass);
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

	/** Whether `value` is a map that calls cannot reach. */
	public function isPrivateMap(value:LocalBinding):Bool {
		var found = mapPrivacy();
		return found != null && found.isPrivate(value.declaration);
	}

	public function refineExpression(place:FlowPlace, type:CompilerType, stable:Bool = false,
			?views:Array<CompilerType>):Void
		facts.refine(place, type, stable, views);

	/** Gives `visit` each fact visible here: its place, type, whether it survives calls, and views. */
	public function eachFact(visit:(FlowPlace, CompilerType, Bool, Null<Array<CompilerType>>) -> Void):Void
		for (place in facts.keys()) {
			var type = facts.resolve(place);
			if (type != null)
				visit(place, type, facts.isStable(place), facts.views(place));
		}

	/** Records a fact `eachFact` gave in another scope of the function, where control comes from. */
	public function adoptFact(place:FlowPlace, type:CompilerType, stable:Bool, views:Null<Array<CompilerType>>):Void
		facts.refine(place, type, stable, views);

	public function resolveExpression(place:FlowPlace):Null<CompilerType>
		return facts.resolve(place);

	/** The other types the value of `place` has here, beside `resolveExpression`, or null. */
	public function expressionViews(place:FlowPlace):Null<Array<CompilerType>>
		return facts.views(place);

	public function resolveAccessId(b:TypedBodyBuilder, id:TypedExprId):Null<CompilerType> {
		if (!facts.mayResolveExpressions())
			return null;
		var place = FlowAnalysis.accessPlaceId(b, id, this, false);
		return place == null ? null : facts.resolve(place);
	}

	public function accessWasClearedId(b:TypedBodyBuilder, id:TypedExprId):Bool {
		var place = FlowAnalysis.accessPlaceId(b, id, this, false);
		return place != null && facts.wasCleared(place);
	}

	/** Forgets `place` and every place read through it. */
	public function invalidateExpression(place:FlowPlace):Void
		facts.invalidateUnder(place);

	/** Forgets what a call may change in `region`. */
	public function invalidateRegion(region:FlowRegion):Void
		facts.invalidateRegion(region);

	/** Unlike `invalidateRegion`, also forgets facts that calls cannot change. */
	public function eraseRegion(region:FlowRegion):Void
		facts.eraseRegion(region);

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
			if (own != null && own.captures.exists(value.local))
				return true;
			scope = scope.parent;
		}
		return false;
	}

	public function isCellCaptured(value:LocalBinding):Bool {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured;
			if (own != null && own.cellCaptures.exists(value.local))
				return true;
			scope = scope.parent;
		}
		return false;
	}

	public function cellClassOf(value:LocalBinding):Null<String> {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.captured;
			if (own != null && own.cellClasses.exists(value.local))
				return own.cellClasses.get(value.local);
			scope = scope.parent;
		}
		return null;
	}

	function resolveLocal(local:TypedLocal):Null<LocalBinding> {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.definitions;
			if (own != null) {
				var found = own.withLocal(local);
				if (found != null)
					return found;
			}
			scope = scope.parent;
		}
		return null;
	}

	function isAssignedLocal(local:TypedLocal):Bool {
		var scope:Null<Scope> = this;
		while (scope != null) {
			var own = scope.assigned;
			if (own != null) {
				var status = own.lookup(local);
				if (status >= 0)
					return status == 1;
			}
			scope = scope.parent;
		}
		return false;
	}

	/** `value` as this scope sees it: its flow-refined type, or the declared one. */
	function refinedType(value:LocalBinding):CompilerType {
		// A binding no fact was ever about has no place, and is its declared type everywhere.
		var place = places.binding(value.local, false), refined = place == null ? null : facts.resolve(place);
		return refined == null ? value.declared : refined;
	}

	/** Every visible local's name with its declaration; where a name is declared more than once, the innermost wins. */
	public function visibleDeclarations():Map<String, Int> {
		var result:Map<String, Int> = [], values = fillVisible(ScopeScratch.worker());
		for (value in values)
			result.set(value.source, value.declaration);
		values.truncate(0);
		return result;
	}

	/** Source names of every local visible here, including `this`. */
	public function visibleLocalNames():Array<String> {
		var values = fillVisible(ScopeScratch.worker()),
			result = [for (value in values) value.source];
		values.truncate(0);
		return result;
	}

	/** What a loop entered here needs of the visible locals (`LoopFlow.enter`), until `doneWith`. */
	public function loopLocals():LoopLocals {
		var scratch = ScopeScratch.worker(), result = scratch.takeLoop();
		for (value in fillVisible(scratch)) {
			result.names.push(value.source);
			if (isPrivateMap(value))
				result.privateMaps.push(value.source);
		}
		eachInnermost(scratch, value -> {
			result.innermost.push(value);
			switch declaredTypeOf(value) {
				case TArray(_):
					result.arrays.push(value.source);
				case TMap(TString, _), TMap(TInt, _):
					result.primitiveMaps.push(value.source);
				default:
			}
		});
		return result;
	}

	/** Ends the use of what `loopLocals` gave, whose arrays the next loop's fill. */
	public static function doneWith(locals:LoopLocals):Void
		ScopeScratch.worker().giveBack(locals);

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
			own.appendTo(result);
	}

	/** Local numbering restarts in every root. Share the one- and two-digit prefixes across functions. */
	static final LOCAL_PREFIXES = [for (id in 0...100) "$l" + id + ":"];

	function localIdentity(name:String):String {
		var id = root().nextLocalId++;
		return id < LOCAL_PREFIXES.length ? LOCAL_PREFIXES[id] + name : "$l" + id + ":" + name;
	}
}
