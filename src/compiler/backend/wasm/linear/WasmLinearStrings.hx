package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmRuntimeSupport;
import compiler.backend.wasm.WasmStringSearch;
import compiler.backend.wasm.WasmStringSearch.WasmStringScan;
import compiler.backend.wasm.WasmStringSupport;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.runtime.WasmCStringLength;
import compiler.backend.wasm.runtime.WasmUtf16Strings.Utf8String;
import compiler.backend.wasm.runtime.WasmUtf16Strings;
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
				builder.emitAll(WasmUtf16Strings.length(utf8String(0),
					() -> builder.local("utf16-" + builder.locals.length, I32), result));
				builder.emitAll([LocalGet(result), Return]);
				module.addFunction(builder.finish());
			case "__string_char_code_at": addStringCharCodeAt(module, name);
			case "__string_concat": addStringConcat(module, name, allocator, requiredStringOffset(strings, "null"));
			case "__string_equal": addStringEqual(module, name);
			case "__string_hash": addStringHash(module, name);
			// Strings are laid out as bytes are, and are UTF-8 already.
			case "__string_utf8_length": WasmLinearBytes.addBytesLength(module, name);
			case "__string_byte_at": addStringByteAt(module, name);
			case "__string_byte_slice": addStringByteSlice(module, name, allocator);
			case "__string_byte_find" | "__string_byte_find_last" | "__string_byte_matches_at":
				addStringSearch(module, name, symbol);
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
		builder.emitAll(WasmUtf16Strings.charCodeAt(utf8String(0),
			() -> builder.local("utf16-" + builder.locals.length, I32), 1, result));
		builder.emitAll([LocalGet(result), Return]);
		return module.addFunction(builder.finish());
	}

	/**
	 * A string's byte at an offset, -1 outside it: std.text.Storage reads a string at its byte offsets, which are what a
	 * TextIndex holds on Wasm (ADR 0012).
	 */
	static function addStringByteAt(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]}, [],
			WasmStringSupport.emitStringByteAt(1, [LocalGet(0), I32Load(WasmLayout.STRING_LENGTH_OFFSET)],
			stringByteAt(0, 1))));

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
		builder.emitAll([LocalGet(result), Return]);
		return module.addFunction(builder.finish());
	}

	/** WasmStringSearch over linear memory: a string's bytes are at their addresses. */
	static function addStringSearch(module:WasmModule, name:String, symbol:String):Int {
		var offsets = symbol == "__string_byte_matches_at" ? 2 : 1,
			builder = new WasmFunctionBuilder(name, {parameters: [for (_ in 0...2 + offsets) I32], results: [I32]}),
			locals = 0;
		function local():Int {
			return builder.local("search-" + locals++, I32);
		}
		var scan:WasmStringScan = {
			textStart: local(),
			textLength: local(),
			needleStart: local(),
			needleLength: local(),
			textByte: position -> [LocalGet(position), I32Load8U(0)],
			needleByte: position -> [LocalGet(position), I32Load8U(0)],
			local: local
		};
		for (string in [
			{source: 0, start: scan.textStart, length: scan.textLength},
			{source: 1, start: scan.needleStart, length: scan.needleLength}
		])
			builder.emitAll([
				LocalGet(string.source),
				If(null),
				LocalGet(string.source),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				LocalSet(string.length),
				End,
				LocalGet(string.source),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalSet(string.start)
			]);
		builder.emitAll(switch symbol {
			case "__string_byte_find": WasmStringSearch.find(scan, 2);
			case "__string_byte_find_last": WasmStringSearch.findLast(scan, 2);
			default: WasmStringSearch.matchesAt(scan, 2, 3);
		});
		return module.addFunction(builder.finish());
	}

	/** The string in local `source` for WasmUtf16Strings. */
	static function utf8String(source:Int):Utf8String
		return {
			byteLength: [LocalGet(source), I32Load(WasmLayout.STRING_LENGTH_OFFSET)],
			byteAt: index -> stringByteAt(source, index),
			asciiWordAt: index -> stringAsciiWord(source, index)
		};

	/** Whether the eight bytes at `index` of the string are all ASCII, as WasmUtf16Strings asks. */
	static function stringAsciiWord(source:Int, index:Int):Array<WasmInstruction>
		return [
			LocalGet(source),
			LocalGet(index),
			I32Add,
			I64Load(WasmLayout.STRING_DATA_OFFSET),
			I64Const(std.Int64.make(0x80808080, 0x80808080)),
			I64And,
			I64Eqz
		];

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
		// Locals 1 and 2 hold the length and the copy.
		return module.addFunction(WasmFunctionBuilder.fromRaw("__haxeon_cstring_copy", {
			parameters: [I32],
			results: [I32]
		}, [
			{type: I32},
			{type: I32}
		], [
			LocalGet(0),
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			Call(WasmCStringLength.findOrAdd(module)),
			LocalTee(1),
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
			MemoryCopy,
			LocalGet(2),
			Return
		]));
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
		builder.emitAll([LocalGet(value), I32Eqz, If(null), I32Const(nullString), Return, End]);
		// A number prints by the box reader (WasmNumberBoxes): an integer past the Int64 range unsigned.
		builder.emitAll(WasmLinearRuntime.readNumberBox(module, value, kind, integer, number));
		builder.emitAll(WasmStringSupport.emitNumberBoxString(kind, integer, number, floatString, int64String,
			unsigned64String));
		// A string is its own text.
		builder.emitAll([
			LocalGet(value),
			I32Load(0),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Eq,
			If(null),
			LocalGet(value),
			Return,
			End
		]);
		// Enum payload recursion must retain Std.string's array behavior too.
		var arrayString = functions.get(StdlibNames.VALUE_TEXT_OF_ARRAY);
		if (arrayString != null)
			builder.emitAll([
				LocalGet(value),
				I32Load(0),
				I32Const(module.runtimeTypeId(Array(Dyn))),
				I32Eq,
				If(null),
				LocalGet(value),
				Call(arrayString),
				Return,
				End
			]);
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
			builder.emitAll([LocalGet(value), I32Load(0), I32Const(id), I32Eq, If(null)]);
			if (methodIndex != null)
				builder.emitAll([LocalGet(value), Call(methodIndex), Return, End]);
			else
				builder.emitAll([I32Const(requiredStringOffset(strings, className)), Return, End]);
		}
		if (classNameCount > 0) {
			builder.emitAll([LocalGet(value), I32Load(0), LocalSet(kind)]);
			WasmLinearTables.emitDenseClassLookup(builder, kind, classNameTable, classNameCount, kind, found -> {
				builder.emitAll([LocalGet(found), I32Const(1), I32Sub, Call(stringPoolFn), Return]);
			});
		}
		builder.emitAll([
			LocalGet(value),
			I32Load(0),
			I32Const(module.runtimeTypeId(Bool)),
			I32Eq,
			If(null),
			LocalGet(value),
			I32Load(WasmLayout.DYN_PAYLOAD_OFFSET),
			If(I32),
			I32Const(trueString),
			Else,
			I32Const(falseString),
			End,
			Return,
			End
		]);
		if (enumRows > 0 && functions != null)
			emitEnumString(builder, value, enumTable, enumRows, strings, integerString, int64String, unsigned64String,
				floatString, functions, enumPayloads, stringPoolFn);
		// Keep dynamic object stringification total. Some objects can arrive
		// through generated/native boundaries without appearing in the program's
		// concrete object table; they still follow the standard "Object" fallback.
		builder.emitAll([I32Const(objectString), Return]);
		return builder.finish();
	}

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
		function emitFormattedField(b:WasmFunctionBuilder, code:Int, loadValue:Array<WasmInstruction>,
				formatter:Null<Int>):Void {
			b.emitAll([LocalGet(kind), I32Const(code), I32Eq, If(null)]);
			if (formatter == null)
				b.emit(Unreachable);
			else
				b.emitAll(loadValue.concat([Call(formatter), LocalSet(part)]));
			b.emit(End);
		}
		builder.emitAll([I32Const(table), LocalSet(row), I32Const(rows), LocalSet(count)]);
		builder.block(b -> b.loop(b -> {
			b.emitAll([
				LocalGet(count),
				I32Eqz,
				BrIf(1),
				LocalGet(row),
				I32Load(0),
				LocalGet(value),
				I32Load(0),
				I32Eq,
				LocalGet(value),
				I32Load(WasmLayout.HEADER_SIZE),
				LocalTee(tag),
				I32Const(0),
				I32LtS,
				I32Eqz,
				I32And,
				LocalGet(tag),
				LocalGet(row),
				I32Load(4),
				I32LtS,
				I32And
			]);
			b.if_(b -> {
				b.emitAll([
					LocalGet(row),
					I32Load(8),
					LocalGet(tag),
					I32Const(8),
					I32Mul,
					I32Add,
					LocalTee(cursor),
					I32Load(0),
					Call(stringPoolFn),
					LocalSet(result),
					LocalGet(cursor),
					I32Load(4),
					LocalTee(cursor),
					I32Eqz,
					If(null),
					LocalGet(result),
					Return,
					End
				]);
				var concat = functions.get("__string_concat"),
					recursive = functions.get("__std_string");
				if (!hasPayloads || concat == null || recursive == null) {
					b.emit(Unreachable);
					return;
				}
				final concatIndex:Int = concat, recursiveIndex:Int = recursive;
				b.emitAll([
					LocalGet(cursor),
					I32Load(0),
					LocalSet(count),
					LocalGet(cursor),
					I32Const(4),
					I32Add,
					LocalSet(cursor),
					I32Const(0),
					LocalSet(field)
				]);
				b.block(b -> b.loop(b -> {
					b.emitAll([
						LocalGet(field),
						LocalGet(count),
						I32LtS,
						I32Eqz,
						BrIf(1),
						LocalGet(field),
						If(null),
						LocalGet(result),
						I32Const(requiredStringOffset(strings, ",")),
						Call(concatIndex),
						LocalSet(result),
						End,
						LocalGet(cursor),
						I32Load(0),
						LocalGet(value),
						I32Add,
						LocalSet(address),
						LocalGet(cursor),
						I32Load(4),
						LocalSet(kind)
					]);
					emitFormattedField(b, EnumStringDescriptors.REFERENCE, [LocalGet(address), I32Load(0)],
						recursiveIndex);
					emitFormattedField(b, EnumStringDescriptors.INTEGER, [LocalGet(address), I32Load(0)],
						integerString);
					b.emitAll([
						LocalGet(kind),
						I32Const(EnumStringDescriptors.BOOLEAN),
						I32Eq,
						If(null),
						LocalGet(address),
						I32Load(0),
						If(I32),
						I32Const(requiredStringOffset(strings, "true")),
						Else,
						I32Const(requiredStringOffset(strings, "false")),
						End,
						LocalSet(part),
						End
					]);
					emitFormattedField(b, EnumStringDescriptors.INTEGER64, [LocalGet(address), I64Load(0)],
						int64String);
					emitFormattedField(b, EnumStringDescriptors.UNSIGNED32,
						[LocalGet(address), I32Load(0), I64ExtendI32U], int64String);
					emitFormattedField(b, EnumStringDescriptors.UNSIGNED64, [LocalGet(address), I64Load(0)],
						unsigned64String);
					emitFormattedField(b, EnumStringDescriptors.FLOAT, [LocalGet(address), F64Load(0)], floatString);
					b.emitAll([
						LocalGet(kind),
						I32Const(EnumStringDescriptors.TAG),
						I32Eq,
						If(null),
						I32Const(requiredStringOffset(strings, "null")),
						LocalSet(part),
						LocalGet(address),
						I32Load(0),
						LocalTee(tag),
						I32Const(1),
						I32LtS,
						I32Eqz,
						LocalGet(tag),
						LocalGet(cursor),
						I32Load(8),
						I32Load(0),
						I32LeS,
						I32And,
						If(null),
						LocalGet(cursor),
						I32Load(8),
						LocalGet(tag),
						I32Const(4),
						I32Mul,
						I32Add,
						I32Load(0),
						Call(stringPoolFn),
						LocalSet(part),
						End,
						End,
						LocalGet(result),
						LocalGet(part),
						Call(concatIndex),
						LocalSet(result),
						LocalGet(cursor),
						I32Const(12),
						I32Add,
						LocalSet(cursor),
						LocalGet(field),
						I32Const(1),
						I32Add,
						LocalSet(field),
						Br(0)
					]);
				}));
				b.emitAll([
					LocalGet(result),
					I32Const(requiredStringOffset(strings, ")")),
					Call(concatIndex),
					Return
				]);
			});
			b.emitAll([
				LocalGet(row),
				I32Const(12),
				I32Add,
				LocalSet(row),
				LocalGet(count),
				I32Const(1),
				I32Sub,
				LocalSet(count),
				Br(0)
			]);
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
			bytes = std.bytes.Bytes.alloc(count * 4),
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
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				LocalSet(3)
			].concat(WasmRuntimeSupport.emitFnv1aLoop(1, 2, 3,
			index -> [LocalGet(0), LocalGet(index), I32Add, I32Load8U(WasmLayout.STRING_DATA_OFFSET)]))
			.concat([LocalGet(1), Return])));

	public static function addStringEqual(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]},
			[for (_ in 0...4) {type: I32}], WasmStringSupport.emitStringEqual(0, 1, 2, 3, 4, 5,
			l -> [LocalGet(l), I32Eqz], l -> [LocalGet(l), I32Load(WasmLayout.STRING_LENGTH_OFFSET)],
			stringByteAt).concat([
				LocalGet(5),
				Return
			])));

	static function requiredStringOffset(strings:Map<String, Int>, value:String):Int {
		var offset = strings.get(value);
		if (offset == null)
			throw new InternalError('Missing Wasm string data for "$value"');
		return offset;
	}
}
