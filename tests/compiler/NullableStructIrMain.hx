import compiler.Frontend;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.pipeline.IrProgramAssembler;
import platform.HostFiles;

/** The shared IR retains the payload identity needed to select nullable struct storage. */
class NullableStructIrMain {
	/**
	 * Generated IR names no optional field storage (ADR 0003 layer 4): it names places in an optional value field, which the
	 * optional field stages resolve to slots and helpers, leaving none.
	 */
	static function placesNamedLogically():Void {
		var kinds:Map<String, Bool> = [];
		for (path in ["tests/programs/nullable-struct-storage.hx", "tests/programs/struct-optional-field-copy.hx"]) {
			var source = HostFiles.readText(path),
				typed = Frontend.type(source),
				bare = compiler.ir.gen.IrGenerator.forProgram(typed),
				objects = IrProgramAssembler.objectsFrom(bare, typed),
				generator = bare.withObjects(objects),
				declarations = IrObjectTable.of([for (object in objects) object.name => object]);
			for (typedFunction in typed.functions) {
				var fn = generator.generateFunction(typedFunction), body = fn.encodedBody();
				IrVerifier.verifyTargetFree(fn, declarations);
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.Call, IrOpcode.FieldGet, IrOpcode.FieldSet:
							var name = body.symbol(row).name;
							if (IrOptionalFieldPlaces.isLogicalOperation(name))
								kinds.set("$optional-place:"
									+ Needed.present(name.removePrefix("$optional-place:").splitOnce(":"), name).before,
									true);
						default:
					}
			}
			for (fn in Frontend.compile(source).functions)
				for (row in fn.encodedBody().rows())
					switch fn.encodedBody().opcode(row) {
						case IrOpcode.Call, IrOpcode.FieldGet, IrOpcode.FieldSet:
							if (IrOptionalFieldPlaces.isLogicalOperation(fn.encodedBody().symbol(row).name))
								throw 'The optional field stages left "${fn.encodedBody().symbol(row).name}" in ${fn.name}';
						default:
					}
		}
		for (kind in ["present", "value", "set", "call", "copy"])
			if (!kinds.exists("$optional-place:" + kind))
				throw 'Generated IR must name the optional field place operation "$kind"; it named ${[for (name in kinds.keys()) name]}';
		println("PASS: generated IR names optional field places; their stages resolve them");
	}

	static function main():Void {
		placesNamedLogically();
		var program = Frontend.compile("struct Value { public var x:Int; public function new(x:Int) this.x = x; } "
			+ "function identity(value:Null<Value>):Null<Value> return value; "
			+ "function main():Int { var value:Null<Value> = new Value(42); return identity(value) == null ? 0 : 42; }");
		var found = false;
		for (fn in program.functions)
			if (fn.name == Frontend.functionName("identity")) {
				found = true;
				if (!runtime.EnumOf.enumEq(fn.arguments[0].type, Nullable(Obj(SymbolTable.intern("Value"))))
					|| !runtime.EnumOf.enumEq(fn.result, Nullable(Obj(SymbolTable.intern("Value")))))
					throw 'nullable struct payload was erased in IR: ${fn.arguments[0].type} -> ${fn.result}';
			}
		if (!found)
			throw "missing nullable identity function";
		var source = "struct Point { public var x:Int; public function new(x:Int) this.x = x; } "
			+ "class Holder { public var value:Null<Point> = new Point(1); public function new() {} } function main():Int return 42;";
		var typed = Frontend.type(source),
			physical = Frontend.compile(source);
		var flag = IrInlineValueLayout.slotName("value", [], true),
			payload = IrInlineValueLayout.slotName("value", ["x"], false),
			holder = [for (object in physical.objects) if (object.name == "Holder") object][0];
		if (holder == null || holder.fields.length != 2 || holder.fields[0].name != flag
			|| holder.fields[1].name != payload)
			throw "nullable field was not expanded into inline flag and payload slots";
		var alreadyPublished = IrProgramAssembler.liveInitializersFrom(compiler.ir.gen.IrGenerator.forProgram(typed),
			typed,
			owner -> owner == "Holder", (_, field) -> field == flag);
		if (alreadyPublished.length != 0)
			throw "an existing optional field was treated as a newly published field";
		var added = IrProgramAssembler.liveInitializersFrom(compiler.ir.gen.IrGenerator.forProgram(typed), typed,
			owner -> owner == "Holder",
			(_, _) -> false);
		if (added.length != 1)
			throw "a new optional field did not get its live initializer";
		var copied = Frontend.compile("struct Child { public var text:String; } "
			+ "struct Value { public var nested:Null<Child>; public var n:Int; } "
			+ "class Holder { public var value:Null<Value>; public function new() {} } "
			+ "function copy(a:Holder, b:Holder):Void a.value = b.value; function main():Int return 42;");
		var copy = [for (fn in copied.functions) if (fn.name == Frontend.functionName("copy")) fn][0],
			reads = 0,
			writes = 0,
			wrote = false;
		if (copy == null)
			throw "missing optional field copy";
		for (row in copy.body.rows())
			switch copy.body.opcode(row) {
				case IrOpcode.FieldGet:
					if (wrote)
						throw "optional copy read a source slot after writing the destination";
					reads++;
				case IrOpcode.FieldSet:
					wrote = true;
					writes++;
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.ToDyn, IrOpcode.Call:
					throw "optional field copy allocated or called an accessor";
				default:
			}
		if (reads != 4 || writes != reads)
			throw 'optional field copy did not snapshot all nested slots: $reads reads, $writes writes';
		println("PASS: shared IR retains nullable struct payload types");
	}
}
