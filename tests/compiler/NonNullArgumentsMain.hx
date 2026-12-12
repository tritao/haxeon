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

	static function main():Void {
		var proven = [FRESH => true, FORWARDED => true, FLOW_BRANCH => true, FLOW_DEREF => true];
		for (shape in [
			FRESH, NULL, CLOSURE, EXPOSED, METHOD, DYNAMIC, FORWARDED, FORWARDED_NULL, RUNTIME_NAME, FLOW_BRANCH,
			FLOW_DEREF
		]) {
			var made = program(shape), name = readName(shape), expected = proven.exists(shape);
			var arguments = IrNonNullFields.of(made).argumentsOf(name), checked = shape == METHOD ? 1 : 0;
			expect(expected ? arguments.length == 1 && arguments[0] == checked : arguments.indexOf(checked) < 0,
				'shape $shape: ${expected ? "the argument every call passes non-null is proven" : "the argument is not proven"}, got $arguments');
			var checks = nullChecks(made, name);
			expect(checks == (expected ? 0 : 1),
				'shape $shape: HashLink lowering of $name keeps ${expected ? "no" : "its"} null check, got $checks');
		}
		checkFieldFromArgument();
		Sys.println("PASS: arguments every direct call passes non-null need no check; any other call keeps it");
	}

	/** The name of the function whose argument a program of `shape` reads. */
	static function readName(shape:Int):String
		return switch shape {
			case METHOD: "Box.read";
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
		var made = new IrProgram("main"), name = readName(shape);
		made.objects.push(shape == METHOD ? {
			name: BOX.name,
			isValue: BOX.isValue,
			base: BOX.base,
			interfaces: BOX.interfaces,
			fields: BOX.fields,
			methods: [{name: "read", functionName: IrSymbol.of("Box.read")}]
		} : BOX);
		var b = new IrBuilder();
		if (shape == METHOD)
			b.argument("this", Obj("Box"));
		var box = b.argument("box", Obj("Box"));
		b.returnValue(b.fieldGet(box, "value", I32));
		made.functions.push(b.finish(name, I32, Ordinary, null, false,
			shape == EXPOSED ? IrRetention.Expose : IrRetention.Reachable));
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
		b.call(callee, shape == METHOD ? [fresh, fresh] : [fresh], I32);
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
			b.returnValue(b.call(callee, shape == METHOD ? [fresh, given] : [given], I32));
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
}
