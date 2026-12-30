package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmStorageType;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmOptimizer;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;

private typedef ElisionFrame = {
	final loop:Bool;
	final results:Array<WasmValueType>;
	final height:Int;
	var dead:Bool;
}

/**
 * Drops the header fields of class structs that nothing in a finished module can read.
 *
 * **Class id.** Wasm is statically typed: code can read the class id of an object of class `C` only through a reference of
 * type `$C` itself, or after `(ref $C)` was consumed as some other type (`anyref`, `eqref`, the object root, an interface).
 * A class with no base and no subclass whose references are never consumed as anything but `$C`, and whose header is never
 * read through `$C`, has no observable class id: it leaves the object root's family and loses the field. That covers
 * `Std.isOfType`, `Type`, `Reflect`, `Std.string`, `catch`, interfaces and host values alike, as each of them starts by
 * taking the object as something more general. Comparing references (`ref.eq`, `ref.is_null`) reads no header and is
 * allowed. A test or cast to `$C` of a general value stays valid Wasm and fails, as no such value can be a `C`.
 *
 * **Identity hash.** When no instruction reads or writes the hash field of any object (the program never asks
 * `runtime.IdentityHash`), no class struct needs it.
 *
 * Both rewrite field indices across the module, so this runs only where the whole module is here to read, as
 * instructions: after the unit cache has stored the lowered bodies and read back those it reused, which therefore never
 * depend on what is elided. Not in development builds, whose patches must agree on layouts with the module they patch.
 */
class WasmGcHeaderElision {
	final module:WasmModule;
	final rootType:Int;

	/** By type index: the class struct types, and among them those that may still lose their class id. */
	final objectTypes:Map<Int, Bool> = [];

	final headerless:Map<Int, Bool> = [];
	var stack:Array<Null<WasmValueType>> = [];
	var frames:Array<ElisionFrame> = [];

	public static function run(module:WasmModule, program:IrProgram, plan:WasmGcTypePlan):Void {
		var root = plan.objectRootTypeIndex;
		if (root < 0)
			return;
		for (fn in module.functions)
			if (fn.encodedBody != null)
				return;
		module.ensureFlattened();
		var pass = new WasmGcHeaderElision(module, root);
		for (object in program.objects)
			if (plan.hasObjectType(object.name))
				pass.objectTypes.set(plan.objectType(object.name), true);
		pass.elide();
	}

	function new(module:WasmModule, rootType:Int) {
		this.module = module;
		this.rootType = rootType;
	}

	function elide():Void {
		// A class with a base or a subclass shares its header with them.
		var extended:Map<Int, Bool> = [];
		for (type in objectTypes.keys())
			for (supertype in module.knownTypeAt(type).supertypes)
				extended.set(supertype, true);
		for (type in objectTypes.keys()) {
			var supertypes = module.knownTypeAt(type).supertypes;
			if (supertypes.length == 1 && supertypes[0] == rootType && !extended.exists(type))
				headerless.set(type, true);
		}
		var hashUsed = false;
		for (fn in module.functions)
			for (instruction in fn.body)
				switch instruction {
					case StructGet(type, field), StructGetSigned(type, field), StructGetUnsigned(type, field):
						if (hasHeader(type)) {
							if (field == WasmGcTypePlan.IDENTITY_HASH_FIELD)
								hashUsed = true;
							if (field < WasmGcTypePlan.OBJECT_HEADER_FIELDS)
								headerless.remove(type);
						}
					case StructSet(type, field):
						if (hasHeader(type) && field == WasmGcTypePlan.IDENTITY_HASH_FIELD) {
							hashUsed = true;
							headerless.remove(type);
						}
					case StructNew(type):
						// Its operands include the header, which only `struct.new_default` leaves to later writes.
						if (hasHeader(type))
							return;
					default:
				}
		checkFunctions();
		for (global in module.globals)
			check(global.init, [], [global.type]);
		if (hashUsed && !headerless.keys().hasNext())
			return;
		for (fn in module.functions)
			rewrite(fn.body, hashUsed);
		if (!hashUsed) {
			removeField(rootType, WasmGcTypePlan.IDENTITY_HASH_FIELD);
			for (type in objectTypes.keys())
				removeField(type, WasmGcTypePlan.IDENTITY_HASH_FIELD);
		}
		for (type in headerless.keys()) {
			var subtype = module.knownTypeAt(type);
			subtype.supertypes.resize(0);
			switch subtype.composite {
				case Struct(fields):
					fields.splice(0, hashUsed ? WasmGcTypePlan.OBJECT_HEADER_FIELDS : 1);
				default:
					throw new InternalError('Wasm GC class type $type is not a struct');
			}
		}
	}

	static inline final PARALLEL_MIN_FUNCTIONS = 64;

	/**
	 * Types every function's body, on every worker thread: each drops candidates from its own copy of them, and a candidate
	 * any of them dropped is dropped, which is what one pass over them all does.
	 */
	function checkFunctions():Void {
		if (!headerless.keys().hasNext())
			return;
		var functions = module.functions,
			threads = functions.length >= PARALLEL_MIN_FUNCTIONS
				? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			for (fn in functions)
				checkFunction(fn);
			return;
		}
		var workers:Array<WasmGcHeaderElision> = [];
		for (_ in 0...threads) {
			var worker = new WasmGcHeaderElision(module, rootType);
			for (type in objectTypes.keys())
				worker.objectTypes.set(type, true);
			for (type in headerless.keys())
				worker.headerless.set(type, true);
			workers.push(worker);
		}
		// The functions are dealt in turn, so that each worker's copy is only ever its own.
		compiler.core.Parallel.forEachWith(threads, threads, () -> 0, (share, _) -> {
			var worker = workers[share], index = share;
			while (index < functions.length) {
				worker.checkFunction(functions[index]);
				index += threads;
			}
		}, 1);
		var dropped:Array<Int> = [
			for (type in headerless.keys())
				if (workers.any(worker -> !worker.headerless.exists(type))) type
		];
		for (type in dropped)
			headerless.remove(type);
	}

	function checkFunction(fn:compiler.backend.wasm.WasmModule.WasmFunction):Void {
		var locals = fn.type.parameters.copy();
		for (local in fn.locals)
			locals.push(local.type);
		check(fn.body, locals, fn.type.results);
	}

	inline function hasHeader(type:Int):Bool
		return type == rootType || objectTypes.exists(type);

	function removeField(type:Int, field:Int):Void {
		switch module.knownTypeAt(type).composite {
			case Struct(fields):
				fields.splice(field, 1);
			default:
				throw new InternalError('Wasm GC class type $type is not a struct');
		}
	}

	/** Moves each field index down past the removed header fields, and drops the writes of a removed class id. */
	function rewrite(body:Array<WasmInstruction>, hashUsed:Bool):Void {
		var index = 0;
		while (index < body.length) {
			switch body[index] {
				case StructGet(type, field) if (hasHeader(type)):
					body[index] = StructGet(type, moved(type, field, hashUsed));
				case StructGetSigned(type, field) if (hasHeader(type)):
					body[index] = StructGetSigned(type, moved(type, field, hashUsed));
				case StructGetUnsigned(type, field) if (hasHeader(type)):
					body[index] = StructGetUnsigned(type, moved(type, field, hashUsed));
				case StructSet(type, field) if (headerless.exists(type) && field == 0):
					// The object was just made, so there is no null check to keep: take the value and the object off.
					body[index] = Drop;
					body.insert(index, Drop);
					index++;
				case StructSet(type, field) if (hasHeader(type)):
					body[index] = StructSet(type, moved(type, field, hashUsed));
				default:
			}
			index++;
		}
	}

	function moved(type:Int, field:Int, hashUsed:Bool):Int {
		// A headerless class has no header at all: no instruction reads its hash, which would have to go through the root.
		if (headerless.exists(type))
			return field - WasmGcTypePlan.OBJECT_HEADER_FIELDS;
		return !hashUsed && field > WasmGcTypePlan.IDENTITY_HASH_FIELD ? field - 1 : field;
	}

	/** `value` is taken as `expected`: a candidate taken as anything but itself has a class id somebody may read. */
	function consume(value:Null<WasmValueType>, expected:Null<WasmValueType>):Void {
		if (value == null)
			return;
		switch value {
			case Ref(reference):
				switch reference.heap {
					case Type(type) if (headerless.exists(type)):
						var same = false;
						if (expected != null)
							switch expected {
								case Ref(target):
									switch target.heap {
										case Type(other): same = other == type;
										default:
									}
								default:
							}
						if (!same)
							headerless.remove(type);
					default:
				}
			default:
		}
	}

	/** The operand on top, or null where unreachable code has none. */
	function pop():Null<WasmValueType> {
		var frame = frames[frames.length - 1];
		if (stack.length > frame.height)
			return stack.pop();
		if (!frame.dead)
			throw new InternalError("Wasm GC header elision lost track of the operand stack");
		return null;
	}

	inline function expect(expected:WasmValueType):Void
		consume(pop(), expected);

	function expectAll(types:Array<WasmValueType>):Void {
		var index = types.length;
		while (index > 0)
			expect(types[--index]);
	}

	function pushAll(types:Array<WasmValueType>):Void {
		for (type in types)
			stack.push(type);
	}

	function die():Void {
		var frame = frames[frames.length - 1];
		stack.resize(frame.height);
		frame.dead = true;
	}

	function enter(loop:Bool, result:Null<WasmValueType>):Void
		frames.push({
			loop: loop,
			results: result == null ? [] : [result],
			height: stack.length,
			dead: false
		});

	/** What a branch to the label `depth` out from here takes; a loop's label takes nothing. */
	function labelTypes(depth:Int):Array<WasmValueType> {
		var frame = frames[frames.length - 1 - depth];
		return frame.loop ? [] : frame.results;
	}

	/** Takes a branch's operands, leaving them as the label's types, which is what a conditional branch leaves. */
	function branch(depth:Int):Void {
		var types = labelTypes(depth);
		expectAll(types);
		pushAll(types);
	}

	function fieldValue(type:Int, field:Int):WasmValueType
		return switch module.knownTypeAt(type).composite {
			case Struct(fields): unpacked(fields[field].type);
			case Array(element): unpacked(element.type);
			default: throw new InternalError('Wasm type $type has no fields');
		};

	static function unpacked(type:WasmStorageType):WasmValueType
		return switch type {
			case Value(value): value;
			case I8 | I16: I32;
		};

	static function reference(type:Int):WasmValueType
		return Ref({nullable: true, heap: Type(type)});

	function structFields(type:Int):Null<Array<WasmFieldType>>
		return switch module.knownTypeAt(type).composite {
			case Struct(fields): fields;
			default: null;
		};

	/** Types the operand stack through `body` as validation does, to see what each reference is taken as. */
	function check(body:Array<WasmInstruction>, locals:Array<WasmValueType>, results:Array<WasmValueType>):Void {
		stack = [];
		frames = [{loop: false, results: results, height: 0, dead: false}];
		var tagType = module.exceptionTagType,
			tagParameters:Array<WasmValueType> = tagType == null ? [] : module.knownFunctionTypeAt(tagType).parameters;
		for (instruction in body) {
			switch instruction {
				case Unreachable:
					die();
				case Block(result), Try(result):
					enter(false, result);
				case Loop(result):
					enter(true, result);
				case If(result):
					pop();
					enter(false, result);
				case TryTable(result, catches):
					for (clause in catches)
						switch clause {
							case Tag(_, label):
								var types = labelTypes(label);
								for (index in 0...types.length)
									consume(tagParameters[index], types[index]);
							case CatchAll(_):
						}
					enter(false, result);
				case Else, Catch(_):
					var frame = frames[frames.length - 1];
					expectAll(frame.results);
					stack.resize(frame.height);
					frame.dead = false;
					if (instruction.match(Catch(_)))
						pushAll(tagParameters);
				case End:
					// The function's own `end` may close its body.
					if (frames.length > 1) {
						var types = frames[frames.length - 1].results;
						expectAll(types);
						stack.resize(frames[frames.length - 1].height);
						frames.pop();
						pushAll(types);
					}
				case Br(depth):
					branch(depth);
					die();
				case BrIf(depth):
					pop();
					branch(depth);
				case BrTable(targets, defaultDepth):
					pop();
					for (depth in targets)
						branch(depth);
					branch(defaultDepth);
					die();
				case Return:
					expectAll(results);
					die();
				case Throw(_):
					expectAll(tagParameters);
					die();
				case Call(index):
					var type = module.functionType(index);
					expectAll(type.parameters);
					pushAll(type.results);
				case CallIndirect(typeIndex):
					var type = module.knownFunctionTypeAt(typeIndex);
					pop();
					expectAll(type.parameters);
					pushAll(type.results);
				case Drop, RefIsNull:
					pop();
					if (instruction == RefIsNull)
						stack.push(I32);
				case LocalGet(index):
					stack.push(locals[index]);
				case LocalSet(index):
					expect(locals[index]);
				case LocalTee(index):
					expect(locals[index]);
					stack.push(locals[index]);
				case GlobalGet(index):
					stack.push(module.globals[index].type);
				case GlobalSet(index):
					expect(module.globals[index].type);
				case RefNull(heap):
					stack.push(Ref({nullable: true, heap: heap}));
				case RefTest(target):
					consume(pop(), Ref(target));
					stack.push(I32);
				case RefCast(target):
					consume(pop(), Ref(target));
					stack.push(Ref(target));
				case StructNew(type):
					var fields = structFields(type);
					if (fields == null)
						throw new InternalError('Wasm type $type is not a struct');
					var index = fields.length;
					while (index > 0)
						expect(unpacked(fields[--index].type));
					stack.push(reference(type));
				case StructNewDefault(type):
					stack.push(reference(type));
				case StructGet(type, field), StructGetSigned(type, field), StructGetUnsigned(type, field):
					expect(reference(type));
					stack.push(fieldValue(type, field));
				case StructSet(type, field):
					expect(fieldValue(type, field));
					expect(reference(type));
				case ArrayNew(type):
					pop();
					expect(fieldValue(type, 0));
					stack.push(reference(type));
				case ArrayNewDefault(type):
					pop();
					stack.push(reference(type));
				case ArrayNewData(type, _):
					pop();
					pop();
					stack.push(reference(type));
				case ArrayGet(type), ArrayGetSigned(type), ArrayGetUnsigned(type):
					pop();
					expect(reference(type));
					stack.push(fieldValue(type, 0));
				case ArraySet(type):
					expect(fieldValue(type, 0));
					pop();
					expect(reference(type));
				case ArrayFill(type):
					pop();
					expect(fieldValue(type, 0));
					pop();
					expect(reference(type));
				case ArrayCopy(destination, source):
					consume(fieldValue(source, 0), fieldValue(destination, 0));
					pop();
					pop();
					expect(reference(source));
					pop();
					expect(reference(destination));
				default:
					// Numbers in, numbers out: only how many matters here.
					var effect = WasmOptimizer.stackEffect(instruction, module.functionType, structFields,
						module.knownFunctionTypeAt);
					if (effect < 0)
						throw new InternalError('Wasm GC header elision cannot type $instruction');
					for (_ in 0...effect >> 8)
						pop();
					for (_ in 0...effect & 0xff)
						stack.push(I32);
			}
		}
		if (!frames[frames.length - 1].dead)
			expectAll(results);
	}
}
