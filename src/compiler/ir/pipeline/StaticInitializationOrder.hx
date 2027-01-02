package compiler.ir.pipeline;

import compiler.core.ColdIntPool;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.IntColumn;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.semantic.GeneratedNames;
import compiler.semantic.LambdaName;
import compiler.semantic.ModuleFields;
import compiler.semantic.TypeStatics;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprId;

/**
 * The order static initialization runs in, as Haxe 4.3.7 orders it on HashLink (`Finalization.sort_types`, then genhl's
 * `generate_static_init`):
 *
 * - Modules in path order (`compareModules`), each module's classes in declaration order, its module-level variables and
 *   functions (Haxe's `Mod_Fields_`, Haxeon's `ModuleFields` class) last.
 * - A class comes after the classes its static initialization reaches: its base class, and every class whose static field,
 *   static method or constructor its `__init__` and static initializers use, following the initializers of those fields, the
 *   bodies of those methods and constructors, and the lambdas written in them (not instance methods). A static initialized
 *   with a function expression is followed only from where it is read. A class already being placed is skipped, so a cycle keeps
 *   the order the walk found; reaching it from another class's walk is Haxe's "maybe loop in static generation" warning
 *   (`loops`).
 * - Every class's `__init__` runs first, in that order; then every class's static initializers, in that order, each class's in
 *   declaration order. Nothing is reordered by what an initializer reads: one that reads a static set later reads its default
 *   value (0, false or null), as in Haxe.
 *
 * The walk is over IR: a static field is its global, a static method or constructor a call or closure, a lambda its function.
 */
class StaticInitializationOrder {
	/** Haxe's order of module paths: package by package (a package before its subpackages), then the module name. */
	public static function compareModules(left:String, right:String):Int {
		var leftParts = left.split("."), rightParts = right.split(".");
		var leftName = leftParts.pop(), rightName = rightParts.pop();
		var index = 0;
		while (index < leftParts.length && index < rightParts.length) {
			var order = std.Comparison.compare(leftParts[index], rightParts[index]);
			if (order != 0)
				return order;
			index++;
		}
		if (leftParts.length != rightParts.length)
			return leftParts.length - rightParts.length;
		return std.Comparison.compare(leftName, rightName);
	}

	/**
	 * W1002, Haxe's warning (WStaticInitOrder) for a class its static initialization order reaches in a loop, at the class's
	 * declaration: its statics may be read before they are set.
	 */
	public static function loopWarning(classDecl:TypedClass):Diagnostic
		return new Diagnostic(DiagnosticCode.STATIC_INIT_CYCLE,
			"maybe loop in static generation of " + TypeStatics.displayOwner(classDecl.name),
			classDecl.span, Warning);

	/** The name of the `__init__` function of `className`. */
	public static inline function initFunction(className:String):String
		return className + ".__init__";

	final classes:Map<String, TypedClass> = [];

	/** Static field globals (`Class.field`) to their class. */
	final staticOwners:Map<String, String> = [];

	/** Static methods and constructors to their class. */
	final memberOwners:Map<String, String> = [];

	/** Instance methods: Haxe does not follow them. */
	final instanceMethods:Map<String, Bool> = [];

	final initializers:SymbolMap<IrFunction>;
	final functions:IrFunctionIndex;
	final placing:Map<String, Bool> = [];
	final placed:Map<String, Bool> = [];
	final walked:Map<String, Bool> = [];
	final order:Array<TypedClass> = [];

	/** The classes being placed, innermost last: Haxe's `p`, the class whose walk reaches the others. */
	final generating:Array<String> = [];

	/** Each class reached while it was being placed, from another class's walk, in the order the walk reached it. */
	final loops:Array<TypedClass> = [];

	/**
	 * `classes` in the order static initialization runs in. `classes` is in module order (`compareModules`, declaration order
	 * within a module); `initializers` holds a function per initialized static field (`Class.field`) that evaluates its
	 * initializer, and `program` the program's functions by name.
	 */
	public static function of(classes:Array<TypedClass>, initializers:SymbolMap<IrFunction>,
			program:IrFunctionIndex, ?references:(IrFunction) -> IrStaticReferences):{
				order:Array<TypedClass>,
				loops:Array<TypedClass>
			} {
		var result = ofWalk(classes, initializers, program, references);
		return {order: result.order, loops: result.loops};
	}

	/** Same as `of`, also returning the map of all member/init names consulted by the walk. */
	public static function ofWalk(classes:Array<TypedClass>, initializers:SymbolMap<IrFunction>,
			program:IrFunctionIndex, ?references:(IrFunction) -> IrStaticReferences):{
				order:Array<TypedClass>,
				loops:Array<TypedClass>,
				walked:Map<String, Bool>
			} {
		var walk = new StaticInitializationOrder(classes, initializers, program, references ?? IrStaticReferences.of);
		for (classDecl in classes)
			walk.place(classDecl.name);
		return {order: walk.order, loops: walk.loops, walked: walk.walked};
	}

	/** What each function references (`IrStaticReferences`): a session keeps it while the function is the same. */
	final referencesOf:(IrFunction) -> IrStaticReferences;

	function new(classList:Array<TypedClass>, initializers:SymbolMap<IrFunction>, program:IrFunctionIndex,
			@:escaping referencesOf:(IrFunction) -> IrStaticReferences) {
		this.initializers = initializers;
		this.referencesOf = referencesOf;
		functions = program;
		for (classDecl in classList) {
			classes.set(classDecl.name, classDecl);
			for (field in classDecl.fields)
				if (field.isStatic)
					staticOwners.set(classDecl.name + "." + field.name, classDecl.name);
			for (method in classDecl.methods)
				if (method.isStatic || method.isConstructor)
					memberOwners.set(method.name, classDecl.name);
				else {
					instanceMethods.set(method.name, true);
					if (method.dispatchEntry != null)
						instanceMethods.set(method.dispatchEntry, true);
				}
		}
	}

	/**
	 * Haxe's `loop`: place `name` after what its static initialization reaches. A class still being placed is not placed again;
	 * reached from another class's walk (Haxe's `loop_class`, which skips the class itself) it is a loop.
	 */
	function place(name:String):Void {
		var classDecl = classes.get(name);
		if (classDecl == null)
			return;
		if (placing.exists(name)) {
			if (!placed.exists(name) && generating[generating.length - 1] != name)
				loops.push(classDecl);
			return;
		}
		placing.set(name, true);
		generating.push(name);
		if (classDecl.base != null)
			place(classDecl.base);
		walkMember(initFunction(name));
		// Haxe walks a class's statics in name order (a map keyed by name), which decides the order of what they reach.
		// A static whose initializer is a function expression is not walked from here, only where something reads it. Haxe's
		// `walk_class` walks them without marking them walked, so a read from elsewhere walks one again, once, from there.
		var statics = [
			for (field in classDecl.fields)
				if (field.isStatic && field.isDynamicMethod != true
				&& !isFunctionExpression(field.initializer)) field.name
		];
		std.Comparison.sort(statics);
		for (field in statics) {
			var id = SymbolTable.known(name + "." + field);
			var initializer = id.isNone() ? null : initializers.get(id);
			if (initializer != null)
				walk(initializer);
		}
		generating.pop();
		placed.set(name, true);
		order.push(classDecl);
	}

	public static function isFunctionExpression(initializer:Null<TypedBody>):Bool
		return initializer != null && isFunctionExprId(initializer, TypedBody.initializerExpr(initializer));

	static function isFunctionExprId(body:TypedBody, id:TypedExprId):Bool
		return switch body.exprKindAt(id) {
			case KLambda: true;
			case KToDynamic | KNullableWrap: isFunctionExprId(body, body.exprArg0At(id));
			default: false;
		};

	/** Haxe's `walk_static_field`: the initializer or body of a static member, once. */
	function walkMember(member:String):Void {
		if (walked.exists(member))
			return;
		walked.set(member, true);
		var memberId = SymbolTable.known(member);
		var fn = memberId.isNone() ? null : initializers.get(memberId);
		if (fn == null)
			fn = functions.get(member);
		if (fn != null)
			walk(fn);
	}

	function walk(fn:IrFunction):Void {
		var references = referencesOf(fn);
		for (index in 0...references.length()) {
			var name = references.nameAt(index);
			switch references.kindAt(index) {
				case IrStaticReferences.GLOBAL, IrStaticReferences.WRITTEN:
					var owner = staticOwners.get(name);
					if (owner != null) {
						place(owner);
						walkMember(name);
					}
				case IrStaticReferences.CREATED:
					place(name);
				case IrStaticReferences.DESCRIBED:
				default:
					reference(name);
			}
		}
	}

	function reference(callee:String):Void {
		if (instanceMethods.exists(callee))
			return;
		var origin = GeneratedNames.specializationOrigin(callee);
		if (origin != callee && instanceMethods.exists(origin))
			return;
		var owner = memberOwners.get(callee);
		if (owner == null && origin != callee)
			owner = memberOwners.get(origin);
		if (owner == null && !LambdaName.is(callee)) {
			// A module function (`pack.Mod.f`) is a member of its module, as its variables are: Haxe keeps both in one class. So is
			// an abstract's static method (`pack.Counter.total`) of the abstract, whose statics its storage class keeps.
			var dot = origin.findLast(".");
			if (dot != null && origin.startIndex().isBefore(dot)) {
				var prefix = origin.slice(origin.startIndex(), dot), statics = TypeStatics.storageName(prefix);
				owner = classes.exists(statics) ? statics : ModuleFields.storageName(prefix);
			}
		}
		if (owner != null)
			place(owner);
		// A lambda's body is part of the expression it is written in, and a generated helper stands for code Haxe has inline.
		walkMember(callee);
	}
}

/**
 * What the walk of static initialization order reads of one function, in its order: the globals it reads and writes, the classes it
 * creates and the functions it calls or closes over. It depends on the function alone, so a session keeps it while the function is
 * the same object, and a function kept as its body alone is read from the body.
 */
class IrStaticReferences {
	public static inline final GLOBAL = 0;
	public static inline final CREATED = 1;
	public static inline final CALLED = 2;

	/** A type descriptor read (`TypeDescriptor`), named by its declaration: set before any static initializer runs. */
	public static inline final DESCRIBED = 3;

	/** A global written, which tells what a boot function initializes (`written`). */
	public static inline final WRITTEN = 4;

	static inline final KIND_SHIFT = 28;
	static inline final SYMBOL_MASK = (1 << KIND_SHIFT) - 1;

	var data:Null<IntColumn> = null;
	var dataStart = 0;
	var count = 0;

	/** The references of a function that makes none, shared. */
	@:processWide("an empty record, only ever read")
	static final NONE = new IrStaticReferences();

	function new() {}

	public inline function length():Int
		return count;

	inline function entryAt(index:Int):Int {
		var col = data;
		return col == null ? 0 : col[(dataStart < 0 ? 0 : dataStart) + index];
	}

	public inline function kindAt(index:Int):Int
		return entryAt(index) >>> KIND_SHIFT;

	public inline function symbolIdAt(index:Int):SymbolId
		return SymbolId.fromInt(entryAt(index) & SYMBOL_MASK);

	public inline function nameAt(index:Int):String
		return symbolIdAt(index).name();

	/** Moves unpacked entry storage into `pool` so it leaves the GC heap for `ColdArena` at idle. */
	public function packCold(pool:ColdIntPool):Void {
		var col = data;
		if (col == null || count == 0 || dataStart >= 0)
			return;
		pool.appendSlice(col, 0, count);
		col.release();
		data = pool.lastChunk;
		dataStart = pool.lastStart;
	}

	public static function of(fn:IrFunction):IrStaticReferences {
		var body = fn.encodedBody(),
			arena = compiler.ir.analysis.IrScratchArena.worker(),
			mark = arena.save(),
			buf = arena.alloc<Int>(body.rowLimit()),
			n = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var kind = switch body.opcode(row) {
					case IrOpcode.GlobalGet: GLOBAL;
					case IrOpcode.GlobalSet: WRITTEN;
					case IrOpcode.NewObject: CREATED;
					case IrOpcode.Call, IrOpcode.StaticClosure: CALLED;
					case IrOpcode.TypeDescriptor: DESCRIBED;
					default: -1;
				};
				if (kind >= 0)
					buf.set(n++, (kind << KIND_SHIFT) | body.symbol(row).symbolId().toInt());
				row = body.nextRow(row);
			}
		}
		if (n == 0) {
			compiler.ir.analysis.IrScratchArena.release(arena, mark);
			return NONE;
		}
		var col = new IntColumn();
		col.reserve(n);
		col.resize(n);
		for (i in 0...n)
			col[i] = buf.get(i);
		compiler.ir.analysis.IrScratchArena.release(arena, mark);
		var references = new IrStaticReferences();
		references.data = col;
		references.dataStart = -1;
		references.count = n;
		return references;
	}

	/** Whether two functions reference the same, in the same order. */
	public static function same(left:IrStaticReferences, right:IrStaticReferences):Bool {
		if (left == right)
			return true;
		if (left.count != right.count)
			return false;
		if (left.count == 0)
			return true;
		var ld = left.data, rd = right.data;
		if (ld == null || rd == null)
			return ld == rd;
		var lb = left.dataStart < 0 ? 0 : left.dataStart, rb = right.dataStart < 0 ? 0 : right.dataStart;
		for (index in 0...left.count)
			if (ld[lb + index] != rd[rb + index])
				return false;
		return true;
	}

	/** Adds to `into` the name of each global the function writes, in order. */
	public function written(into:Array<String>):Void {
		var col = data;
		if (col == null || count == 0)
			return;
		var base = dataStart < 0 ? 0 : dataStart;
		for (index in 0...count) {
			var entry = col[base + index];
			if ((entry >>> KIND_SHIFT) == WRITTEN)
				into.push(SymbolId.fromInt(entry & SYMBOL_MASK).name());
		}
	}

	/** Writes `references` to a store (`static-references`, ADR 0025 decision 9), so a restart does not read the body again. */
	public static function write(references:IrStaticReferences,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(references.count);
		for (index in 0...references.count) {
			output.int(references.kindAt(index));
			output.text(references.nameAt(index));
		}
	}

	public static function read(input:compiler.query.QueryStore.QueryStoreReader):IrStaticReferences {
		var n = input.count();
		if (n == 0)
			return NONE;
		var col = new IntColumn();
		col.reserve(n);
		col.resize(n);
		for (index in 0...n) {
			var kind = input.int();
			if (kind < GLOBAL || kind > WRITTEN)
				throw new compiler.core.InternalError("invalid static reference in query store");
			col[index] = (kind << KIND_SHIFT) | SymbolTable.intern(input.text()).toInt();
		}
		var references = new IrStaticReferences();
		references.data = col;
		references.dataStart = -1;
		references.count = n;
		return references;
	}
}

/**
 * The boot functions a build made (`IrProgramInitializers.staticInitializersFrom`) as a whole, and what besides queries they were
 * made of, which a later build compares: the classes in the order they were walked in, the program's functions, those the walk
 * reached, and the type descriptors. The classes of the loops are places in that class list.
 */
class StaticInitializers {
	public final ordered:Array<TypedClass>;
	public final functions:Array<IrFunction>;
	public final walked:Map<String, Bool>;
	public final descriptors:Array<compiler.types.TypeDescriptorContents>;
	public final loops:Array<Int>;
	public final result:Array<IrFunction>;

	public function new(ordered:Array<TypedClass>, functions:Array<IrFunction>, walked:Map<String, Bool>,
			descriptors:Array<compiler.types.TypeDescriptorContents>, loops:Array<Int>, result:Array<IrFunction>) {
		this.ordered = ordered;
		this.functions = functions;
		this.walked = walked;
		this.descriptors = descriptors;
		this.loops = loops;
		this.result = result;
	}
}

/**
 * A session's last static initialization order (`IrProgramAssembler.staticInitializersFrom`), with what it was worked out from: the
 * classes in module order, the initializers and the program's functions. The walk reads nothing else, and every input that is the
 * same object reads the same (a function's references are kept by the function), so the order holds while each is. A class made
 * again each build holds while what the walk reads of it is the same (`sameForOrder`); the order is kept as places in the class
 * list, so a build that takes it gets its own class objects.
 *
 * The boot functions as a whole are a memo at key 0 in the session's database (`boot`, `static-initializers`), read of the
 * generation memo (`SessionState.irGeneration`) of every function made from typed fields: the probes the walk reads and the
 * functions it returns. Each of those reads the facts the types it lowers read (`LoweringFacts`), so a fact that changes
 * makes the whole again only when a boot function read it, and a rollback that dropped one drops it too.
 */
class StaticInitializationKept {
	var classes:Array<TypedClass> = [];
	var initializerIds:Array<SymbolId> = [];
	var initializers:Array<IrFunction> = [];
	var functions:Array<IrFunction> = [];
	var order:Array<Int> = [];
	var loops:Array<Int> = [];

	/** The functions each class of the order initializes itself with, in that order. */
	public var inits(default, null):Array<IrFunction> = [];

	var kept = false;

	// The places of the classes in module order (`orderedClassesOf`), kept while the classes and the module order are.
	var orderedCacheValid = false;
	var rawClassesIn:Array<TypedClass> = [];
	var rawClassOrder:Null<Array<String>> = null;
	var orderedPlaces:Array<Int> = [];

	final database:compiler.query.QueryDatabase;

	/** The functions the boot functions are kept in (`SessionState.irGeneration`), which the whole reads. */
	final generation:compiler.query.ComputedQueryKind<IrFunction>;

	/** The boot functions as a whole, at key 0. */
	public final boot:compiler.query.ComputedQueryKind<StaticInitializers>;

	public function new(database:compiler.query.QueryDatabase,
			generation:compiler.query.ComputedQueryKind<IrFunction>) {
		this.database = database;
		this.generation = generation;
		boot = database.register(new compiler.query.ComputedQueryKind<StaticInitializers>("static-initializers",
			(left, right) -> left == right), Recomputable);
	}

	/** Drops the order, the places and the memo: they hold the typed program and its functions. */
	public function clear():Void {
		classes = [];
		initializerIds = [];
		initializers = [];
		functions = [];
		order = [];
		loops = [];
		inits = [];
		kept = false;
		orderedCacheValid = false;
		rawClassesIn = [];
		rawClassOrder = null;
		orderedPlaces = [];
		boot.clear();
	}
	static function sameStringList(left:Null<Array<String>>, right:Null<Array<String>>):Bool {
		if (left == null || right == null)
			return left == right;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i])
				return false;
		return true;
	}

	public function orderedClassesOf(classes:Array<TypedClass>, classOrder:Null<Array<String>>,
			build:() -> Array<TypedClass>):Array<TypedClass> {
		if (classOrder == null)
			return classes;
		if (orderedCacheValid && rawClassesIn.length == classes.length
			&& sameStringList(rawClassOrder, classOrder)) {
			var sameNames = true;
			for (i in 0...classes.length)
				if (classes[i] != rawClassesIn[i] && classes[i].name != rawClassesIn[i].name) {
					sameNames = false;
					break;
				}
			if (sameNames)
				return [for (place in orderedPlaces) classes[place]];
		}
		var ordered = build();
		var posByName:Map<String, Int> = [];
		for (i in 0...classes.length)
			posByName.set(classes[i].name, i);
		rawClassesIn = classes.copy();
		rawClassOrder = classOrder.copy();
		orderedPlaces = [for (c in ordered) posByName.get(c.name) ?? -1];
		orderedCacheValid = !orderedPlaces.contains(-1);
		return ordered;
	}

	static function sameInitializedFields(left:TypedClass, right:TypedClass):Bool {
		for (i in 0...left.fields.length) {
			var a = left.fields[i], b = right.fields[i];
			var aInit = a.isStatic && (a.isDynamicMethod == true || !a.isInline)
				&& TypedAstTools.hasInitializer(a);
			var bInit = b.isStatic && (b.isDynamicMethod == true || !b.isInline)
				&& TypedAstTools.hasInitializer(b);
			if (aInit != bInit)
				return false;
			if (aInit && a != b)
				return false;
		}
		return true;
	}

	static function sameWalkReferences(left:IrStaticReferences, right:IrStaticReferences):Bool {
		var lLen = left.length(), rLen = right.length();
		var li = 0, ri = 0;
		while (true) {
			while (li < lLen && left.kindAt(li) == IrStaticReferences.DESCRIBED)
				li++;
			while (ri < rLen && right.kindAt(ri) == IrStaticReferences.DESCRIBED)
				ri++;
			if (li >= lLen || ri >= rLen)
				return li >= lLen && ri >= rLen;
			if (left.kindAt(li) != right.kindAt(ri) || left.symbolIdAt(li) != right.symbolIdAt(ri))
				return false;
			li++;
			ri++;
		}
	}

	/**
	 * The boot functions kept as a whole, when they were made from these classes, functions and descriptors and none of the boot
	 * functions they read changed; else null. A function other than the one walked before holds while it references what that one
	 * did, or the walk never reached it.
	 */
	public function heldBoot(ordered:Array<TypedClass>, functions:Array<IrFunction>,
			descriptors:Array<compiler.types.TypeDescriptorContents>,
			references:(IrFunction) -> IrStaticReferences):Null<StaticInitializers> {
		var held = boot.kept(0);
		if (held == null || held.loops.contains(-1))
			return null;
		if (!((descriptors.length == 0 && held.descriptors.length == 0) || descriptors == held.descriptors))
			return null;
		if (ordered.length != held.ordered.length)
			return null;
		for (i in 0...ordered.length)
			if (ordered[i] != held.ordered[i]
				&& (!sameForOrder(ordered[i], held.ordered[i]) || !sameInitializedFields(ordered[i], held.ordered[i])))
				return null;
		var aligned = functions.length == held.functions.length;
		if (aligned)
			for (i in 0...functions.length) {
				var fn = functions[i], prev = held.functions[i];
				if (fn != prev) {
					if (fn.name != prev.name) {
						aligned = false;
						break;
					}
					if (held.walked.exists(fn.name) && !sameWalkReferences(references(fn), references(prev)))
						return null;
				}
			}
		if (!aligned) {
			// Demand lowering can add or drop functions unrelated to static initialization: verify only the functions
			// that static initialization walked (which includes every class's `__init__`).
			var prevByName:Map<String, IrFunction> = [], curByName:Map<String, IrFunction> = [];
			for (fn in held.functions)
				if (held.walked.exists(fn.name))
					prevByName.set(fn.name, fn);
			for (fn in functions)
				if (held.walked.exists(fn.name))
					curByName.set(fn.name, fn);
			for (name in held.walked.keys()) {
				var prev = prevByName.get(name), cur = curByName.get(name);
				if (prev == null) {
					if (cur != null)
						return null;
				} else if (cur == null || (cur != prev && !sameWalkReferences(references(cur), references(prev))))
					return null;
			}
		}
		return boot.current(database, boot.slotOf(0)) ? held : null;
	}

	/** The boot functions `held` keeps (`heldBoot`), with the loops' warnings added to `warnings`. */
	public function reuseBoot(held:StaticInitializers, ordered:Array<TypedClass>,
			warnings:Null<Array<Diagnostic>>):Array<IrFunction> {
		if (warnings != null)
			for (idx in held.loops)
				warnings.push(StaticInitializationOrder.loopWarning(ordered[idx]));
		return held.result.copy();
	}

	/**
	 * Keeps the boot functions `result` as a whole, made from `ordered`, `functions` and `descriptors`, with the generation memos of
	 * `made`, the functions made from typed fields, as its reads.
	 */
	public function keepBoot(ordered:Array<TypedClass>, functions:Array<IrFunction>, walked:Map<String, Bool>,
			descriptors:Array<compiler.types.TypeDescriptorContents>, loops:Array<TypedClass>, result:Array<IrFunction>,
			made:Array<IrFunction>):Void {
		var places:Map<String, Int> = [];
		for (i in 0...ordered.length)
			places.set(ordered[i].name, i);
		var reads = [
			for (fn in made)
				compiler.query.QueryKind.QueryRead.of(generation.index, generation.slotFor(fn.symbol.id))
		];
		reads.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		boot.put(database, 0,
			new StaticInitializers(ordered.copy(), functions.copy(), walked, descriptors,
			[for (c in loops) places.get(c.name) ?? -1], result.copy()), reads);
	}

	/** `--check-reuse`: the boot functions kept as a whole (`held`) are the ones made again (`fresh`). */
	public static function checkBoot(held:StaticInitializers, fresh:Array<IrFunction>):Void {
		if (held.result.length != fresh.length)
			throw new compiler.core.InternalError("--check-reuse: the kept static initializers count differs from fresh");
		for (i in 0...fresh.length)
			if (!compiler.ir.codec.IrFunctionStateEquality.same(held.result[i], fresh[i]))
				throw new compiler.core.InternalError('--check-reuse: the kept static initializer "${held.result[i].name}" differs from fresh');
	}

	/** Whether the order kept was worked out from these inputs. */
	public function holds(classes:Array<TypedClass>, initializers:SymbolMap<IrFunction>,
			functions:Array<IrFunction>):Bool {
		if (!kept || classes.length != this.classes.length || functions.length != this.functions.length)
			return false;
		for (index in 0...functions.length)
			if (functions[index] != this.functions[index])
				return false;
		var index = 0;
		for (id => fn in initializers) {
			if (index >= initializerIds.length || initializerIds[index] != id || this.initializers[index] != fn)
				return false;
			index++;
		}
		if (index != initializerIds.length)
			return false;
		for (index in 0...classes.length)
			if (!sameForOrder(classes[index], this.classes[index]))
				return false;
		return true;
	}

	/** The order kept, of `classes`, which `holds`. */
	public function orderOf(classes:Array<TypedClass>):Array<TypedClass>
		return [for (index in order) classes[index]];

	public function loopsOf(classes:Array<TypedClass>):Array<TypedClass>
		return [for (index in loops) classes[index]];

	public function keep(classes:Array<TypedClass>, initializers:SymbolMap<IrFunction>, functions:Array<IrFunction>,
			order:Array<TypedClass>, loops:Array<TypedClass>, inits:Array<IrFunction>):Void {
		var places:Map<String, Int> = [];
		for (index in 0...classes.length)
			places.set(classes[index].name, index);
		this.classes = classes.copy();
		initializerIds = [for (id in initializers.keys()) id];
		this.initializers = [for (fn in initializers) fn];
		this.functions = functions.copy();
		this.order = [for (classDecl in order) places.get(classDecl.name) ?? -1];
		this.loops = [for (classDecl in loops) places.get(classDecl.name) ?? -1];
		this.inits = inits;
		kept = !this.order.contains(-1) && !this.loops.contains(-1);
	}

	/** What the walk reads of a class (`StaticInitializationOrder.new`, `place`) is the same in both. */
	static function sameForOrder(left:TypedClass, right:TypedClass):Bool {
		if (left == right)
			return true;
		if (left.name != right.name || left.base != right.base || left.fields.length != right.fields.length
			|| left.methods.length != right.methods.length)
			return false;
		for (index in 0...left.fields.length) {
			var a = left.fields[index], b = right.fields[index];
			if (a.name != b.name || a.isStatic != b.isStatic || a.isDynamicMethod != b.isDynamicMethod
				|| StaticInitializationOrder.isFunctionExpression(a.initializer)
				!= StaticInitializationOrder.isFunctionExpression(b.initializer))
				return false;
		}
		for (index in 0...left.methods.length) {
			var a = left.methods[index], b = right.methods[index];
			if (a.name != b.name || a.isStatic != b.isStatic || a.isConstructor != b.isConstructor
				|| a.dispatchEntry != b.dispatchEntry)
				return false;
		}
		return true;
	}

	/** `--check-reuse`: the order kept is the order worked out afresh. */
	public function check(classes:Array<TypedClass>, order:Array<TypedClass>, loops:Array<TypedClass>,
			inits:Array<IrFunction>):Void {
		function same<T>(left:Array<T>, right:Array<T>):Bool {
			if (left.length != right.length)
				return false;
			for (index in 0...left.length)
				if (left[index] != right[index])
					return false;
			return true;
		}
		if (!same(orderOf(classes), order) || !same(loopsOf(classes), loops) || !same(this.inits, inits))
			throw new compiler.core.InternalError("--check-reuse: the static initialization order kept differs from the one worked out afresh");
	}
}
