package compiler.ir.pipeline;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.semantic.LambdaName;
import compiler.semantic.ModuleFields;
import compiler.semantic.TypeStatics;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedExpression;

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
			var order = Reflect.compare(leftParts[index], rightParts[index]);
			if (order != 0)
				return order;
			index++;
		}
		if (leftParts.length != rightParts.length)
			return leftParts.length - rightParts.length;
		return Reflect.compare(leftName, rightName);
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

	final initializers:Map<String, IrFunction>;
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
	public static function of(classes:Array<TypedClass>, initializers:Map<String, IrFunction>,
			program:IrFunctionIndex, ?references:IrFunction->IrStaticReferences):{
				order:Array<TypedClass>,
				loops:Array<TypedClass>
			} {
		var result = ofWalk(classes, initializers, program, references);
		return {order: result.order, loops: result.loops};
	}

	/** Same as `of`, also returning the map of all member/init names consulted by the walk. */
	public static function ofWalk(classes:Array<TypedClass>, initializers:Map<String, IrFunction>,
			program:IrFunctionIndex, ?references:IrFunction->IrStaticReferences):{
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
	final referencesOf:IrFunction->IrStaticReferences;

	function new(classList:Array<TypedClass>, initializers:Map<String, IrFunction>, program:IrFunctionIndex,
			@:escaping referencesOf:IrFunction->IrStaticReferences) {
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
		statics.sort(Reflect.compare);
		for (field in statics) {
			var initializer = initializers.get(name + "." + field);
			if (initializer != null)
				walk(initializer);
		}
		generating.pop();
		placed.set(name, true);
		order.push(classDecl);
	}

	public static function isFunctionExpression(initializer:Null<TypedExpression>):Bool
		return initializer != null && switch initializer.expression {
			case TLambda(_, _, _): true;
			case TToDynamic(value), TNullableWrap(value): isFunctionExpression(value);
			case _: false;
		};

	/** Haxe's `walk_static_field`: the initializer or body of a static member, once. */
	function walkMember(member:String):Void {
		if (walked.exists(member))
			return;
		walked.set(member, true);
		var fn = initializers.get(member);
		if (fn == null)
			fn = functions.get(member);
		if (fn != null)
			walk(fn);
	}

	function walk(fn:IrFunction):Void {
		var references = referencesOf(fn);
		for (index in 0...references.kinds.length) {
			var name = references.names[index];
			switch references.kinds[index] {
				case IrStaticReferences.GLOBAL:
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
		var owner = memberOwners.get(callee);
		if (owner == null && !LambdaName.is(callee)) {
			// A module function (`pack.Mod.f`) is a member of its module, as its variables are: Haxe keeps both in one class. So is
			// an abstract's static method (`pack.Counter.total`) of the abstract, whose statics its storage class keeps.
			var dot = callee.lastIndexOf(".");
			if (dot > 0) {
				var prefix = callee.substr(0, dot), statics = TypeStatics.storageName(prefix);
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
 * What the walk of static initialization order reads of one function, in its order: the globals it reads or writes, the classes it
 * creates and the functions it calls or closes over. It depends on the function alone, so a session keeps it while the function is
 * the same object, and a function kept as its body alone is read from the body.
 */
class IrStaticReferences {
	public static inline final GLOBAL = 0;
	public static inline final CREATED = 1;
	public static inline final CALLED = 2;

	/** A type descriptor read (`TypeDescriptor`), named by its declaration: set before any static initializer runs. */
	public static inline final DESCRIBED = 3;

	public final kinds:Array<Int> = [];
	public final names:Array<String> = [];

	function new() {}

	public static function of(fn:IrFunction):IrStaticReferences {
		var references = new IrStaticReferences(), body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.GlobalGet, IrOpcode.GlobalSet:
						references.add(GLOBAL, body.symbol(row).name);
					case IrOpcode.NewObject:
						references.add(CREATED, body.symbol(row).name);
					case IrOpcode.Call, IrOpcode.StaticClosure:
						references.add(CALLED, body.symbol(row).name);
					case IrOpcode.TypeDescriptor:
						references.add(DESCRIBED, body.symbol(row).name);
					default:
				}
				row = body.nextRow(row);
			}
		}
		return references;
	}

	/** Whether two functions reference the same, in the same order. */
	public static function same(left:IrStaticReferences, right:IrStaticReferences):Bool {
		if (left.kinds.length != right.kinds.length)
			return false;
		for (index in 0...left.kinds.length)
			if (left.kinds[index] != right.kinds[index] || left.names[index] != right.names[index])
				return false;
		return true;
	}

	inline function add(kind:Int, name:String):Void {
		kinds.push(kind);
		names.push(name);
	}

	/** Writes `references` to a store (`static-references`, ADR 0025 decision 9), so a restart does not read the body again. */
	public static function write(references:IrStaticReferences,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(references.kinds.length);
		for (index in 0...references.kinds.length) {
			output.int(references.kinds[index]);
			output.text(references.names[index]);
		}
	}

	public static function read(input:compiler.query.QueryStore.QueryStoreReader):IrStaticReferences {
		var references = new IrStaticReferences();
		for (_ in 0...input.count()) {
			var kind = input.int();
			if (kind < GLOBAL || kind > DESCRIBED)
				throw new compiler.core.InternalError("invalid static reference in query store");
			references.add(kind, input.text());
		}
		return references;
	}
}

/**
 * A session's last static initialization order (`IrProgramAssembler.staticInitializersFrom`), with what it was worked out from: the
 * classes in module order, the initializers and the program's functions. The walk reads nothing else, and every input that is the
 * same object reads the same (a function's references are kept by the function), so the order holds while each is. A class made
 * again each build holds while what the walk reads of it is the same (`sameForOrder`); the order is kept as places in the class
 * list, so a build that takes it gets its own class objects.
 */
class StaticInitializationKept {
	var classes:Array<TypedClass> = [];
	var initializerNames:Array<String> = [];
	var initializers:Array<IrFunction> = [];
	var functions:Array<IrFunction> = [];
	var order:Array<Int> = [];
	var loops:Array<Int> = [];

	/** The functions each class of the order initializes itself with, in that order. */
	public var inits(default, null):Array<IrFunction> = [];

	var kept = false;

	// Full result cache for `IrProgramInitializers.staticInitializersFrom`.
	var orderedCacheValid = false;
	var rawClassesIn:Array<TypedClass> = [];
	var rawClassOrder:Null<Array<String>> = null;
	var orderedPlaces:Array<Int> = [];

	var fullKept = false;
	var fullOrdered:Array<TypedClass> = [];
	var fullFunctions:Array<IrFunction> = [];
	var fullWalked:Map<String, Bool> = [];
	var fullDescriptors:Array<compiler.types.TypeDescriptorContents> = [];
	var fullLoops:Array<Int> = [];
	var fullResult:Array<IrFunction> = [];

	public function new() {}

	static function sameStringList(left:Null<Array<String>>, right:Null<Array<String>>):Bool {
		if (left == right)
			return true;
		if (left == null || right == null || left.length != right.length)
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
				&& (a.initializer != null || a.hasStoredInitializer == true);
			var bInit = b.isStatic && (b.isDynamicMethod == true || !b.isInline)
				&& (b.initializer != null || b.hasStoredInitializer == true);
			if (aInit != bInit)
				return false;
			if (aInit && a != b)
				return false;
		}
		return true;
	}

	static function sameWalkReferences(left:IrStaticReferences, right:IrStaticReferences):Bool {
		var lKinds = left.kinds, rKinds = right.kinds;
		var lLen = lKinds.length, rLen = rKinds.length;
		var li = 0, ri = 0;
		while (true) {
			while (li < lLen && lKinds[li] == IrStaticReferences.DESCRIBED)
				li++;
			while (ri < rLen && rKinds[ri] == IrStaticReferences.DESCRIBED)
				ri++;
			if (li >= lLen || ri >= rLen)
				return li >= lLen && ri >= rLen;
			if (lKinds[li] != rKinds[ri] || left.names[li] != right.names[ri])
				return false;
			li++;
			ri++;
		}
	}

	public function fullHolds(ordered:Array<TypedClass>, functions:Array<IrFunction>,
			descriptors:Array<compiler.types.TypeDescriptorContents>,
			references:IrFunction->IrStaticReferences, flipped:Bool):Bool {
		if (!fullKept || flipped)
			return false;
		if (!((descriptors.length == 0 && fullDescriptors.length == 0) || descriptors == fullDescriptors))
			return false;
		if (ordered.length != fullOrdered.length || functions.length != fullFunctions.length)
			return false;
		for (i in 0...ordered.length)
			if (ordered[i] != fullOrdered[i]
				&& (!sameForOrder(ordered[i], fullOrdered[i]) || !sameInitializedFields(ordered[i], fullOrdered[i])))
				return false;
		for (i in 0...functions.length) {
			var fn = functions[i], prev = fullFunctions[i];
			if (fn != prev) {
				if (fn.name != prev.name)
					return false;
				if (fullWalked.exists(fn.name) && !sameWalkReferences(references(fn), references(prev)))
					return false;
			}
		}
		return true;
	}

	public function reuseFull(ordered:Array<TypedClass>, warnings:Null<Array<Diagnostic>>):Array<IrFunction> {
		if (warnings != null)
			for (idx in fullLoops)
				warnings.push(StaticInitializationOrder.loopWarning(ordered[idx]));
		return fullResult.copy();
	}

	public function keepFull(ordered:Array<TypedClass>, functions:Array<IrFunction>, walked:Map<String, Bool>,
			descriptors:Array<compiler.types.TypeDescriptorContents>, loops:Array<TypedClass>,
			result:Array<IrFunction>):Void {
		var places:Map<String, Int> = [];
		for (i in 0...ordered.length)
			places.set(ordered[i].name, i);
		fullOrdered = ordered.copy();
		fullFunctions = functions.copy();
		fullWalked = walked;
		fullDescriptors = descriptors;
		fullLoops = [for (c in loops) places.get(c.name) ?? -1];
		fullResult = result.copy();
		fullKept = !fullLoops.contains(-1);
	}

	public function checkFull(fresh:Array<IrFunction>):Void {
		if (fullResult.length != fresh.length)
			throw new compiler.core
				.InternalError("--check-reuse: the kept static initializers count differs from fresh");
		for (i in 0...fresh.length)
			if (!compiler.ir.codec.IrFunctionStateEquality.same(fullResult[i], fresh[i]))
				throw new compiler.core
					.InternalError('--check-reuse: the kept static initializer "${fullResult[i].name}" differs from fresh');
	}

	/** Whether the order kept was worked out from these inputs. */
	public function holds(classes:Array<TypedClass>, initializers:Map<String, IrFunction>,
			functions:Array<IrFunction>):Bool {
		if (!kept || classes.length != this.classes.length || functions.length != this.functions.length)
			return false;
		for (index in 0...functions.length)
			if (functions[index] != this.functions[index])
				return false;
		var index = 0;
		for (name => fn in initializers) {
			if (index >= initializerNames.length || initializerNames[index] != name || this.initializers[index] != fn)
				return false;
			index++;
		}
		if (index != initializerNames.length)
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

	public function keep(classes:Array<TypedClass>, initializers:Map<String, IrFunction>, functions:Array<IrFunction>,
			order:Array<TypedClass>, loops:Array<TypedClass>, inits:Array<IrFunction>):Void {
		var places:Map<String, Int> = [];
		for (index in 0...classes.length)
			places.set(classes[index].name, index);
		this.classes = classes.copy();
		initializerNames = [for (name in initializers.keys()) name];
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
			throw new compiler.core
				.InternalError("--check-reuse: the static initialization order kept differs from the one worked out afresh");
	}
}
