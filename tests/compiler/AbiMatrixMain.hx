using compiler.compilation.BackendArtifacts;
import compiler.Compiler;
import compiler.abi.AbiChangeSchema;
import compiler.abi.PatchPlanner;
import compiler.abi.PatchPlanner.AbiChange;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.abi.RuntimeAbi;
import compiler.abi.RuntimeAbi.RuntimeAbiDescriptor;
import compiler.abi.RuntimeAbiCodec;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;

typedef AbiFixture = {
	final name:String;
	final previous:Null<RuntimeAbiDescriptor>;
	final next:RuntimeAbiDescriptor;
	final expected:ExpectedDecision;

	/** Whether the running module takes added functions, as HashLink modules do. */
	final addsFunctions:Bool;
}

enum ExpectedDecision {
	Patch;
	Reload(reason:AbiChange);
}

typedef SourceFixture = {
	final name:String;
	final before:String;
	final after:String;
	final expected:SourceDecision;
}

enum SourceDecision {
	NoOp;
	BodyPatch;
	ReloadFor(reason:AbiChange);
	RejectWith(code:String);
}

class AbiMatrixMain {
	static function main():Void {
		var empty = abi();
		var fixtures:Array<AbiFixture> = [
			fixture("initial load", null, abi(["main" => "()->I32"]), Patch),
			fixture("unchanged ABI", empty, abi(), Patch),
			fixture("function added", empty, abi(["helper" => "()->I32"]), Reload(FunctionAdded("helper"))),
			fixture("function removed", abi(["helper" => "()->I32"]), empty, Reload(FunctionRemoved("helper"))),
			fixture("function signature changed", abi(["main" => "()->I32"]), abi(["main" => "(I32)->I32"]),
				Reload(FunctionSignatureChanged("main"))),
			fixture("object added", empty, abi(null, ["Editor" => "fields=value:I32"]), Reload(ObjectAdded("Editor"))),
			fixture("object removed", abi(null, ["Editor" => "fields=value:I32"]), empty,
				Reload(ObjectRemoved("Editor"))),
			fixture("instance field added", abi(null, ["Editor" => "fields=value:I32"]),
				abi(null, ["Editor" => "fields=value:I32,generation:I32"]),
				Reload(ObjectLayoutChanged("Editor"))),
			fixture("instance field reordered", abi(null, ["Editor" => "fields=left:I32,right:I32"]),
				abi(null, ["Editor" => "fields=right:I32,left:I32"]),
				Reload(ObjectLayoutChanged("Editor"))),
			fixture("method table changed", abi(null, ["Editor" => "methods=read:Editor.read"]),
				abi(null, ["Editor" => "methods=read:Editor.read,write:Editor.write"]),
				Reload(ObjectLayoutChanged("Editor"))),
			fixture("base class changed", abi(null, ["Editor" => "base=Node"]), abi(null, ["Editor" => "base=Widget"]),
				Reload(ObjectLayoutChanged("Editor"))),
			fixture("closure capture changed", abi(null, ["$lambda-env:main:1" => "fields=value:I32"]),
				abi(null, ["$lambda-env:main:1" => "fields=value:I32,offset:I32"]),
				Reload(ClosureLayoutChanged("$lambda-env:main:1"))),
			fixture("interface added", abi(null, null, ["Readable" => "methods=read()->I32"]),
				abi(null, null, [
					"Readable" => "methods=read()->I32",
					"Writable" => "methods=write()->Void"
				]), Reload(InterfaceAdded("Writable"))),
			fixture("interface added to a running module", abi(null, null, ["Readable" => "methods=read()->I32"]),
				abi(null, null, [
					"Readable" => "methods=read()->I32",
					"Writable" => "methods=write()->Void"
				]), Patch, true),
			fixture("interface changed", abi(null, null, ["Readable" => "methods=read()->I32"]),
				abi(null, null, ["Readable" => "methods=read()->I32;reset()->Void"]),
				Reload(InterfaceChanged("Readable"))),
			fixture("enum changed", abi(null, null, null, ["Result" => "Ok(I32);Error(Bytes)"]),
				abi(null, null, null, ["Result" => "Error(Bytes);Ok(I32)"]),
				Reload(EnumChanged("Result"))),
			fixture("static field type changed", abi(null, null, null, null, ["Editor.count" => "I32"]),
				abi(null, null, null, null, ["Editor.count" => "F64"]),
				Reload(GlobalLayoutChanged("Editor.count"))),
			fixture("lambda edited in place", abi(null, null, null, null, null, [
				"$lambda:main:main#0" => "a",
				"$lambda:main:main#1" => "b"
			]),
				abi(null, null, null, null, null, [
					"$lambda:main:main#0" => "a",
					"$lambda:main:main#1" => "c"
				]), Patch),
			fixture("lambdas shifted by an insertion and a deletion",
				abi(null, null, null, null, null, [
					"$lambda:main:main#0" => "a",
					"$lambda:main:main#1" => "b"
				]),
				abi(null, null, null, null, null, [
					"$lambda:main:main#0" => "c",
					"$lambda:main:main#1" => "a"
				]),
				Reload(GeneratedFunctionsRenumbered("$lambda:main:main"))),
			fixture("lambda edited into a copy of its neighbour",
				abi(null, null, null, null, null, [
					"$lambda:main:main#0" => "a",
					"$lambda:main:main#1" => "b"
				]),
				abi(null, null, null, null, null, [
					"$lambda:main:main#0" => "a",
					"$lambda:main:main#1" => "a"
				]),
				Reload(GeneratedFunctionsRenumbered("$lambda:main:main"))),
			fixture("function adapters shifted by an insertion and a deletion",
				abi(null, null, null, null, null, [
					"$function-adapter:Ui.register:0" => "a",
					"$function-adapter:Ui.register:1" => "b"
				]), abi(null, null, null, null, null,
				[
					"$function-adapter:Ui.register:0" => "c",
					"$function-adapter:Ui.register:1" => "a"
				]),
				Reload(GeneratedFunctionsRenumbered("$function-adapter:Ui.register"))),
			fixture("lambdas appended after the kept ones",
				abi(null, null, null, null, null, ["$lambda:main:main#0" => "a"]),
				abi(null, null, null, null, null, [
					"$lambda:main:main#0" => "a",
					"$lambda:main:main#1" => "b"
				]), Patch),
			fixture("lambda fingerprints unknown before the edit", {
				functions: [],
				objects: [],
				interfaces: [],
				enums: [],
				globals: [],
				uninitialized: [],
				positional: null
			},
				abi(null, null, null, null, null,
				["$lambda:main:main#0" => "a"]),
				Reload(GeneratedFunctionsRenumbered("$lambda:main:main"))),
			fixture("function added to a module that takes added functions",
				empty, abi(["helper" => "()->I32"]), Patch, true),
			fixture("function signature changed in a module that takes added functions",
				abi(["main" => "()->I32"]), abi(["main" => "(I32)->I32"]),
				Patch, true),
			fixture("constructor signature changed in a module that takes added functions",
				abi(["Editor.new" => "(Editor)->Void"]),
				abi(["Editor.new" => "(Editor,I32)->Void"]), Patch, true),
			fixture("method signature changed in a module that takes added functions",
				abi(["Editor.read" => "(Editor)->I32"],
				["Editor" => "kind=object;methods=read:Editor.read"]),
				abi(["Editor.read" => "(Editor,I32)->I32"],
				["Editor" => "kind=object;methods=read:Editor.read"]),
				Reload(FunctionSignatureChanged("Editor.read")), true),
			fixture("signature of a specialized class's method changed in a module that takes added functions",
				abi(["$generic:$owner:Pair[value]<I32,Bytes>.read" => "()->I32"],
				["Pair" => "kind=object;methods=size:Pair.size,read:$generic:$owner:Pair[value]<I32,Bytes>.read"]),
				abi(["$generic:$owner:Pair[value]<I32,Bytes>.read" => "(I32)->I32"],
				["Pair" => "kind=object;methods=size:Pair.size,read:$generic:$owner:Pair[value]<I32,Bytes>.read"]),
				Reload(FunctionSignatureChanged("$generic:$owner:Pair[value]<I32,Bytes>.read")), true),
			fixture("signature changed of a function whose name begins a method's in a module that takes added functions",
				abi(["Editor.read" => "()->I32"], ["Editor" => "kind=object;methods=all:Editor.readAll"]),
				abi(["Editor.read" => "(I32)->I32"], ["Editor" => "kind=object;methods=all:Editor.readAll"]), Patch,
				true),
			fixture("function removed from a module that takes added functions",
				abi(["helper" => "()->I32"]), empty, Patch, true),
			fixture("constructor removed from a module that takes added functions",
				abi(["Editor.new" => "(Editor)->Void"]), empty,
				Reload(FunctionRemoved("Editor.new")), true),
			fixture("lambda appended in a module that takes added functions",
				abi(["$lambda:main:main#0" => "()->I32"], null, null, null,
				null, ["$lambda:main:main#0" => "a"]),
				abi([
					"$lambda:main:main#0" => "()->I32",
					"$lambda:main:main#1" => "()->I32"
				], null, null, null, null,
				[
					"$lambda:main:main#0" => "a",
					"$lambda:main:main#1" => "b"
				]),
				Patch, true),
			fixture("lambda inserted before another in a module that takes added functions",
				abi(["$lambda:main:main#0" => "()->I32"], null,
				null, null, null, ["$lambda:main:main#0" => "a"]),
				abi([
					"$lambda:main:main#0" => "()->I32",
					"$lambda:main:main#1" => "()->I32"
				], null, null, null, null,
				[
					"$lambda:main:main#0" => "b",
					"$lambda:main:main#1" => "a"
				]),
				Reload(GeneratedFunctionsRenumbered("$lambda:main:main")),
				true),
			// Such a module takes field and method changes of an object that keeps its kind, base and interfaces; the assembler
			// checks them against the running layout (HlModuleAssembler.planObjects).
			fixture("instance field added in a module that takes added functions",
				abi(null, ["Editor" => "kind=object;base=null;fields=value:I32"]),
				abi(null, ["Editor" => "kind=object;base=null;fields=value:I32,generation:I32"]), Patch, true),
			fixture("instance field reordered in a module that takes added functions",
				abi(null, ["Editor" => "kind=object;base=null;fields=left:I32,right:I32"]),
				abi(null, ["Editor" => "kind=object;base=null;fields=right:I32,left:I32"]), Patch, true),
			fixture("method added in a module that takes added functions",
				abi(null, ["Editor" => "kind=object;methods=read:Editor.read"]),
				abi(null, ["Editor" => "kind=object;methods=read:Editor.read,write:Editor.write"]), Patch, true),
			fixture("base class changed in a module that takes added functions",
				abi(null, ["Editor" => "kind=object;base=Node;fields=value:I32"]),
				abi(null, ["Editor" => "kind=object;base=Widget;fields=value:I32"]),
				Reload(ObjectLayoutChanged("Editor")),
				true),
			fixture("interfaces changed in a module that takes added functions",
				abi(null, ["Editor" => "kind=object;interfaces=;fields=value:I32"]),
				abi(null, ["Editor" => "kind=object;interfaces=Readable;fields=value:I32"]),
				Reload(ObjectLayoutChanged("Editor")), true),
			fixture("value object field added in a module that takes added functions",
				abi(null, ["Point" => "kind=value;base=null;fields=x:F64"]),
				abi(null, ["Point" => "kind=value;base=null;fields=x:F64,y:F64"]), Reload(ObjectLayoutChanged("Point")),
				true),
			fixture("closure capture changed in a module that takes added functions",
				abi(null, ["$lambda-env:main:1" => "fields=value:I32"]),
				abi(null, ["$lambda-env:main:1" => "fields=value:I32,more:I32"]),
				Reload(ClosureLayoutChanged("$lambda-env:main:1")), true)
		];
		for (fixture in fixtures)
			assertDecision(fixture);
		// Without the running layout (a compiler resumed from identity state) a field addition still reloads.
		switch PatchPlanner.plan(abi(null, ["Editor" => "kind=object;base=null;fields=value:I32"]),
			abi(null, ["Editor" => "kind=object;base=null;fields=value:I32,generation:I32"]), true, false) {
			case ReloadDomain([ObjectLayoutChanged("Editor")]):
			case other:
				throw 'field added without the running layout: expected a reload, got $other';
		}
		assertReasonSchema(fixtures);
		assertRequiresFreshLayout();
		println('PASS: ${fixtures.length} ABI compatibility policy fixtures');
		assertAlignment();
		var sourceFixtures:Array<SourceFixture> = [
			sourceFixture("no-op", "function main():Int { return 40; }",
				"function main():Int { return 40; }", NoOp),
			sourceFixture("body edit", "function main():Int { return 40; }", "function main():Int { return 42; }",
				BodyPatch),
			// HashLink modules take added functions, so an addition patches.
			sourceFixture("function addition", "function main():Int { return 40; }",
				"function helper():Int { return 2; } function main():Int { return 40; }",
				BodyPatch),
			// A removed function keeps its slot and body in a HashLink module, so the removal patches.
			sourceFixture("function removal", "function helper():Int { return 2; } function main():Int { return 40; }",
				"function main():Int { return 40; }",
				BodyPatch),
			sourceFixture("function removal with its caller",
				"function helper():Int { return 2; } function main():Int { return helper(); }",
				"function main():Int { return 2; }", BodyPatch),
			// A function whose signature changed takes a new slot; the old one keeps its code for closures made before the edit.
			sourceFixture("function signature",
				"function helper(value:Int):Int { return value; } function main():Int { return 40; }",
				"function helper(value:Float):Int { return 2; } function main():Int { return 40; }", BodyPatch),
			sourceFixture("constructor signature",
				"class Editor { public var value:Int; public function new(value:Int):Void { this.value = value; } } function main():Int { return new Editor(40).value; }",
				"class Editor { public var value:Int; public function new(value:Int, more:Int):Void { this.value = value + more; } } function main():Int { return new Editor(40, 2).value; }",
				BodyPatch),
			// A prototype entry names the method's slot, so a method cannot move to a new one.
			sourceFixture("method signature",
				"class Editor { public function new():Void {} public function read():Int { return 40; } } function main():Int { return new Editor().read(); }",
				"class Editor { public function new():Void {} public function read(more:Int):Int { return 40 + more; } } function main():Int { return new Editor().read(2); }",
				ReloadFor(FunctionSignatureChanged("Editor.read"))),
			sourceFixture("instance field addition",
				"class Editor { public var value:Int; public function new():Void { this.value = 40; } } function main():Int { return new Editor().value; }",
				"class Editor { public var value:Int; public var generation:Int; public function new():Void { this.value = 40; this.generation = 1; } } function main():Int { return new Editor().value; }",
				BodyPatch),
			sourceFixture("instance field removal",
				"class Editor { public var value:Int; public var generation:Int; public function new():Void { this.value = 40; this.generation = 1; } } function main():Int { return new Editor().value; }",
				"class Editor { public var value:Int; public function new():Void { this.value = 40; } } function main():Int { return new Editor().value; }",
				BodyPatch),
			sourceFixture("instance field type",
				"class Editor { public var value:Int; public function new():Void { this.value = 40; } } function main():Int { return new Editor().value; }",
				"class Editor { public var value:Float; public function new():Void { this.value = 40.0; } } function main():Int { new Editor(); return 40; }",
				ReloadFor(ObjectFieldTypeChanged("Editor.value"))),
			sourceFixture("instance field order",
				"class Pair { public var left:Int; public var right:Int; public function new():Void { this.left = 1; this.right = 2; } } function main():Int { return 40; }",
				"class Pair { public var right:Int; public var left:Int; public function new():Void { this.left = 1; this.right = 2; } } function main():Int { return 40; }",
				NoOp),
			sourceFixture("method addition",
				"class Editor { public function new():Void {} public function read():Int { return 40; } } function main():Int { return new Editor().read(); }",
				"class Editor { public function new():Void {} public function read():Int { return 40; } public function reset():Void {} } function main():Int { return new Editor().read(); }",
				BodyPatch),
			sourceFixture("override addition",
				"class Base { public function new():Void {} public function read():Int { return 40; } } class Editor extends Base { public function new():Void { super(); } } function main():Int { return new Editor().read(); }",
				"class Base { public function new():Void {} public function read():Int { return 40; } } class Editor extends Base { public function new():Void { super(); } override public function read():Int { return 42; } } function main():Int { return new Editor().read(); }",
				ReloadFor(ObjectMethodDispatchChanged("Editor.read"))),
			sourceFixture("base class change",
				"class Node {} class Widget {} class Editor extends Node {} function main():Int { return 40; }",
				"class Node {} class Widget {} class Editor extends Widget {} function main():Int { return 40; }",
				ReloadFor(ObjectLayoutChanged("Editor"))),
			sourceFixture("erased generic base argument change",
				"class Base<T> {} class Editor extends Base<Int> {} function main():Int { return 40; }",
				"class Base<T> {} class Editor extends Base<String> {} function main():Int { return 40; }", BodyPatch),
			sourceFixture("generic abstract representation change",
				"abstract Value<T>(T) from T to T {} function read(value:Value<Int>):Int return 40; function main():Int return read(1);",
				"abstract Value<T>(T) from T to T {} function read(value:Value<String>):Int return 40; function main():Int return read(\"one\");",
				BodyPatch),
			sourceFixture("alias-equivalent generic abstract argument",
				"typedef Score = Int; abstract Value<T>(T) from T to T {} function read(value:Value<Int>):Int return 40; function main():Int return read(1);",
				"typedef Score = Int; abstract Value<T>(T) from T to T {} function read(value:Value<Score>):Int return 40; function main():Int return read(1);",
				BodyPatch),
			sourceFixture("generic abstract constructor body",
				"abstract Value<T>(T) { public function new(value:T) { this = value; } } function main():Int { new Value<Int>(40); return 40; }",
				"abstract Value<T>(T) { public function new(value:T) { var changed = value; this = changed; } } function main():Int { new Value<Int>(40); return 40; }",
				BodyPatch),
			sourceFixture("abstract conversion removal",
				"abstract Value(Int) from Int to Int {} function read(value:Value):Int return value; function main():Int return read(40);",
				"abstract Value(Int) from Int {} function read(value:Value):Int return value; function main():Int return read(40);",
				RejectWith("E1003")),
			sourceFixture("generic constraint addition",
				"function consume<T>(value:T):Int return 40; function main():Int return consume(1);",
				"interface Readable { function read():Int; } function consume<T:Readable>(value:T):Int return 40; function main():Int return consume(1);",
				RejectWith("E1003")),
			sourceFixture("generic base declaration change",
				"class Base<T> {} class Other<T> {} class Editor extends Base<Int> {} function main():Int { return 40; }",
				"class Base<T> {} class Other<T> {} class Editor extends Other<Int> {} function main():Int { return 40; }",
				ReloadFor(ObjectLayoutChanged("Editor"))),
			sourceFixture("interface method addition",
				"interface Plugin { function read():Int; } class Editor implements Plugin { public function new():Void {} public function read():Int { return 40; } } function main():Int { return new Editor().read(); }",
				"interface Plugin { function read():Int; function reset():Void; } class Editor implements Plugin { public function new():Void {} public function read():Int { return 40; } public function reset():Void {} } function main():Int { return new Editor().read(); }",
				ReloadFor(InterfaceChanged("Plugin"))),
			// A lambda is named after its captures, so new captures make a new function with a new environment type, which a patch
			// appends to the module's type table.
			sourceFixture("closure capture change",
				"function main():Int { var offset = 2; var more = 3; var f = (value:Int) -> { return value + offset; }; return f(38); }",
				"function main():Int { var offset = 2; var more = 3; var f = (value:Int) -> { return value + more; }; return f(39); }",
				BodyPatch),
			sourceFixture("class added",
				"class Panel { public function new() {} public function size():Int return 2; } function main():Int { return new Panel().size(); }",
				"class Panel { public function new() {} public function size():Int return new Counter(2).next(); } class Counter { var value:Int; public function new(value:Int) this.value = value; public function next():Int return ++value; } function main():Int { return new Panel().size(); }",
				BodyPatch),
			sourceFixture("capturing lambda body edit",
				"function main():Int { var offset = 2; var f = (value:Int) -> { return value + offset; }; return f(38); }",
				"function main():Int { var offset = 2; var f = (value:Int) -> { return value * offset; }; return f(20); }",
				BodyPatch),
			// Lambdas are named by where they are written, so one added beside others leaves their names alone.
			sourceFixture("lambda added beside existing ones",
				"function apply(f:Int->Int, value:Int):Int return f(value); function main():Int { var a = (x:Int) -> x + 1; var b = (x:Int) -> x * 2; return apply(a, 1) + apply((x:Int) -> x - 1, 3) + b(2); }",
				"function apply(f:Int->Int, value:Int):Int return f(value); function main():Int { var a = (x:Int) -> x + 1; var c = (x:Int) -> x - 7; var b = (x:Int) -> x * 2; return apply(a, 1) + apply(c, 9) + apply((x:Int) -> x - 1, 3) + b(2); }",
				BodyPatch),
			sourceFixture("constructor removal",
				"class Editor { public function new():Void {} } function main():Int { var editor = new Editor(); return 40; }",
				"class Editor {} function main():Int { return 40; }", ReloadFor(FunctionRemoved("Editor.new"))),
			// A constructor the build no longer reaches keeps its slot and code: the class stays in a live layout.
			sourceFixture("constructor leaving the reach set",
				"class Editor { public function new():Void {} } function main():Int { var editor = new Editor(); return 40; }",
				"class Editor { public function new():Void {} } function main():Int { return 40; }", BodyPatch),
			sourceFixture("function declaration order",
				"function first():Int { return 1; } function second():Int { return 2; } function main():Int { return 37 + first() + second(); }",
				"function second():Int { return 2; } function first():Int { return 1; } function main():Int { return 37 + first() + second(); }",
				BodyPatch),
			sourceFixture("function debug line relocation",
				"function helper():Int { return 1; } function main():Int { return 40; }",
				"function helper():Int { return 1; }\nfunction main():Int { return 40; }", BodyPatch),
			sourceFixture("enum case addition", "enum Reply { Ok; } function main():Int { return 40; }",
				"enum Reply { Ok; Error; } function main():Int { return 40; }", ReloadFor(EnumChanged("Reply"))),
			sourceFixture("static field type",
				"class State { public static var value:Int = 0; } function main():Int { return 40; }",
				"class State { public static var value:Float = 0.0; } function main():Int { return 40; }",
				ReloadFor(GlobalLayoutChanged("State.value"))),
			// The running module never ran the initializer of a static nothing read, so the first read reloads it.
			sourceFixture("static first read",
				"class State { public static var value = 2; } function main():Int { return 40; }",
				"class State { public static var value = 2; } function main():Int { return 40 + State.value; }",
				ReloadFor(GlobalInitialized("State.value"))),
			sourceFixture("static array first read",
				"class State { public static final values:Array<Int> = []; } function main():Int { return 40; }",
				"class State { public static final values:Array<Int> = []; } function main():Int { return 40 + State.values.length; }",
				ReloadFor(GlobalInitialized("State.values"))),
			sourceFixture("static no longer read",
				"class State { public static var value = 2; } function main():Int { return 40 + State.value; }",
				"class State { public static var value = 2; } function main():Int { return 40; }", BodyPatch),
			sourceFixture("value class field addition",
				"@:value class Pair { public final a:Int; public function new(a:Int) { this.a = a; } } function main():Int { return new Pair(40).a; }",
				"@:value class Pair { public final a:Int; public final b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } } function main():Int { return new Pair(40, 2).a; }",
				ReloadFor(ObjectLayoutChanged("Pair"))),
			sourceFixture("value class field type change",
				"@:value class Pair { public final a:Int; public function new(a:Int) { this.a = a; } } function main():Int { return new Pair(40).a; }",
				"@:value class Pair { public final a:Float; public function new(a:Float) { this.a = a; } } function main():Int { new Pair(40.0); return 40; }",
				ReloadFor(ObjectLayoutChanged("Pair"))),
			sourceFixture("value class field removal",
				"@:value class Pair { public final a:Int; public final b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } } function main():Int { return new Pair(40, 2).a; }",
				"@:value class Pair { public final a:Int; public function new(a:Int) { this.a = a; } } function main():Int { return new Pair(40).a; }",
				ReloadFor(ObjectLayoutChanged("Pair"))),
			sourceFixture("enum case removal",
				"enum Reply { Ok; Error; } function main():Int { return 40; }",
				"enum Reply { Ok; } function main():Int { return 40; }",
				ReloadFor(EnumChanged("Reply"))),
			sourceFixture("enum payload type change",
				"enum Reply { Ok(code:Int); } function main():Int { var r = Ok(40); return 40; }",
				"enum Reply { Ok(code:Float); } function main():Int { var r = Ok(40.0); return 40; }",
				ReloadFor(EnumChanged("Reply"))),
			sourceFixture("enum case reorder",
				"enum Reply { Ok; Error; } function main():Int { return 40; }",
				"enum Reply { Error; Ok; } function main():Int { return 40; }",
				ReloadFor(EnumChanged("Reply"))),
			sourceFixture("interface added with new implementer",
				"interface Readable { function read():Int; } class Reader implements Readable { public function new() {} public function read():Int return 40; } function main():Int { var r:Readable = new Reader(); return r.read(); }",
				"interface Readable { function read():Int; } class Reader implements Readable { public function new() {} public function read():Int return 40; } interface Plugin { function extra():Int; } class Tool implements Plugin { public function new() {} public function extra():Int return 2; } function main():Int { var r:Readable = new Reader(); var p:Plugin = new Tool(); return r.read() + p.extra(); }",
				BodyPatch),
			sourceFixture("existing class adds interface",
				"interface Plugin { function read():Int; } class Editor { public function new() {} public function read():Int return 40; } function main():Int { return new Editor().read(); }",
				"interface Plugin { function read():Int; } class Editor implements Plugin { public function new() {} public function read():Int return 40; } function main():Int { var p:Plugin = new Editor(); return p.read(); }",
				ReloadFor(ObjectLayoutChanged("Editor"))),
			sourceFixture("existing class removes interface",
				"interface Plugin { function read():Int; } class Editor implements Plugin { public function new() {} public function read():Int return 40; } function main():Int { var p:Plugin = new Editor(); return p.read(); }",
				"interface Plugin { function read():Int; } class Editor { public function new() {} public function read():Int return 40; } function main():Int { return new Editor().read(); }",
				ReloadFor(ObjectLayoutChanged("Editor"))),
			sourceFixture("interface method signature change",
				"interface Plugin { function read():Int; } class Editor implements Plugin { public function new() {} public function read():Int return 40; } function main():Int { var p:Plugin = new Editor(); return p.read(); }",
				"interface Plugin { function read():Float; } class Editor implements Plugin { public function new() {} public function read():Float return 40.0; } function main():Int { var p:Plugin = new Editor(); p.read(); return 40; }",
				ReloadFor(InterfaceChanged("Plugin"))),
			sourceFixture("override removal",
				"class Base { public function new():Void {} public function read():Int { return 40; } } class Editor extends Base { public function new():Void { super(); } override public function read():Int { return 42; } } function main():Int { return new Editor().read(); }",
				"class Base { public function new():Void {} public function read():Int { return 40; } } class Editor extends Base { public function new():Void { super(); } } function main():Int { return new Editor().read(); }",
				ReloadFor(ObjectMethodDispatchChanged("Editor.read"))),
			sourceFixture("toString method addition",
				"class Editor { public function new():Void {} public function read():Int { return 40; } } function main():Int { return new Editor().read(); }",
				"class Editor { public function new():Void {} public function read():Int { return 40; } public function toString():String { return \"ed\"; } } function main():Int { return new Editor().read(); }",
				ReloadFor(ObjectMethodDispatchChanged("Editor.__string"))),
			sourceFixture("static method signature change",
				"class MathUtil { public static function calc(x:Int):Int return x + 1; } function main():Int { return MathUtil.calc(39); }",
				"class MathUtil { public static function calc(x:Int, y:Int):Int return x + y; } function main():Int { return MathUtil.calc(39, 3); }",
				BodyPatch),
			sourceFixture("base class field addition inherited by subclass",
				"class Base { public var value:Int = 1; public function new() {} } class Child extends Base { public function new() super(); } function main():Int { return new Child().value; }",
				"class Base { public var value:Int = 1; public var extra:Int = 2; public function new() {} } class Child extends Base { public function new() super(); } function main():Int { return new Child().extra; }",
				BodyPatch),
			sourceFixture("base class field type change inherited by subclass",
				"class Base { public var value:Int = 1; public function new() {} } class Child extends Base { public function new() super(); } function main():Int { return new Child().value; }",
				"class Base { public var value:Float = 1.0; public function new() {} } class Child extends Base { public function new() super(); } function main():Int { new Child(); return 1; }",
				ReloadFor(ObjectFieldTypeChanged("Base.value"))),
			sourceFixture("class removal",
				"class OldPanel { public function new() {} public function size():Int return 40; } function main():Int { return new OldPanel().size(); }",
				"function main():Int { return 40; }",
				ReloadFor(ObjectRemoved("OldPanel"))),
			sourceFixture("abstract underlying type change on static field",
				"abstract Id(Int) from Int to Int {} class State { public static var id:Id = 1; } function main():Int { return State.id; }",
				"abstract Id(Float) from Float to Float {} class State { public static var id:Id = 1.5; } function main():Int { var x:Float = State.id; return x > 0 ? 1 : 0; }",
				ReloadFor(GlobalLayoutChanged("State.id"))),
			sourceFixture("invalid return", "function main():Int { return 40; }",
				"function main():Int { return \"bad\"; }", RejectWith("E1003"))
		];
		for (fixture in sourceFixtures)
			assertSourceDecision(fixture);
		println('PASS: ${sourceFixtures.length} source ABI decision fixtures');
		assertCleanEquivalence();
	}

	static function assertReasonSchema(fixtures:Array<AbiFixture>):Void {
		// Reasons only the assembler gives, which no planner fixture produces.
		for (reason in [
			ObjectFieldTypeChanged("Editor.value"),
			ObjectFieldReserveExhausted("Editor"),
			ObjectMethodDispatchChanged("Editor.read")
		])
			if (!runtime.EnumOf.enumEq(reason,
				AbiChangeSchema.decode(AbiChangeSchema.VERSION, AbiChangeSchema.encode(reason))))
				throw '$reason did not round trip';
		for (fixture in fixtures)
			switch fixture.expected {
				case Patch:
				case Reload(reason):
					if (!runtime.EnumOf.enumEq(reason,
						AbiChangeSchema.decode(AbiChangeSchema.VERSION, AbiChangeSchema.encode(reason))))
						throw '${fixture.name}: structured ABI reason did not round trip';
			}
		try {
			AbiChangeSchema.decode(99, {code: "object_added", entityKind: "object", entityId: "Editor"});
			throw "ABI reason schema accepted an unknown version";
		} catch (error:InternalError) {
			if (!error.message.contains("Unsupported ABI change schema"))
				throw error;
		}
		try {
			AbiChangeSchema.decode(AbiChangeSchema.VERSION, {
				code: "future_change",
				entityKind: "object",
				entityId: "Editor"
			});
			throw "ABI reason schema accepted an unknown code";
		} catch (error:InternalError) {
			if (!error.message.contains("Unknown ABI change code"))
				throw error;
		}
	}

	static function assertRequiresFreshLayout():Void {
		var cases:Array<{name:String, decision:PatchDecision, expected:Bool}> = [
			{name: "patch", decision: Patch, expected: false},
			{name: "reject", decision: Reject(["E1003"]), expected: false},
			{name: "function added", decision: ReloadDomain([FunctionAdded("f")]), expected: false},
			{
				name: "function signature changed",
				decision: ReloadDomain([FunctionSignatureChanged("f")]),
				expected: false
			},
			{
				name: "generated functions renumbered",
				decision: ReloadDomain([GeneratedFunctionsRenumbered("g")]),
				expected: false
			},
			{name: "regular function removed", decision: ReloadDomain([FunctionRemoved("helper")]), expected: false},
			{name: "constructor removed", decision: ReloadDomain([FunctionRemoved("Editor.new")]), expected: true},
			{name: "object layout changed", decision: ReloadDomain([ObjectLayoutChanged("Editor")]), expected: true},
			{
				name: "object field type changed",
				decision: ReloadDomain([ObjectFieldTypeChanged("Editor.value")]),
				expected: true
			},
			{
				name: "object field reserve exhausted",
				decision: ReloadDomain([ObjectFieldReserveExhausted("Editor")]),
				expected: true
			},
			{
				name: "object method dispatch changed",
				decision: ReloadDomain([ObjectMethodDispatchChanged("Editor.read")]),
				expected: true
			},
			{
				name: "closure layout changed",
				decision: ReloadDomain([ClosureLayoutChanged("$lambda-env:main:1")]),
				expected: true
			},
			{name: "interface changed", decision: ReloadDomain([InterfaceChanged("Plugin")]), expected: true},
			{name: "enum changed", decision: ReloadDomain([EnumChanged("Reply")]), expected: true},
			{
				name: "global layout changed",
				decision: ReloadDomain([GlobalLayoutChanged("State.value")]),
				expected: true
			},
			{name: "global initialized", decision: ReloadDomain([GlobalInitialized("State.value")]), expected: true},
			{
				name: "mixed soft reasons only",
				decision: ReloadDomain([FunctionAdded("f"), FunctionSignatureChanged("g")]),
				expected: false
			},
			{
				name: "mixed soft and layout reason",
				decision: ReloadDomain([FunctionAdded("f"), EnumChanged("Reply")]),
				expected: true
			}
		];
		for (entry in cases) {
			var actual = PatchPlanner.requiresFreshLayout(entry.decision);
			if (actual != entry.expected)
				throw 'requiresFreshLayout(${entry.name}): expected ${entry.expected}, got $actual';
		}
		println('PASS: ${cases.length} requiresFreshLayout fixtures');
	}

	static function fixture(name:String, previous:Null<RuntimeAbiDescriptor>, next:RuntimeAbiDescriptor,
			expected:ExpectedDecision,
			addsFunctions:Bool = false):AbiFixture
		return {
			name: name,
			previous: previous,
			next: next,
			expected: expected,
			addsFunctions: addsFunctions
		};

	static function abi(?functions:Map<String, String>, ?objects:Map<String, String>, ?interfaces:Map<String, String>,
			?enums:Map<String, String>,
			?globals:Map<String, String>, ?positional:Map<String, String>,
			?uninitialized:Map<String, String>):RuntimeAbiDescriptor
		return {
			functions: functions == null ? [] : functions,
			objects: objects == null ? [] : objects,
			interfaces: interfaces == null ? [] : interfaces,
			enums: enums == null ? [] : enums,
			globals: globals == null ? [] : globals,
			uninitialized: uninitialized == null ? [] : uninitialized,
			positional: positional == null ? [] : positional
		};

	static function assertDecision(fixture:AbiFixture):Void {
		var actual = PatchPlanner.plan(fixture.previous, fixture.next, fixture.addsFunctions, fixture.addsFunctions);
		switch [fixture.expected, actual] {
			case [Patch, Patch]:
			case [Reload(expected),
				ReloadDomain(reasons)] if (reasons.length == 1 && runtime.EnumOf.enumEq(expected, reasons[0])):
			case [_, _]:
				throw '${fixture.name}: expected ${fixture.expected}, got $actual';
		}
	}

	static function sourceFixture(name:String, before:String, after:String, expected:SourceDecision):SourceFixture
		return {
			name: name,
			before: before,
			after: after,
			expected: expected
		};

	static function assertSourceDecision(fixture:SourceFixture):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx", fixture.before);
		compiler.compile("Main");
		var baseline = compiler.exportIdentityState();
		compiler.update("Main.hx", fixture.after);
		try {
			var result = compiler.compile("Main");
			switch fixture.expected {
				case NoOp if (!result.requiresReload && result.changedFunctions.length == 0
					&& result.artifact.hashLink().patchBytes == null):
				case BodyPatch if (!result.requiresReload && result.changedFunctions.length > 0
					&& result.artifact.hashLink().patchBytes != null):
				case ReloadFor(reason) if (result.requiresReload
					&& result.artifact.hashLink().patchBytes == null
					&& containsReason(result.reloadReasons, reason)):
				case _:
					throw '${fixture.name}: unexpected compiler artifact decision (${result.reloadReasons})';
			}
		} catch (error:CompileError) {
			switch fixture.expected {
				case RejectWith(code) if (error.diagnostic.code == code):
					if (compiler.exportIdentityState().compare(baseline) != 0)
						throw '${fixture.name}: rejected edit changed committed state';
				case _:
					throw error;
			}
		}
	}

	/** `LambdaAlignment` renames the running lambdas to the names their functions have after the edit, or refuses the group. */
	static function assertAlignment():Void {
		var group = "$lambda:main:main#push(0)";
		function prints(values:Array<String>):Map<String, String>
			return [for (index in 0...values.length) group + "#" + index => values[index]];
		function renames(before:Array<String>, after:Array<String>):String {
			var result = compiler.abi.LambdaAlignment.align(prints(before), prints(after), "7");
			if (result.refused.length > 0)
				return "refused";
			var parts:Array<String> = [];
			for (step in result.steps)
				for (from => to in step.lambdas)
					parts.push(from.removePrefix(group) + ">" + to.removePrefix(group));
			std.Comparison.sort(parts);
			return parts.join(" ");
		}
		// A name a lambda moves onto is first cleared of any function the running module no longer uses (`~retired`).
		var cases = [
			{name: "unchanged", before: ["a", "b"], after: ["a", "b"], expected: ""},
			{name: "edited in place", before: ["a", "b"], after: ["a", "c"], expected: ""},
			{name: "appended", before: ["a"], after: ["a", "b"], expected: ""},
			{name: "inserted first", before: ["a", "b"], after: ["c", "a", "b"],
				expected: "#0>#1 #1>#2 #2>~retired7#2"},
			{
				name: "inserted first, last edited",
				before: ["a", "b"],
				after: ["c", "a", "d"],
				expected: "#0>#1 #1>#2 #2>~retired7#2"
			},
			{name: "first deleted", before: ["a", "b"], after: ["b"], expected: "#0>~retired7#0 #1>#0"},
			{name: "swapped", before: ["a", "b"], after: ["b", "a"], expected: "#0>#1 #1>#0"},
			{name: "both edited", before: ["a", "b"], after: ["c", "d"], expected: "refused"},
			{name: "edited into a copy of its neighbour", before: ["a", "b"], after: ["a", "a"], expected: "refused"},
			{name: "inserted beside an edited one", before: ["a", "b"], after: ["c", "d", "b"], expected: "refused"},
			{name: "reordered and edited", before: ["a", "b", "c"], after: ["b", "a", "d"], expected: "refused"}
		];
		for (entry in cases) {
			var actual = renames(entry.before, entry.after);
			if (actual != entry.expected)
				throw 'lambda alignment, ${entry.name}: expected "${entry.expected}", got "$actual"';
		}
		// Every name a lambda's name is part of moves with it, and only whole names do.
		var rewrite = new compiler.abi.NameRewrite([group + "#1" => group + "#2", group + "#0" => group + "#1"]);
		var renamed = [
			"fun(obj:$lambda-env:main:main#push(0)#0,i32)->i32",
			"$lambda:$lambda:main:main#push(0)#1:inner#0",
			"$cell:$lambda:main:main#push(0)#0:x",
			"(Obj($lambda-env:main:main#push(0)#1),I32)->I32",
			"$lambda:main:main#push(0)#10"
		].map(rewrite.apply);
		var expected = [
			"fun(obj:$lambda-env:main:main#push(0)#1,i32)->i32",
			"$lambda:$lambda:main:main#push(0)#2:inner#0",
			"$cell:$lambda:main:main#push(0)#1:x",
			"(Obj($lambda-env:main:main#push(0)#2),I32)->I32",
			"$lambda:main:main#push(0)#10"
		];
		for (index in 0...expected.length)
			if (renamed[index] != expected[index])
				throw 'lambda rename: expected ${expected[index]}, got ${renamed[index]}';
		// A rewrite that renames a key onto one the map still holds would drop an entry; it throws instead.
		var keyed = [group + "#0" => 1, group + "#1" => 2];
		var collided = try {
			new compiler.abi.NameRewrite([group + "#0" => group + "#1"]).keys(keyed);
			false;
		} catch (error:InternalError) error.message.startsWith("Renaming lambdas gives");
		if (!collided)
			throw 'lambda rename: renaming #0 onto a #1 the map still holds must throw';
		var moved = new compiler.abi.NameRewrite([group + "#0" => group + "#1",
			group + "#1" => group + "#0"]).keys(keyed);
		if (moved.get(group + "#1") != 1 || moved.get(group + "#0") != 2)
			throw 'lambda rename: a swap must keep both entries';
		println('PASS: ${cases.length} lambda alignment fixtures');
	}

	static function containsReason(reasons:Array<AbiChange>, expected:AbiChange):Bool {
		for (reason in reasons)
			if (runtime.EnumOf.enumEq(reason, expected))
				return true;
		return false;
	}

	static function assertCleanEquivalence():Void {
		var before = "function value():Int { return 40; } function main():Int { return value(); }";
		var after = "function value():Int { return 42; } function main():Int { return value(); }";
		var incremental = new Compiler("stdlib");
		incremental.livePatching = true;
		incremental.update("Main.hx", before);
		incremental.compile("Main");
		incremental.update("Main.hx", after);
		var incrementalResult = incremental.compile("Main");
		var clean = new Compiler("stdlib");
		clean.livePatching = true;
		clean.update("Main.hx", after);
		var cleanResult = clean.compile("Main");
		var incrementalAbi = RuntimeAbiCodec.encode(RuntimeAbi.describe(incrementalResult.ir));
		var cleanAbi = RuntimeAbiCodec.encode(RuntimeAbi.describe(cleanResult.ir));
		if (incrementalAbi.compare(cleanAbi) != 0)
			throw "Incremental and clean compilation produced different runtime ABI";
		println("PASS: incremental edit agrees with clean ABI");
	}
}
