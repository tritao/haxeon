import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.backend.wasm.WasmModulePipeline;
import compiler.backend.wasm.lower.IrDynamicErasure;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrText;
import compiler.ir.IrVerifier;
import compiler.ir.passes.objects.IrErasedSlotRefinement;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/** A release Wasm build, of either reference model, types an erased generic slot as the one class that reaches it, and leaves every other one Dynamic. */
class WasmGcErasedSlotRefinementMain {
	/** A list of nodes, as an unspecialized generic class holds them: its `T` and every class of `T` are Dynamic. */
	static final LIST =
		'
class Node<T> {
	public var data:Null<T> = null;
	public var prev:Null<Node<T>> = null;
	public var next:Null<Node<T>> = null;
	public function new() {}
}
class List<T> {
	var head:Null<Node<T>> = null;
	var tail:Null<Node<T>> = null;
	public function new() {}
	public function add(data:T):Node<T> {
		var node = new Node<T>();
		node.data = data;
		append(node);
		return node;
	}
	function append(node:Node<T>):Void {
		var last = tail;
		if (head == null) head = node;
		else if (last != null) { node.prev = last; last.next = node; }
		tail = node;
		node.next = null;
	}
	function unlink(node:Node<T>):Void {
		var before = node.prev, after = node.next;
		if (head == node) head = after;
		if (tail == node) tail = before;
		if (before != null) before.next = after;
		if (after != null) after.prev = before;
	}
	public function moveToEnd(node:Node<T>):Void { unlink(node); node.prev = null; append(node); }
	public function first():Null<Node<T>> return head;
}
';

	static final MONOMORPHIC = LIST
		+ '
class Pair { public var v:Int; public function new(v:Int) this.v = v; }
function main():Int {
	var list = new List<Pair>(), a = list.add(new Pair(1));
	list.add(new Pair(2));
	list.add(new Pair(3));
	list.moveToEnd(a);
	var node = list.first(), sum = 0;
	while (node != null) {
		var data = node.data;
		if (data != null) sum = sum * 10 + data.v;
		node = node.next;
	}
	return sum;
}
';

	/** Two arguments share the classes of the list: what each holds is not one class, what links them is. */
	static final POLYMORPHIC = LIST
		+ '
class Apple { public var v:Int = 4; public function new() {} }
class Pear { public var v:Int = 7; public function new() {} }
function main():Int {
	var apples = new List<Apple>(), pears = new List<Pear>();
	apples.add(new Apple());
	pears.add(new Pear());
	var a = apples.first(), p = pears.first(), sum = 0;
	if (a != null && a.data != null) sum += a.data.v;
	if (p != null && p.data != null) sum = sum * 10 + p.data.v;
	return sum;
}
';

	/** Subclasses narrow to their base. */
	static final SUBCLASSES = LIST
		+ '
class Base { public function new() {} public function value():Int return 1; }
class Derived extends Base { public function new() super(); override public function value():Int return 2; }
function main():Int {
	var list = new List<Base>();
	list.add(new Base());
	list.add(new Derived());
	var node = list.first(), sum = 0;
	while (node != null) {
		var data = node.data;
		if (data != null) sum = sum * 10 + data.value();
		node = node.next;
	}
	return sum;
}
';

	/** A write through the erased view of the class can store anything, so the field stays Dynamic. */
	static final DYNAMIC_WRITE = LIST
		+ '
class Pair { public var v:Int = 5; public function new() {} }
function main():Int {
	var list = new List<Pair>(), node = list.add(new Pair());
	var any:Node<Dynamic> = cast node;
	any.data = "text";
	var held:Dynamic = any.data;
	return held == "text" ? 42 : 0;
}
';

	/** A method value of an erased owner is its typed adapter, which casts what a Dynamic caller has: only that class arrives. */
	static final CLOSURE =
		'
class Box { public function new() {} public var v:Int = 9; }
class Holder<T> {
	public var held:Null<T> = null;
	public function new() {}
	public function put(value:T):Void held = value;
}
function main():Int {
	var holder = new Holder<Box>(), put:Dynamic = holder.put;
	put(new Box());
	var held = holder.held;
	return held == null ? 0 : held.v;
}
';

	/** A method taken as a value is called by whoever holds it, with whatever they have: what it stores stays Dynamic. */
	static final ESCAPED =
		'
class Box { public function new() {} }
class Holder {
	public var held:Dynamic = null;
	public function new() {}
	public function put(value:Dynamic):Void held = value;
}
function main():Int {
	var holder = new Holder(), put:Dynamic->Void = holder.put;
	holder.put(new Box());
	put("text");
	return holder.held == "text" ? 11 : 0;
}
';

	/** Null alone leaves the class a field was narrowed to: its casts and the class id of that class go all the same. */
	static final NULL_WRITES = LIST
		+ '
class Pair { public var v:Int = 3; public function new() {} }
function main():Int {
	var list = new List<Pair>(), node = list.add(new Pair());
	node.data = null;
	node.next = null;
	return node.data == null && node.next == null ? 8 : 0;
}
';

	/** An interface reaches a method through its own dispatch: the parameter keeps what the interface declares. */
	static final INTERFACE =
		'
class Box { public function new() {} public var v:Int = 6; }
interface Sink<T> { function put(value:T):Void; }
class Holder<T> implements Sink<T> {
	public var held:Null<T> = null;
	public function new() {}
	public function put(value:T):Void held = value;
}
function main():Int {
	var holder = new Holder<Box>(), sink:Sink<Box> = holder;
	sink.put(new Box());
	var held = holder.held;
	return held == null ? 0 : held.v;
}
';

	/** A reflective write is an instruction of a generated setter by the time the pass reads the program. */
	static final REFLECTED_WRITE = 'import runtime.DynamicAccess;
'
		+ LIST
		+ '
class Pair { public var v:Int = 5; public function new() {} }
function main():Int {
	var list = new List<Pair>(), node = list.add(new Pair());
	var any:Dynamic = node;
	DynamicAccess.setField(any, "data", "text");
	var held:Dynamic = DynamicAccess.field(any, "data");
	return held == "text" ? 13 : 0;
}
';

	static function main():Void {
		var root = Environment.variable("TMPDIR");
		if (root == null || root == "")
			throw "TMPDIR is required";
		var path = root + "/wasm-gc-erased-slots.wasm";

		var mono = check("monomorphic", MONOMORPHIC, 231, path);
		expect(mono, "Node", "data", "Obj(Pair)");
		expect(mono, "Node", "prev", "Obj(Node)");
		expect(mono, "Node", "next", "Obj(Node)");
		expect(mono, "List", "head", "Obj(Node)");
		expect(mono, "List", "tail", "Obj(Node)");

		var poly = check("polymorphic", POLYMORPHIC, 47, path);
		expect(poly, "Node", "data", "Dyn");
		expect(poly, "Node", "next", "Obj(Node)");

		expect(check("subclasses", SUBCLASSES, 12, path), "Node", "data", "Obj(Base)");
		expect(check("dynamic write", DYNAMIC_WRITE, 42, path), "Node", "data", "Dyn");
		// Its narrowing is that of the lowered program, which `check` does not return: the answer is what it tests.
		check("reflected write", REFLECTED_WRITE, 13, path);
		expect(check("method reference", CLOSURE, 9, path), "Holder", "held", "Obj(Box)");
		expect(check("escaped method", ESCAPED, 11, path), "Holder", "held", "Dyn");

		var nulls = check("null writes", NULL_WRITES, 8, path);
		expect(nulls, "Node", "data", "Obj(Pair)");
		check("interface", INTERFACE, 6, path);

		var release:compiler.backend.Backend.BackendOptions = {
			target: WasmGc,
			debugNames: false,
			developmentMetadata: false
		},
			development:compiler.backend.Backend.BackendOptions = {target: WasmGc, debugNames: false};
		if (!WasmModulePipeline.narrowsErasedSlots(release, false)
			|| WasmModulePipeline.narrowsErasedSlots(release, true)
			|| WasmModulePipeline.narrowsErasedSlots(development, false))
			throw "Only a release build that takes no patch may narrow erased slots";
		HostFiles.deleteFile(path);
		println("PASS: Wasm narrows erased slots only where one class reaches them");
	}

	static function compile(source:String, target = "wasm-gc"):IrProgram {
		var compiler = new Compiler("stdlib");
		compiler.configure("erased-slots", "erased-slots", BackendTargets.defines(target));
		compiler.update("Main.hx", source);
		return compiler.compile("Main").ir;
	}

	/**
	 * Runs `source` for each reference model as a release module and as a development one, all of which must answer
	 * `expected`, and returns the verified program a release build narrows.
	 */
	static function check(label:String, source:String, expected:Int, path:String):IrProgram {
		for (name in ["wasm-gc", "wasm32"]) {
			var target = BackendTargets.parse(name) ?? throw "Unknown target $name";
			for (release in [true, false]) {
				var bytes = new WasmBackend().compile(compile(source, name), {
					target: target,
					debugNames: true,
					developmentMetadata: !release,
					// Verifies the narrowed program.
					checkReuse: true
				}).bytes;
				HostFiles.writeBytes(path, bytes);
				var js = 'const m=new WebAssembly.Module(require("fs").readFileSync(process.argv[1]));'
					+ 'const host={};for(const i of WebAssembly.Module.imports(m))(host[i.module]??={})[i.name]=()=>0;'
					+ 'const got=new WebAssembly.Instance(m,host).exports.main();'
					+ 'if(got!==Number(process.argv[2])){console.error("got "+got);process.exit(1)}';
				if (ProcessStatus.run("node", ["-e", js, path, '$expected']) != 0)
					throw '$label: the $name ${release ? "release" : "development"} module does not answer $expected';
			}
		}
		var narrowed = IrErasedSlotRefinement.run(IrDynamicErasure.run(compile(source)), []);
		IrVerifier.verify(narrowed);
		return narrowed;
	}

	static function expect(program:IrProgram, object:String, field:String, type:String):Void {
		for (declared in program.objects)
			if (declared.name == object)
				for (entry in declared.fields)
					if (entry.name == field) {
						var actual = IrText.printType(entry.type);
						if (actual != type)
							throw '$object.$field must be $type, not $actual';
						return;
					}
		throw 'No field $object.$field';
	}
}
