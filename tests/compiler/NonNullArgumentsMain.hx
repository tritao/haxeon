import compiler.backend.hl.lower.HlLower;
import compiler.ir.analysis.IrNonNullFields;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction.IrRetention;
import compiler.ir.model.IrSymbol;

/**
 * The arguments `IrNonNullFields` proves never null on entry, from every call of a function only called directly, and the null
 * checks HashLink lowering drops for them; and every way a function is called otherwise, or given a value that may be null, keeps
 * its checks.
 */
class NonNullArgumentsMain {
	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;

	static final BOX:IrObject = {
		name: "Box",
		isValue: false,
		base: null,
		interfaces: [],
		fields: [{name: "value", type: I32}],
		methods: []
	};

	/** How a test program calls `read`, the function whose argument is asked about. */
	static inline final FRESH = 0;

	static inline final NULL = 1;
	static inline final CLOSURE = 2;
	static inline final EXPOSED = 3;
	static inline final METHOD = 4;
	static inline final DYNAMIC = 5;
	static inline final FORWARDED = 6;
	static inline final FORWARDED_NULL = 7;
	static inline final RUNTIME_NAME = 8;
	static inline final FLOW_BRANCH = 9;
	static inline final FLOW_DEREF = 10;
	static inline final METHOD_VIRTUAL = 11;
	static inline final METHOD_OVERRIDE_NULL = 12;
	static inline final METHOD_DYNAMIC_REFLECT = 13;

	static function main():Void {
		var proven = [
			FRESH => true,
			METHOD => true,
			METHOD_VIRTUAL => true,
			FORWARDED => true,
			FLOW_BRANCH => true,
			FLOW_DEREF => true
		];
		for (shape in [
			FRESH, NULL, CLOSURE, EXPOSED, METHOD, METHOD_VIRTUAL, METHOD_OVERRIDE_NULL, METHOD_DYNAMIC_REFLECT,
			DYNAMIC, FORWARDED, FORWARDED_NULL, RUNTIME_NAME, FLOW_BRANCH, FLOW_DEREF
		]) {
			var made = program(shape), name = readName(shape), expected = proven.exists(shape);
			var arguments = IrNonNullFields.of(made).argumentsOf(name), checked = isMethodShape(shape) ? 1 : 0;
			expect(expected ? arguments.length == 1 && arguments[0] == checked : arguments.indexOf(checked) < 0,
				'shape $shape: ${expected ? "the argument every call passes non-null is proven" : "the argument is not proven"}, got $arguments');
			var checks = nullChecks(made, name);
			expect(checks == (expected ? 0 : 1),
				'shape $shape: HashLink lowering of $name keeps ${expected ? "no" : "its"} null check, got $checks');
			if (shape == METHOD_OVERRIDE_NULL) {
				var subArgs = IrNonNullFields.of(made).argumentsOf("SubBox.read");
				expect(subArgs.indexOf(1) < 0,
					'shape $shape: base MethodCall passing null must disqualify subclass override SubBox.read, got $subArgs');
				var subChecks = nullChecks(made, "SubBox.read");
				expect(subChecks == 1,
					'shape $shape: HashLink lowering of SubBox.read keeps its null check, got $subChecks');
			}
		}
		checkMethodEdgeCases();
		checkFieldFromArgument();
		checkNonNullReturns();
		checkReturnFeedback();
		checkClosureNullChecks();
		checkExtendedNullFacts();
		checkNonNullGlobals();
		checkMultiBlockConstructor();
		Sys.println("PASS: arguments every direct or concrete method call passes non-null need no check; any other call keeps it");
	}

	static inline function isMethodShape(shape:Int):Bool
		return shape == METHOD || shape == METHOD_VIRTUAL || shape == METHOD_OVERRIDE_NULL
			|| shape == METHOD_DYNAMIC_REFLECT;

	/** The name of the function whose argument a program of `shape` reads. */
	static function readName(shape:Int):String
		return switch shape {
			case METHOD, METHOD_VIRTUAL, METHOD_OVERRIDE_NULL, METHOD_DYNAMIC_REFLECT: "Box.read";
			case RUNTIME_NAME: "__read";
			default: "read";
		};

	/**
	 * A program whose function `read` (or the name `readName` gives) dereferences its argument, called from `main` as `shape`
	 * says: with a fresh object, with null, through a closure, exposed to the host, as a method (whose receiver comes first),
	 * with a dynamic value cast to the class, through a function that forwards its own argument (given a fresh object or null), or
	 * under a runtime function's name.
	 */
	static function program(shape:Int):IrProgram {
		var made = new IrProgram("main"), name = readName(shape), isMethod = isMethodShape(shape);
		made.objects.push(isMethod ? {
			name: BOX.name,
			isValue: BOX.isValue,
			base: BOX.base,
			interfaces: BOX.interfaces,
			fields: BOX.fields,
			methods: [{name: "read", functionName: IrSymbol.of("Box.read")}]
		} : BOX);
		if (shape == METHOD_OVERRIDE_NULL) {
			made.objects.push({
				name: "SubBox",
				isValue: false,
				base: "Box",
				interfaces: [],
				fields: [],
				methods: [{name: "read", functionName: IrSymbol.of("SubBox.read")}]
			});
		}
		var b = new IrBuilder();
		if (isMethod)
			b.argument("this", Obj("Box"));
		var box = b.argument("box", Obj("Box"));
		b.returnValue(b.fieldGet(box, "value", I32));
		made.functions.push(b.finish(name, I32, Ordinary, null, false,
			shape == EXPOSED ? IrRetention.Expose : IrRetention.Reachable));
		if (shape == METHOD_OVERRIDE_NULL) {
			b = new IrBuilder();
			b.argument("this", Obj("SubBox"));
			var subArg = b.argument("box", Obj("Box"));
			b.returnValue(b.fieldGet(subArg, "value", I32));
			made.functions.push(b.finish("SubBox.read", I32, Ordinary));
		}
		if (shape == METHOD_DYNAMIC_REFLECT) {
			made.natives.push({
				name: "__reflect_field",
				library: "haxeon_runtime",
				symbol: "__reflect_field",
				arguments: [Dyn, Bytes],
				result: Dyn
			});
		}
		if (shape == FORWARDED || shape == FORWARDED_NULL) {
			b = new IrBuilder();
			var forwarded = b.argument("box", Obj("Box"));
			b.returnValue(b.call(name, [forwarded], I32));
			made.functions.push(b.finish("forward", I32, Ordinary));
		}
		b = new IrBuilder();
		var fresh = b.newObject("Box"), callee = shape == FORWARDED || shape == FORWARDED_NULL ? "forward" : name;
		var given = switch shape {
			case NULL, FORWARDED_NULL: b.constNull(Obj("Box"));
			case DYNAMIC, FLOW_BRANCH, FLOW_DEREF: b.safeCast(b.call("unknown", [], Dyn), Obj("Box"));
			default: fresh;
		};
		if (shape == CLOSURE)
			b.staticClosure(name, Function([Obj("Box")], I32));
		if (shape == METHOD_VIRTUAL) {
			b.call(callee, [fresh, fresh], I32);
			var dynArg = b.safeCast(b.call("unknown", [], Dyn), Obj("Box"));
			b.fieldGet(dynArg, "value", I32);
			b.returnValue(b.methodCall(fresh, "read", [dynArg], I32));
		} else if (shape == METHOD_OVERRIDE_NULL) {
			var sub = b.newObject("SubBox");
			b.methodCall(sub, "read", [fresh], I32);
			b.returnValue(b.methodCall(fresh, "read", [b.constNull(Obj("Box"))], I32));
		} else if (shape == METHOD_DYNAMIC_REFLECT) {
			b.call("__reflect_field", [b.toDyn(fresh), b.constString("read")], Dyn);
			b.returnValue(b.methodCall(fresh, "read", [fresh], I32));
		} else {
			b.call(callee, isMethod ? [fresh, fresh] : [fresh], I32);
			if (shape == FLOW_BRANCH) {
				var isNull = b.equal(given, b.constNull(Obj("Box"))),
					onNull = b.createBlock(),
					onNonNull = b.createBlock();
				b.branch(isNull, onNull, onNonNull);
				b.select(onNull);
				b.returnValue(b.constInt(0));
				b.select(onNonNull);
				b.returnValue(b.call(callee, [given], I32));
			} else {
				if (shape == FLOW_DEREF)
					b.fieldGet(given, "value", I32);
				b.returnValue(b.call(callee, isMethod ? [fresh, given] : [given], I32));
			}
		}
		made.functions.push(b.finish("main", I32, Ordinary));
		b = new IrBuilder();
		b.returnValue(b.constNull(Dyn));
		made.functions.push(b.finish("unknown", Dyn, Ordinary));
		return made;
	}

	/** The null checks of function `name` as HashLink lowering writes it. */
	static function nullChecks(program:IrProgram, name:String):Int {
		var code = HlLower.lower(program), position = code.functionNames.indexOf(name), checks = 0;
		expect(position >= 0, 'lowering wrote no function $name');
		for (opcode in code.functions[position].opcodes)
			switch opcode {
				case NullCheck(_):
					checks++;
				default:
			}
		return checks;
	}

	/**
	 * A field a constructor sets from its argument is never null when every construction passes a non-null value, as a `final`
	 * field given by its constructor is; one construction given null makes it nullable.
	 */
	static function checkFieldFromArgument():Void {
		function program(passesNull:Bool):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "Holder",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "label", type: Bytes}],
				methods: []
			});
			var b = new IrBuilder(), receiver = b.argument("this", Obj("Holder")), label = b.argument("label", Bytes);
			b.fieldSet(receiver, "label", label);
			b.returnValue(b.constVoid());
			made.functions.push(b.finish("Holder.new", Void, Ordinary));
			b = new IrBuilder();
			var first = b.newObject("Holder");
			b.call("Holder.new", [first, b.constString("set")], Void);
			var second = b.newObject("Holder");
			b.call("Holder.new", [second, passesNull ? b.constNull(Bytes) : b.constString("also set")], Void);
			b.returnValue(b.constVoid());
			made.functions.push(b.finish("main", Void, Ordinary));
			return made;
		}
		var given = IrNonNullFields.of(program(false));
		expect(given.fieldsOf("Holder").exists("label") && given.argumentsOf("Holder.new").indexOf(1) >= 0,
			"a field every construction sets from a non-null argument is never null");
		var unknown = IrNonNullFields.of(program(true));
		expect(!unknown.fieldsOf("Holder").exists("label") && unknown.argumentsOf("Holder.new").indexOf(1) < 0,
			"a construction given null makes the argument and the field it sets nullable");
	}

	/**
	 * A `MethodCall` on a `Dyn` receiver, an `InstanceClosure` of a method, or a runtime-invoked method (`__compare`) must never
	 * prove its non-receiver arguments.
	 */
	static function checkMethodEdgeCases():Void {
		// 1. MethodCall on a Dyn receiver disqualifies any method with that name.
		var dynProg = new IrProgram("main");
		dynProg.objects.push({
			name: "Box",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "value", type: I32}],
			methods: [{name: "read", functionName: IrSymbol.of("Box.read")}]
		});
		var b = new IrBuilder();
		b.argument("this", Obj("Box"));
		var arg = b.argument("box", Obj("Box"));
		b.returnValue(b.fieldGet(arg, "value", I32));
		dynProg.functions.push(b.finish("Box.read", I32, Ordinary));
		b = new IrBuilder();
		var fresh = b.newObject("Box");
		b.returnValue(b.methodCall(b.toDyn(fresh), "read", [fresh], I32));
		dynProg.functions.push(b.finish("main", I32, Ordinary));
		expect(IrNonNullFields.of(dynProg).argumentsOf("Box.read").indexOf(1) < 0,
			"a MethodCall on a Dyn receiver must disqualify Box.read");

		// 2. InstanceClosure of a method disqualifies it.
		var closureProg = new IrProgram("main");
		closureProg.objects.push({
			name: "Box",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "value", type: I32}],
			methods: [{name: "read", functionName: IrSymbol.of("Box.read")}]
		});
		b = new IrBuilder();
		b.argument("this", Obj("Box"));
		arg = b.argument("box", Obj("Box"));
		b.returnValue(b.fieldGet(arg, "value", I32));
		closureProg.functions.push(b.finish("Box.read", I32, Ordinary));
		b = new IrBuilder();
		fresh = b.newObject("Box");
		b.instanceClosure("Box.read", fresh, Function([Obj("Box")], I32));
		b.returnValue(b.methodCall(fresh, "read", [fresh], I32));
		closureProg.functions.push(b.finish("main", I32, Ordinary));
		expect(IrNonNullFields.of(closureProg).argumentsOf("Box.read").indexOf(1) < 0,
			"an InstanceClosure of Box.read must disqualify Box.read");

		// 3. Runtime-invoked method (`__compare`) is never proven.
		var rtProg = new IrProgram("main");
		rtProg.objects.push({
			name: "Box",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "value", type: I32}],
			methods: [{name: "__compare", functionName: IrSymbol.of("Box.__compare")}]
		});
		b = new IrBuilder();
		b.argument("this", Obj("Box"));
		arg = b.argument("other", Obj("Box"));
		b.returnValue(b.fieldGet(arg, "value", I32));
		rtProg.functions.push(b.finish("Box.__compare", I32, Ordinary));
		b = new IrBuilder();
		fresh = b.newObject("Box");
		b.returnValue(b.methodCall(fresh, "__compare", [fresh], I32));
		rtProg.functions.push(b.finish("main", I32, Ordinary));
		expect(IrNonNullFields.of(rtProg).argumentsOf("Box.__compare").indexOf(1) < 0,
			"runtime-invoked method __compare must never have its arguments proven");
	}

	/**
	 * Interprocedural non-null return summaries: fresh returns, transitive call returns, and flow-proven returns are proven
	 * non-null and drop `NullCheck`s at call sites, while nullable returns (and their callers) keep their checks.
	 */
	static function checkNonNullReturns():Void {
		var prog = new IrProgram("main");
		prog.objects.push(BOX);
		// makeBox(): returns a fresh Box.
		var b = new IrBuilder();
		b.returnValue(b.newObject("Box"));
		prog.functions.push(b.finish("makeBox", Obj("Box"), Ordinary));
		// wrapBox(): transitively returns makeBox().
		b = new IrBuilder();
		b.returnValue(b.call("makeBox", [], Obj("Box")));
		prog.functions.push(b.finish("wrapBox", Obj("Box"), Ordinary));
		// orDefault(x): if (x == null) return new Box(); return x;
		b = new IrBuilder();
		var arg = b.argument("x", Obj("Box")),
			isNull = b.equal(arg, b.constNull(Obj("Box"))),
			onNull = b.createBlock(),
			onNonNull = b.createBlock();
		b.branch(isNull, onNull, onNonNull);
		b.select(onNull);
		b.returnValue(b.newObject("Box"));
		b.select(onNonNull);
		b.returnValue(arg);
		prog.functions.push(b.finish("orDefault", Obj("Box"), Ordinary));
		// maybeBox(flag): returns Box or null.
		b = new IrBuilder();
		var flag = b.argument("flag", Bool), yes = b.createBlock(), no = b.createBlock();
		b.branch(flag, yes, no);
		b.select(yes);
		b.returnValue(b.newObject("Box"));
		b.select(no);
		b.returnValue(b.constNull(Obj("Box")));
		prog.functions.push(b.finish("maybeBox", Obj("Box"), Ordinary));
		// wrapMaybe(flag): transitively returns maybeBox(flag).
		b = new IrBuilder();
		var wflag = b.argument("flag", Bool);
		b.returnValue(b.call("maybeBox", [wflag], Obj("Box")));
		prog.functions.push(b.finish("wrapMaybe", Obj("Box"), Ordinary));
		// useProven(): dereferences wrapBox() and orDefault(null) -> 0 NullChecks.
		b = new IrBuilder();
		var a = b.call("wrapBox", [], Obj("Box")),
			c = b.call("orDefault", [b.constNull(Obj("Box"))], Obj("Box"));
		b.returnValue(b.add(b.fieldGet(a, "value", I32), b.fieldGet(c, "value", I32)));
		prog.functions.push(b.finish("useProven", I32, Ordinary));
		// useNullable(): dereferences wrapMaybe(false) -> 1 NullCheck.
		b = new IrBuilder();
		var d = b.call("wrapMaybe", [b.constBool(false)], Obj("Box"));
		b.returnValue(b.fieldGet(d, "value", I32));
		prog.functions.push(b.finish("useNullable", I32, Ordinary));
		// main(): calls both.
		b = new IrBuilder();
		b.returnValue(b.add(b.call("useProven", [], I32), b.call("useNullable", [], I32)));
		prog.functions.push(b.finish("main", I32, Ordinary));

		var analysis = IrNonNullFields.of(prog);
		expect(analysis.returnsNonNull("makeBox"), "makeBox returns a fresh object");
		expect(analysis.returnsNonNull("wrapBox"), "wrapBox transitively returns makeBox");
		expect(analysis.returnsNonNull("orDefault"), "orDefault flow-proves its non-null return");
		expect(!analysis.returnsNonNull("maybeBox"), "maybeBox can return null");
		expect(!analysis.returnsNonNull("wrapMaybe"), "wrapMaybe forwards nullable maybeBox");
		expect(nullChecks(prog, "useProven") == 0, "dereferencing proven non-null returns needs no NullCheck");
		expect(nullChecks(prog, "useNullable") == 1, "dereferencing nullable return keeps its NullCheck");
	}

	/**
	 * Transitive feedback: a proven non-null return stored into a field proves the field non-null, which proves a getter
	 * returning that field non-null, which proves an argument receiving that getter's result non-null.
	 */
	static function checkReturnFeedback():Void {
		function program(nullableFactory:Bool):IrProgram {
			var prog = new IrProgram("main");
			prog.objects.push(BOX);
			prog.objects.push({
				name: "Holder",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "box", type: Obj("Box")}],
				methods: [{name: "getBox", functionName: IrSymbol.of("Holder.getBox")}]
			});
			var b = new IrBuilder();
			b.returnValue(nullableFactory ? b.constNull(Obj("Box")) : b.newObject("Box"));
			prog.functions.push(b.finish("makeBox", Obj("Box"), Ordinary));

			b = new IrBuilder();
			var self = b.argument("this", Obj("Holder"));
			b.fieldSet(self, "box", b.call("makeBox", [], Obj("Box")));
			b.returnValue(b.constVoid());
			prog.functions.push(b.finish("Holder.new", Void, Ordinary));

			b = new IrBuilder();
			self = b.argument("this", Obj("Holder"));
			b.returnValue(b.fieldGet(self, "box", Obj("Box")));
			prog.functions.push(b.finish("Holder.getBox", Obj("Box"), Ordinary));

			b = new IrBuilder();
			var boxArg = b.argument("box", Obj("Box"));
			b.returnValue(b.fieldGet(boxArg, "value", I32));
			prog.functions.push(b.finish("readBox", I32, Ordinary));

			b = new IrBuilder();
			var h = b.newObject("Holder");
			b.call("Holder.new", [h], Void);
			var got = b.call("Holder.getBox", [h], Obj("Box"));
			b.returnValue(b.call("readBox", [got], I32));
			prog.functions.push(b.finish("main", I32, Ordinary));
			return prog;
		}
		var proven = program(false), provenAnalysis = IrNonNullFields.of(proven);
		expect(provenAnalysis.returnsNonNull("makeBox"), "makeBox returns fresh Box");
		expect(provenAnalysis.fieldsOf("Holder").exists("box"), "Holder.box set from makeBox() is proven non-null");
		expect(provenAnalysis.returnsNonNull("Holder.getBox"), "Holder.getBox returning non-null Holder.box is proven");
		expect(provenAnalysis.argumentsOf("readBox").indexOf(0) >= 0,
			"readBox argument from Holder.getBox() is proven non-null");
		expect(nullChecks(proven, "readBox") == 0, "readBox drops its NullCheck via return->field->return->arg chain");

		var nullable = program(true), nullableAnalysis = IrNonNullFields.of(nullable);
		expect(!nullableAnalysis.returnsNonNull("makeBox"), "nullable makeBox is not proven");
		expect(!nullableAnalysis.fieldsOf("Holder").exists("box"),
			"Holder.box set from nullable makeBox() is nullable");
		expect(!nullableAnalysis.returnsNonNull("Holder.getBox"),
			"Holder.getBox returning nullable field is not proven");
		expect(nullableAnalysis.argumentsOf("readBox").indexOf(0) < 0,
			"readBox argument from nullable chain is not proven");
		expect(nullChecks(nullable, "readBox") == 1, "readBox keeps its NullCheck when factory is nullable");
	}

	/** `CallClosure` drops its `NullCheck` when the closure is proven non-null, and keeps it otherwise. */
	static function checkClosureNullChecks():Void {
		var fnType:IrType = Function([], I32);
		var prog = new IrProgram("main");
		var b = new IrBuilder();
		b.returnValue(b.constInt(42));
		prog.functions.push(b.finish("target", I32, Ordinary));
		// freshClosure(): StaticClosure -> CallClosure -> 0 NullChecks.
		b = new IrBuilder();
		var fresh = b.staticClosure("target", fnType);
		b.returnValue(b.callClosure(fresh, [], I32));
		prog.functions.push(b.finish("freshClosure", I32, Ordinary));
		// nullableClosure(cb): unknown closure -> CallClosure -> 1 NullCheck, second CallClosure -> 0 extra NullChecks.
		b = new IrBuilder();
		var cb = b.argument("cb", fnType);
		var first = b.callClosure(cb, [], I32), second = b.callClosure(cb, [], I32);
		b.returnValue(b.add(first, second));
		prog.functions.push(b.finish("nullableClosure", I32, Ordinary));
		b = new IrBuilder();
		b.returnValue(b.add(b.call("freshClosure", [], I32), b.call("nullableClosure", [b.constNull(fnType)], I32)));
		prog.functions.push(b.finish("main", I32, Ordinary));

		expect(nullChecks(prog, "freshClosure") == 0, "fresh StaticClosure CallClosure needs no NullCheck");
		expect(nullChecks(prog, "nullableClosure") == 1,
			"nullable CallClosure needs one NullCheck and dominates the second call");
	}

	/**
	 * Extended non-null facts: `$reference:same` against null (including negated `== false`), `__string_equal` against a
	 * literal, `FLAG_NON_NULL_RETURN` runtime natives, and dataflow in `try`-bearing functions (preserving `Catch` soundness).
	 */
	static function checkExtendedNullFacts():Void {
		var prog = new IrProgram("main");
		prog.objects.push(BOX);
		prog.natives.push({
			name: "__string_equal",
			library: "haxeon_runtime",
			symbol: "__string_equal",
			arguments: [Bytes, Bytes],
			result: Bool
		});
		prog.natives.push({
			name: "__string_length",
			library: "haxeon_runtime",
			symbol: "__string_length",
			arguments: [Bytes],
			result: I32
		});
		prog.natives.push({
			name: "__string_concat",
			library: "haxeon_runtime",
			symbol: "__string_concat",
			arguments: [Bytes, Bytes],
			result: Bytes
		});
		// 1. Negated `$reference:same(x, null) == false` proves `x` non-null on true branch.
		var b = new IrBuilder();
		var x = b.argument("x", Obj("Box"));
		var sameNull = b.callSymbol(compiler.ir.names.IrReferenceIdentity.symbol(), [x, b.constNull(Obj("Box"))], Bool);
		var notNull = b.equal(sameNull, b.constBool(false));
		var yes = b.createBlock(), no = b.createBlock();
		b.branch(notNull, yes, no);
		b.select(yes);
		b.returnValue(b.fieldGet(x, "value", I32));
		b.select(no);
		b.returnValue(b.constInt(0));
		prog.functions.push(b.finish("refIdentityNegated", I32, Ordinary));

		// 2. `__string_equal(s, "ok")` proves `s` non-null on true branch.
		b = new IrBuilder();
		var s = b.argument("s", Bytes);
		var eqLit = b.call("__string_equal", [s, b.constString("ok")], Bool);
		yes = b.createBlock();
		no = b.createBlock();
		b.branch(eqLit, yes, no);
		b.select(yes);
		b.returnValue(b.call("__string_length", [s], I32));
		b.select(no);
		b.returnValue(b.constInt(0));
		prog.functions.push(b.finish("stringEqualLiteral", I32, Ordinary));

		// 3. `__string_concat` is `FLAG_NON_NULL_RETURN` -> calling `__string_length` on its result needs 0 NullChecks.
		b = new IrBuilder();
		var a = b.argument("a", Bytes), c = b.argument("b", Bytes);
		var joined = b.call("__string_concat", [a, c], Bytes);
		b.returnValue(b.call("__string_length", [joined], I32));
		prog.functions.push(b.finish("concatNonNull", I32, Ordinary));

		// 4. `try`-bearing function: non-Catch block after `x != null` drops NullCheck; Catch block keeps NullCheck on `x`.
		b = new IrBuilder();
		var tx = b.argument("x", Obj("Box"));
		var tryBody = b.createBlock(),
			nonNullBlock = b.createBlock(),
			tryEnd = b.createBlock(),
			handler = b.createBlock(),
			after = b.createBlock();
		b.beginTry(handler, after);
		b.jump(tryBody);
		b.select(tryBody);
		b.branch(b.equal(tx, b.constNull(Obj("Box"))), tryEnd, nonNullBlock);
		b.select(nonNullBlock);
		var v1 = b.fieldGet(tx, "value", I32);
		b.jump(tryEnd);
		b.select(tryEnd);
		b.endTry(handler);
		b.jump(after);
		b.select(handler);
		b.caught();
		// In `handler`, `tx` is NOT proven non-null (exception could have happened before any check), so this keeps 1 NullCheck.
		var v2 = b.fieldGet(tx, "value", I32);
		b.jump(after);
		b.select(after);
		b.returnValue(b.constInt(0));
		prog.functions.push(b.finish("tryFlow", I32, Ordinary));

		b = new IrBuilder();
		b.call("refIdentityNegated", [b.constNull(Obj("Box"))], I32);
		b.call("stringEqualLiteral", [b.constNull(Bytes)], I32);
		b.call("concatNonNull", [b.constString("a"), b.constString("b")], I32);
		b.call("tryFlow", [b.constNull(Obj("Box"))], I32);
		b.returnValue(b.constInt(0));
		prog.functions.push(b.finish("main", I32, Ordinary));

		expect(nullChecks(prog, "refIdentityNegated") == 0,
			"negated $reference:same against null proves non-null on true branch");
		expect(nullChecks(prog, "stringEqualLiteral") == 0,
			"__string_equal against ConstString proves non-null on true branch");
		expect(nullChecks(prog, "concatNonNull") == 0,
			"__string_concat (FLAG_NON_NULL_RETURN) needs no NullCheck on __string_length");
		expect(nullChecks(prog, "tryFlow") == 1,
			"try-bearing function drops NullCheck on non-Catch branch while keeping Catch handler NullCheck");
	}

	/**
	 * Non-null static fields (`GlobalGet`/`GlobalSet`): globals unconditionally initialized during boot (`__entry -> __init ->
	 * __init$part0`) with non-null values (including transitively from another non-null global) drop `NullCheck`s, while
	 * uninitialized or nullable-written globals keep their checks.
	 */
	static function checkNonNullGlobals():Void {
		var prog = new IrProgram("__entry");
		prog.objects.push(BOX);
		prog.staticFields.push({name: "Box.INSTANCE", type: Obj("Box")});
		prog.staticFields.push({name: "Box.COPY", type: Obj("Box")});
		prog.staticFields.push({name: "Box.MAYBE", type: Obj("Box")});
		prog.staticFields.push({name: "Box.UNSET", type: Obj("Box")});

		var b = new IrBuilder();
		b.globalSet("Box.INSTANCE", b.newObject("Box"));
		b.globalSet("Box.COPY", b.globalGet("Box.INSTANCE", Obj("Box")));
		b.globalSet("Box.MAYBE", b.newObject("Box"));
		b.returnValue(b.constVoid());
		prog.functions.push(b.finish("__init$part0", Void, Ordinary));

		b = new IrBuilder();
		b.call("__init$part0", [], Void);
		b.returnValue(b.constVoid());
		prog.functions.push(b.finish("__init", Void, Ordinary));

		b = new IrBuilder();
		var g1 = b.globalGet("Box.INSTANCE", Obj("Box")), g2 = b.globalGet("Box.COPY", Obj("Box"));
		b.returnValue(b.add(b.fieldGet(g1, "value", I32), b.fieldGet(g2, "value", I32)));
		prog.functions.push(b.finish("readProvenGlobals", I32, Ordinary));

		b = new IrBuilder();
		var g3 = b.globalGet("Box.MAYBE", Obj("Box")), g4 = b.globalGet("Box.UNSET", Obj("Box"));
		b.returnValue(b.add(b.fieldGet(g3, "value", I32), b.fieldGet(g4, "value", I32)));
		prog.functions.push(b.finish("readNullableGlobals", I32, Ordinary));

		b = new IrBuilder();
		b.globalSet("Box.MAYBE", b.constNull(Obj("Box")));
		b.call("readProvenGlobals", [], I32);
		b.call("readNullableGlobals", [], I32);
		b.returnValue(b.constVoid());
		prog.functions.push(b.finish("main", Void, Ordinary));

		b = new IrBuilder();
		b.call("__init", [], Void);
		b.call("main", [], Void);
		b.returnValue(b.constVoid());
		prog.functions.push(b.finish("__entry", Void, Ordinary));

		var analysis = IrNonNullFields.of(prog);
		expect(analysis.isNonNullGlobal("Box.INSTANCE"), "boot-initialized fresh static field is proven non-null");
		expect(analysis.isNonNullGlobal("Box.COPY"), "static field copied from non-null global is proven non-null");
		expect(!analysis.isNonNullGlobal("Box.MAYBE"), "static field overwritten with null is not proven");
		expect(!analysis.isNonNullGlobal("Box.UNSET"), "uninitialized static field is not proven");
		expect(nullChecks(prog, "readProvenGlobals") == 0, "proven non-null globals drop their NullChecks");
		expect(nullChecks(prog, "readNullableGlobals") == 2, "nullable and unset globals keep their NullChecks");
	}

	/**
	 * Multi-block constructors: fields set on every returning path before `this` escapes (including across `if`/`else`
	 * null-narrowing and self-reads of already-set fields) are proven non-null, while fields unset on one branch or set
	 * after `this` escapes remain nullable.
	 */
	static function checkMultiBlockConstructor():Void {
		var prog = new IrProgram("main");
		prog.objects.push(BOX);
		prog.objects.push({
			name: "MultiHolder",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [
				{name: "a", type: Obj("Box")},
				{name: "b", type: Obj("Box")},
				{name: "c", type: Obj("Box")},
				{name: "d", type: Obj("Box")}
			],
			methods: []
		});
		var b = new IrBuilder();
		b.argument("h", Obj("MultiHolder"));
		b.returnValue(b.constVoid());
		prog.functions.push(b.finish("escapeHolder", Void, Ordinary));

		b = new IrBuilder();
		var self = b.argument("this", Obj("MultiHolder")),
			arg = b.argument("arg", Obj("Box")),
			isNull = b.equal(arg, b.constNull(Obj("Box"))),
			onNull = b.createBlock(),
			onNonNull = b.createBlock(),
			join = b.createBlock();
		b.branch(isNull, onNull, onNonNull);
		b.select(onNull);
		b.fieldSet(self, "a", b.newObject("Box"));
		b.fieldSet(self, "c", b.newObject("Box"));
		b.jump(join);
		b.select(onNonNull);
		b.fieldSet(self, "a", arg);
		b.jump(join);
		b.select(join);
		// Reading already-initialized `this.a` does not let `this` escape.
		b.fieldGet(self, "a", Obj("Box"));
		b.fieldSet(self, "b", b.newObject("Box"));
		// Passing `this` to a call lets `this` escape, so `this.d` set afterward must NOT be proven non-null.
		b.call("escapeHolder", [self], Void);
		b.fieldSet(self, "d", b.newObject("Box"));
		b.returnValue(b.constVoid());
		prog.functions.push(b.finish("MultiHolder.new", Void, Ordinary));

		b = new IrBuilder();
		var h = b.newObject("MultiHolder");
		b.call("MultiHolder.new", [h, b.constNull(Obj("Box"))], Void);
		b.returnValue(b.constVoid());
		prog.functions.push(b.finish("main", Void, Ordinary));

		var fields = IrNonNullFields.of(prog).fieldsOf("MultiHolder");
		expect(fields.exists("a"), "field set on both branches (one flow-narrowed) is proven non-null");
		expect(fields.exists("b"), "field set after join and self-read of set field is proven non-null");
		expect(!fields.exists("c"), "field only set on one branch must remain nullable");
		expect(!fields.exists("d"), "field set after `this` escapes must remain nullable");
	}
}
