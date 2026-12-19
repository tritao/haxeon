package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.analysis.IrReachability;

/** Linear32 Wasm string primitives and `Std.string` formatting, mirroring `gc/WasmGcStrings.hx`. */
class WasmLinearStrings {
	public static function define(context:WasmLinearContext, name:String, symbol:String):Null<Int> {
		var module = context.module,
			program = context.program,
			allocator = context.allocatorFunction,
			strings = context.strings;
		return switch symbol {
			case "__haxeon_cstring_copy": addCStringCopy(module, allocator);
			case "__string_length":
				var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]});
				var result = builder.local("length", I32);
				builder.emitAll(compiler.backend.wasm.runtime.WasmUtf16Strings.length(utf8String(0),
					() -> builder.local("utf16-" + builder.locals.length, I32), result));
				builder.localGet(result);
				builder.return_();
				module.addFunction(builder.finish());
			case "__string_char_code_at": addStringCharCodeAt(module, name);
			case "__string_concat": addStringConcat(module, name, allocator, requiredStringOffset(strings, "null"));
			case "__string_equal": addStringEqual(module, name);
			case "__string_hash": addStringHash(module, name);
			// Strings are laid out as bytes are, and are UTF-8 already.
			case "__string_utf8_length": WasmLinearBytes.addBytesLength(module, name);
			case "__string_byte_at": addStringByteAt(module, name);
			case "__string_byte_slice": addStringByteSlice(module, name, allocator);
			case "__std_string":
				if (context.enumStringDescriptors != null && context.enumStringDescriptors.hasPayload)
					context.runtimeFunction("__string_concat");
				var integerString = context.functions.get(StdlibNames.WASM_STRINGS_INT_TO_STRING),
					int64String = context.functions.get(StdlibNames.WASM_STRINGS_INT64_TO_STRING),
					unsigned64String = context.functions.get(StdlibNames.WASM_STRINGS_UINT64_TO_STRING),
					// Its body calls itself for the values inside a value: its index comes first.
					index = module.addFunction(new WasmFunction(name, {parameters: [I32], results: [I32]}));
				context.functions.set(name, index);
				module.setFunction(index, dynamicString(module, name, strings, program, integerString, int64String,
					unsigned64String, context.functions.get(StdlibNames.FLOAT_TEXT_FORMAT), context.functions,
					context.enumStringTable, context.enumStringRows,
					context.enumStringDescriptors != null && context.enumStringDescriptors.hasPayload,
					context.classNameTable, context.classNameCount, context.stringPoolFn));
				index;
			default: null;
		};
	}

	static function addStringCharCodeAt(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]});
		var result = builder.local("code", I32);
		builder.emitAll(compiler.backend.wasm.runtime.WasmUtf16Strings.charCodeAt(utf8String(0),
			() -> builder.local("utf16-" + builder.locals.length, I32), 1, result));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * A string's byte at an offset, -1 outside it: std.text.Storage reads a string at its byte offsets, which are what a
	 * TextIndex holds on Wasm (ADR 0012).
	 */
	static function addStringByteAt(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]});
		builder.emitAll([
			LocalGet(1),
			I32Const(0),
			I32LtS,
			LocalGet(0),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(1),
			I32LeS,
			I32Or
		]);
		builder.if_(builder -> {
			builder.i32Const(-1);
			builder.return_();
		});
		builder.emitAll(stringByteAt(0, 1));
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** A new string of the bytes from `start` to `end` of a string, offsets std.text.Storage has checked. */
	static function addStringByteSlice(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			size = builder.local("size", I32),
			result = builder.local("result", I32);
		builder.emitAll([
			LocalGet(2),
			LocalGet(1),
			I32Sub,
			LocalSet(size),
			LocalGet(size),
			I32Const(WasmLayout.STRING_BLOCK_OVERHEAD),
			I32Add,
			Call(allocator),
			LocalSet(result),
			LocalGet(result),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Store(0),
			LocalGet(result),
			LocalGet(size),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(result),
			I32Const(0),
			I32Store(WasmLayout.STRING_UNITS_OFFSET),
			LocalGet(result),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(0),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(1),
			I32Add,
			LocalGet(size),
			MemoryCopy
		]);
		builder.emitAll(countUnits(result, () -> builder.local("units-" + builder.locals.length, I32), 0));
		builder.emitAll([LocalGet(result), Return]);
		return module.addFunction(builder.finish());
	}

	/** The string in local `source` for WasmUtf16Strings, with the count of UTF-16 units its header holds. */
	static function utf8String(source:Int):compiler.backend.wasm.runtime.WasmUtf16Strings.Utf8String
		return {
			byteLength: [LocalGet(source), I32Load(WasmLayout.STRING_LENGTH_OFFSET)],
			byteAt: index -> stringByteAt(source, index),
			units: [LocalGet(source), I32Load(WasmLayout.STRING_UNITS_OFFSET)]
		};

	/**
	 * Stores the count of UTF-16 units of the string in local `target`, whose bytes are written: its byte length when it
	 * is a slice of `asciiSource` and that string is ASCII, else counted from the bytes.
	 */
	public static function countUnits(target:Int, allocate:Void->Int, ?asciiSource:Int):Array<WasmInstruction> {
		var units = allocate(),
			body = compiler.backend.wasm.runtime.WasmUtf16Strings.count([
				LocalGet(target),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET)
			],
				index -> stringByteAt(target, index), allocate, units);
		if (asciiSource != null)
			body = [
				LocalGet(asciiSource),
				I32Load(WasmLayout.STRING_UNITS_OFFSET),
				LocalGet(asciiSource),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				I32Eq,
				If(null),
				LocalGet(target),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				LocalSet(units),
				Else
			].concat(body).concat([End]);
		return body.concat([LocalGet(target), LocalGet(units), I32Store(WasmLayout.STRING_UNITS_OFFSET)]);
	}

	static function stringByteAt(source:Int, index:Int):Array<WasmInstruction>
		return [
			LocalGet(source),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(index),
			I32Add,
			I32Load8U(0)
		];

	/** Copies a borrowed, NUL-terminated native UTF-8 value into a managed string. */
	public static function addCStringCopy(module:WasmModule, allocator:Int):Int {
		// Locals 1 and 2 hold the length and the copy; the count of its units takes the rest.
		var nextLocal = 3;
		return module.addFunction(WasmFunctionBuilder.fromRaw("__haxeon_cstring_copy", {
			parameters: [I32],
			results: [I32]
		}, [for (_ in 0...7) {type: I32}], [
			LocalGet(0),
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			I32Const(0),
			LocalSet(1),
			Block(null),
			Loop(null),
			LocalGet(0),
			LocalGet(1),
			I32Add,
			I32Load8U(0),
			I32Eqz,
			BrIf(1),
			LocalGet(1),
			I32Const(1),
			I32Add,
			LocalSet(1),
			Br(0),
			End,
			End,
			LocalGet(1),
			I32Const(WasmLayout.STRING_BLOCK_OVERHEAD),
			I32Add,
			Call(allocator),
			LocalSet(2),
			LocalGet(2),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Store(0),
			LocalGet(2),
			LocalGet(1),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(2),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(0),
			LocalGet(1),
			MemoryCopy
		].concat(countUnits(2, () -> nextLocal++)).concat([
			LocalGet(2),
			Return
		])));
	}

	/** Concatenates two strings; a null operand is written as "null" (`nullString`, its static data), as Haxe does. */
	public static function addStringConcat(module:WasmModule, name:String, allocator:Int, nullString:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]}, [
			{type: I32},
			{type: I32},
			{type: I32}
		], [
			LocalGet(0),
			I32Eqz,
			If(null),
			I32Const(nullString),
			LocalSet(0),
			End,
			LocalGet(1),
			I32Eqz,
			If(null),
			I32Const(nullString),
			LocalSet(1),
			End,
			LocalGet(0),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalSet(2),
			LocalGet(1),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalSet(3),
			LocalGet(2),
			LocalGet(3),
			I32Add,
			I32Const(WasmLayout.STRING_BLOCK_OVERHEAD),
			I32Add,
			Call(allocator),
			LocalSet(4),
			LocalGet(4),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Store(0),
			LocalGet(4),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(0),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(2),
			MemoryCopy,
			LocalGet(4),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(2),
			I32Add,
			LocalGet(1),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(3),
			MemoryCopy,
			LocalGet(4),
			LocalGet(2),
			LocalGet(3),
			I32Add,
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(4),
			LocalGet(0),
			I32Load(WasmLayout.STRING_UNITS_OFFSET),
			LocalGet(1),
			I32Load(WasmLayout.STRING_UNITS_OFFSET),
			I32Add,
			I32Store(WasmLayout.STRING_UNITS_OFFSET),
			LocalGet(4),
			Return
		]));
	}

	static function dynamicString(module:WasmModule, name:String, strings:Map<String, Int>, program:IrProgram,
			integerString:Null<Int>, int64String:Null<Int>, unsigned64String:Null<Int>, floatString:Null<Int>,
			functions:Map<String, Int>, enumTable:Int, enumRows:Int, enumPayloads:Bool, classNameTable:Int,
			classNameCount:Int, stringPoolFn:Int):WasmFunction {
		var nullString = requiredStringOffset(strings, "null"),
			objectString = requiredStringOffset(strings, "Object"),
			trueString = requiredStringOffset(strings, "true"),
			falseString = requiredStringOffset(strings, "false");
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			value = builder.parameter("value", 0),
			kind = builder.local("kind", I32),
			integer = builder.local("integer", I64),
			number = builder.local("number", F64);
		builder.localGet(value);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(nullString);
			builder.return_();
		});
		// A number prints by the box reader (WasmNumberBoxes): an integer past the Int64 range unsigned.
		for (instruction in WasmLinearRuntime.readNumberBox(module, value, kind, integer, number))
			builder.emit(instruction);
		builder.localGet(kind);
		builder.if_(builder -> {
			builder.localGet(kind);
			builder.i32Const(WasmNumberBoxes.FLOAT);
			builder.emit(I32Eq);
			builder.if_(builder -> {
				var floatFormatter = floatString;
				if (floatFormatter == null)
					builder.emit(Unreachable);
				else {
					builder.localGet(number);
					builder.call(builder.functionRef(floatFormatter));
					builder.return_();
				}
			});
			builder.localGet(kind);
			builder.i32Const(WasmNumberBoxes.UNSIGNED);
			builder.emit(I32Eq);
			builder.ifElse(builder -> {
				var uint64Formatter = unsigned64String;
				if (uint64Formatter == null)
					builder.emit(Unreachable);
				else {
					builder.localGet(integer);
					builder.call(builder.functionRef(uint64Formatter));
				}
			}, builder -> {
				var int64Formatter = int64String;
				if (int64Formatter == null)
					builder.emit(Unreachable);
				else {
					builder.localGet(integer);
					builder.call(builder.functionRef(int64Formatter));
				}
			}, I32);
			builder.return_();
		});
		// A string is its own text.
		builder.localGet(value);
		builder.emit(I32Load(0));
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(value);
			builder.return_();
		});
		// Enum payload recursion must retain Std.string's array behavior too.
		var arrayString = functions.get(StdlibNames.VALUE_TEXT_OF_ARRAY);
		if (arrayString != null) {
			final arrayFormatter:Int = arrayString;
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(module.runtimeTypeId(Array(Dyn)));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.localGet(value);
				builder.call(builder.functionRef(arrayFormatter));
				builder.return_();
			});
		}
		// Objects print through their class's toString, or their class name without one, as on HL.
		for (object in program.objects) {
			var method = IrReachability.stringMethod(program, object.name),
				methodIndex = method == null ? null : functions.get(method),
				id = module.runtimeTypeId(Obj(SymbolTable.intern(object.name))),
				inClassTable = classNameCount > 0 && id >= compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE
					&& id < compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE + classNameCount;
			var className = runtimeClassName(object.name);
			if (methodIndex == null
				&& (inClassTable || isSyntheticRuntimeObject(object) || !strings.exists(className)))
				continue;
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(id);
			builder.emit(I32Eq);
			builder.if_(builder -> {
				var toString = methodIndex;
				if (toString != null) {
					builder.localGet(value);
					builder.call(builder.functionRef(toString));
				} else
					builder.i32Const(requiredStringOffset(strings, className));
				builder.return_();
			});
		}
		if (classNameCount > 0) {
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.localSet(kind);
			WasmLinearTables.emitDenseClassLookup(builder, kind, classNameTable, classNameCount, kind, found -> {
				builder.localGet(found);
				builder.i32Const(1);
				builder.emit(I32Sub);
				builder.call(builder.functionRef(stringPoolFn));
				builder.return_();
			});
		}
		builder.localGet(value);
		builder.emit(I32Load(0));
		builder.i32Const(module.runtimeTypeId(Bool));
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(value);
			builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
			builder.ifElse(builder -> {
				builder.i32Const(trueString);
			}, builder -> {
				builder.i32Const(falseString);
			}, I32);
			builder.return_();
		});
		if (enumRows > 0 && functions != null)
			emitEnumString(builder, value, enumTable, enumRows, strings, integerString, int64String, unsigned64String,
				floatString, functions, enumPayloads, stringPoolFn);
		// Keep dynamic object stringification total. Some objects can arrive
		// through generated/native boundaries without appearing in the program's
		// concrete object table; they still follow the standard "Object" fallback.
		builder.i32Const(objectString);
		builder.return_();
		return builder.finish();
	}

	/**
	 * Complete dynamic stringification after user functions have been assigned
	 * Wasm indices, allowing the runtime helper to call the shared float formatter.
	 */
	/** Scan static constructor and field descriptors using one formatter for every enum. */
	static function emitEnumString(builder:WasmFunctionBuilder, value:WasmLocalRef, table:Int, rows:Int,
			strings:Map<String, Int>, integerString:Null<Int>, int64String:Null<Int>, unsigned64String:Null<Int>,
			floatString:Null<Int>, functions:Map<String, Int>, hasPayloads:Bool, stringPoolFn:Int):Void {
		var row = builder.local("enumRow", I32),
			cursor = builder.local("enumCursor", I32),
			field = builder.local("enumField", I32),
			count = builder.local("enumCount", I32),
			kind = builder.local("enumKind", I32),
			address = builder.local("enumAddress", I32),
			result = builder.local("enumResult", I32),
			part = builder.local("enumPart", I32),
			tag = builder.local("enumTag", I32);
		builder.i32Const(table);
		builder.localSet(row);
		builder.i32Const(rows);
		builder.localSet(count);
		builder.block(b -> b.loop(b -> {
			b.localGet(count);
			b.i32Eqz();
			b.emit(BrIf(1));
			b.localGet(row);
			b.emit(I32Load(0));
			b.localGet(value);
			b.emit(I32Load(0));
			b.emit(I32Eq);
			b.localGet(value);
			b.emit(I32Load(WasmLayout.HEADER_SIZE));
			b.localSet(tag);
			b.localGet(tag);
			b.i32Const(0);
			b.emit(I32LtS);
			b.i32Eqz();
			b.emit(I32And);
			b.localGet(tag);
			b.localGet(row);
			b.emit(I32Load(4));
			b.emit(I32LtS);
			b.emit(I32And);
			b.if_(b -> {
				b.localGet(row);
				b.emit(I32Load(8));
				b.localGet(tag);
				b.i32Const(8);
				b.emit(I32Mul);
				b.i32Add();
				b.localSet(cursor);
				b.localGet(cursor);
				b.emit(I32Load(0));
				b.call(b.functionRef(stringPoolFn));
				b.localSet(result);
				b.localGet(cursor);
				b.emit(I32Load(4));
				b.localSet(cursor);
				b.localGet(cursor);
				b.i32Eqz();
				b.if_(b -> {
					b.localGet(result);
					b.return_();
				});
				var concat = functions.get("__string_concat"),
					recursive = functions.get("__std_string");
				if (!hasPayloads || concat == null || recursive == null) {
					b.emit(Unreachable);
					return;
				}
				final concatIndex:Int = concat, recursiveIndex:Int = recursive;
				b.localGet(cursor);
				b.emit(I32Load(0));
				b.localSet(count);
				b.localGet(cursor);
				b.i32Const(4);
				b.i32Add();
				b.localSet(cursor);
				b.i32Const(0);
				b.localSet(field);
				b.block(b -> b.loop(b -> {
					b.localGet(field);
					b.localGet(count);
					b.emit(I32LtS);
					b.i32Eqz();
					b.emit(BrIf(1));
					b.localGet(field);
					b.if_(b -> {
						b.localGet(result);
						b.i32Const(requiredStringOffset(strings, ","));
						b.call(b.functionRef(concatIndex));
						b.localSet(result);
					});
					b.localGet(cursor);
					b.emit(I32Load(0));
					b.localGet(value);
					b.i32Add();
					b.localSet(address);
					b.localGet(cursor);
					b.emit(I32Load(4));
					b.localSet(kind);
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.REFERENCE);
					b.emit(I32Eq);
					b.if_(b -> {
						b.localGet(address);
						b.emit(I32Load(0));
						b.call(b.functionRef(recursiveIndex));
						b.localSet(part);
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.INTEGER);
					b.emit(I32Eq);
					b.if_(b -> {
						var intFormatter = integerString;
						if (intFormatter == null)
							b.emit(Unreachable);
						else {
							b.localGet(address);
							b.emit(I32Load(0));
							b.call(b.functionRef(intFormatter));
							b.localSet(part);
						}
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.BOOLEAN);
					b.emit(I32Eq);
					b.if_(b -> {
						b.localGet(address);
						b.emit(I32Load(0));
						b.ifElse(b -> b.i32Const(requiredStringOffset(strings, "true")),
							b -> b.i32Const(requiredStringOffset(strings, "false")), I32);
						b.localSet(part);
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.INTEGER64);
					b.emit(I32Eq);
					b.if_(b -> {
						var int64Formatter = int64String;
						if (int64Formatter == null)
							b.emit(Unreachable);
						else {
							b.localGet(address);
							b.emit(I64Load(0));
							b.call(b.functionRef(int64Formatter));
							b.localSet(part);
						}
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.UNSIGNED32);
					b.emit(I32Eq);
					b.if_(b -> {
						var int64Formatter = int64String;
						if (int64Formatter == null)
							b.emit(Unreachable);
						else {
							b.localGet(address);
							b.emit(I32Load(0));
							b.emit(I64ExtendI32U);
							b.call(b.functionRef(int64Formatter));
							b.localSet(part);
						}
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.UNSIGNED64);
					b.emit(I32Eq);
					b.if_(b -> {
						var uint64Formatter = unsigned64String;
						if (uint64Formatter == null)
							b.emit(Unreachable);
						else {
							b.localGet(address);
							b.emit(I64Load(0));
							b.call(b.functionRef(uint64Formatter));
							b.localSet(part);
						}
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.FLOAT);
					b.emit(I32Eq);
					b.if_(b -> {
						var floatFormatter = floatString;
						if (floatFormatter == null)
							b.emit(Unreachable);
						else {
							b.localGet(address);
							b.emit(F64Load(0));
							b.call(b.functionRef(floatFormatter));
							b.localSet(part);
						}
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.TAG);
					b.emit(I32Eq);
					b.if_(b -> {
						b.i32Const(requiredStringOffset(strings, "null"));
						b.localSet(part);
						b.localGet(address);
						b.emit(I32Load(0));
						b.localSet(tag);
						b.localGet(tag);
						b.i32Const(1);
						b.emit(I32LtS);
						b.i32Eqz();
						b.localGet(tag);
						b.localGet(cursor);
						b.emit(I32Load(8));
						b.emit(I32Load(0));
						b.emit(I32LeS);
						b.emit(I32And);
						b.if_(b -> {
							b.localGet(cursor);
							b.emit(I32Load(8));
							b.localGet(tag);
							b.i32Const(4);
							b.emit(I32Mul);
							b.i32Add();
							b.emit(I32Load(0));
							b.call(b.functionRef(stringPoolFn));
							b.localSet(part);
						});
					});
					b.localGet(result);
					b.localGet(part);
					b.call(b.functionRef(concatIndex));
					b.localSet(result);
					b.localGet(cursor);
					b.i32Const(12);
					b.i32Add();
					b.localSet(cursor);
					b.localGet(field);
					b.i32Const(1);
					b.i32Add();
					b.localSet(field);
					b.emit(Br(0));
				}));
				b.localGet(result);
				b.i32Const(requiredStringOffset(strings, ")"));
				b.call(b.functionRef(concatIndex));
				b.return_();
			});
			b.localGet(row);
			b.i32Const(12);
			b.i32Add();
			b.localSet(row);
			b.localGet(count);
			b.i32Const(1);
			b.i32Sub();
			b.localSet(count);
			b.emit(Br(0));
		}));
	}

	/** Places the dense class-id -> (stringPoolId + 1) table shared by `__std_string` and array diagnostics. */
	public static function placeClassNameTable(module:WasmModule, program:IrProgram,
			pool:compiler.backend.wasm.WasmStringPool, start:Int, ?liveObjects:Map<String, Bool>):{
				address:Int,
				count:Int,
				end:Int
			} {
		var plan = module.runtimeTypeIds,
			count = plan == null ? 0 : plan.classHashes.length;
		if (count == 0)
			return {address: 0, count: 0, end: start};
		var address = WasmModuleSupport.align(start, 4),
			bytes = haxe.io.Bytes.alloc(count * 4),
			any = false;
		for (object in program.objects) {
			if (isSyntheticRuntimeObject(object) || (liveObjects != null && !liveObjects.exists(object.name)))
				continue;
			var id = module.runtimeTypeId(Obj(SymbolTable.intern(object.name))),
				classIndex = id - compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE;
			if (classIndex >= 0 && classIndex < count) {
				bytes.setInt32(classIndex * 4, pool.intern(runtimeClassName(object.name)) + 1);
				any = true;
			}
		}
		if (!any)
			return {address: 0, count: 0, end: start};
		module.data.push({offset: address, bytes: bytes, censusCategory: "class names"});
		return {address: address, count: count, end: address + count * 4};
	}

	/**
	 * Whether `object` is a compiler-internal synthetic helper class (`$cell:`, `$lambda-env:`, value/enum/scalar
	 * wrappers) whose name does not need to be embedded in `Data` for `Std.string` or dynamic-array diagnostics.
	 */
	public static inline function isSyntheticRuntimeObject(object:IrObject):Bool
		return WasmModuleSupport.isSyntheticRuntimeObject(object);

	/** Runtime display name for `name`, collapsing `$generic:$owner:Owner[...]<...>` specializations to `Owner`. */
	public static inline function runtimeClassName(name:String):String
		return WasmModuleSupport.runtimeClassName(name);

	/** Static strings used by object and enum dynamic stringification. */
	public static function dynamicStringConstants(program:IrProgram, descriptors:EnumStringDescriptors,
			?liveObjects:Map<String, Bool>):Array<String> {
		var result:Array<String> = [];
		if (descriptors.hasPayload) {
			result.push(",");
			result.push(")");
		}
		return result;
	}

	/** `__string_hash(text)`: FNV-1a over the text's UTF-8 bytes, 0 for null. */
	public static function addStringHash(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]},
			[for (_ in 0...3) {type: I32}], [
				LocalGet(0),
				I32Eqz,
				If(null),
				I32Const(0),
				Return,
				End,
				I32Const(-2128831035),
				LocalSet(1),
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				LocalSet(3),
				I32Const(0),
				LocalSet(2),
				Block(null),
				Loop(null),
				LocalGet(2),
				LocalGet(3),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(1),
				LocalGet(0),
				LocalGet(2),
				I32Add,
				I32Load8U(WasmLayout.STRING_DATA_OFFSET),
				I32Xor,
				I32Const(16777619),
				I32Mul,
				LocalSet(1),
				LocalGet(2),
				I32Const(1),
				I32Add,
				LocalSet(2),
				Br(0),
				End,
				End,
				LocalGet(1),
				Return
			]));

	public static function addStringEqual(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			left = builder.parameter("left", 0),
			right = builder.parameter("right", 1),
			leftLength = builder.local("leftLength", I32),
			rightLength = builder.local("rightLength", I32),
			index = builder.local("index", I32),
			result = builder.local("result", I32);
		// Null is distinct from every string, including the empty string.
		builder.localGet(left);
		builder.emit(I32Eqz);
		builder.localGet(right);
		builder.emit(I32Eqz);
		builder.emit(I32Or);
		builder.ifElse(builder -> {
			builder.localGet(left);
			builder.localGet(right);
			builder.emit(I32Eq);
			builder.emit(Return);
		}, builder -> {});
		builder.localGet(left);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(leftLength);
		builder.localGet(right);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(rightLength);
		builder.i32Const(0);
		builder.localSet(index);
		builder.i32Const(0);
		builder.localSet(result);
		builder.localGet(leftLength);
		builder.localGet(rightLength);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.i32Const(1);
			builder.localSet(result);
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(index);
					builder.localGet(leftLength);
					builder.emit(I32LtS);
					builder.ifElse(builder -> {
						builder.localGet(left);
						builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
						builder.i32Add();
						builder.localGet(index);
						builder.i32Add();
						builder.emit(I32Load8U(0));
						builder.localGet(right);
						builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
						builder.i32Add();
						builder.localGet(index);
						builder.i32Add();
						builder.emit(I32Load8U(0));
						builder.emit(I32Eq);
						builder.ifElse(builder -> {
							builder.localGet(index);
							builder.i32Const(1);
							builder.i32Add();
							builder.localSet(index);
							builder.emit(Br(2));
						}, builder -> {
							builder.i32Const(0);
							builder.localSet(result);
							builder.emit(Br(3));
						});
					}, builder -> builder.emit(Br(2)));
				});
			});
		}, builder -> {
			builder.i32Const(0);
			builder.localSet(result);
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function requiredStringOffset(strings:Map<String, Int>, value:String):Int {
		var offset = strings.get(value);
		if (offset == null)
			throw new InternalError('Missing Wasm string data for "$value"');
		return offset;
	}
}
