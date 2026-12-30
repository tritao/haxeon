package compiler.backend.hl.lower;

import compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader;
import compiler.backend.hl.lower.HlLower;
import compiler.core.InternalError;
import compiler.ir.Ir.IrType;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;

/** Registers, labels and the module's tables: what lowering numbers. */
@:allow(compiler.backend.hl.lower)
class HlSymbolLower {
	/** A label of the function being lowered that no block has: block `b` is label `b`. */
	static function freshLabel(lower:HlLower):Int
		return lower.nextLabel++;

	static function defineRegister(lower:HlLower, value:IrValueId, registers:Array<Int>, types:Array<Int>):Int {
		var body = lower.requireBody();
		if (registers[value] >= 0)
			return registers[value];
		var index = types.length;
		registers[value] = index;
		types.push(internTypeId(lower, body.valueTypeId(value)));
		return index;
	}

	static function temporaryRegister(lower:HlLower, type:IrType, types:Array<Int>):Int {
		var index = types.length;
		types.push(internType(lower, type));
		return index;
	}

	static function temporaryRegisterType(lower:HlLower, type:Int, types:Array<Int>):Int {
		var index = types.length;
		types.push(type);
		return index;
	}

	static function requireRegister(lower:HlLower, value:IrValueId, registers:Array<Int>):Int {
		var register = (value:Int) >= 0 && (value:Int) < registers.length ? registers[value] : -1;
		if (register < 0)
			throw new InternalError('IR value ${(value : Int)} is used before definition');
		return register;
	}

	// Everything below that asks the symbol tables or the function layout for an index also notes the question and the answer, when
	// the function being lowered is recorded: those requests are what lets another build give the function other indices.
	static function internInt(lower:HlLower, value:Int):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internInt(value);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordConstInt(value, index);
			return index;
		}
		var index = lower.symbols.internInt(value), keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordConstInt(value, index, keys, lower.recordedAnswers);
		return index;
	}

	static function internFloat(lower:HlLower, value:Float):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internFloat(value);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordConstFloat(value, index);
			return index;
		}
		var index = lower.symbols.internFloat(value), keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordConstFloat(value, index, keys, lower.recordedAnswers);
		return index;
	}

	static function internString(lower:HlLower, value:String):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internString(value);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordConstString(value, index);
			return index;
		}
		var index = lower.symbols.internString(value), keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordConstString(value, index, keys, lower.recordedAnswers);
		return index;
	}

	static function internType(lower:HlLower, type:IrType):Int
		return internTypeId(lower, IrTypeIds.id(type));

	/**
	 * `internType` of the type with id `id`. The symbol table and the request numbers keep both answers by id, so a register's type
	 * is two array reads.
	 */
	static function internTypeId(lower:HlLower, id:Int):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internTypeId(id);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordType(id, index);
			return index;
		}
		var index = lower.symbols.internTypeId(id), keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordType(id, index, keys, lower.recordedAnswers);
		return index;
	}

	/** The type of the interface `name`, which type tests name (`HlSymbolTable.interfaceType`). */
	static function interfaceType(lower:HlLower, name:String):Int {
		var index = lower.symbols.interfaceType(name), reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordInterfaceType(name, index);
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordInterfaceType(name, index, keys, lower.recordedAnswers);
		return index;
	}

	static function internFunctionType(lower:HlLower, arguments:Array<IrType>, result:IrType):Int
		return internType(lower, IrType.Function(arguments, result));

	static function internReference(lower:HlLower, type:IrType):Int {
		var id = IrTypeIds.id(type), local = lower.overlay;
		if (local != null) {
			var index = local.internReferenceId(id);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordRefTo(id, index);
			return index;
		}
		var index = lower.symbols.internReferenceId(id), keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordRefTo(id, index, keys, lower.recordedAnswers);
		return index;
	}

	/** An object type laid out like the runtime header `kind` (`HlSymbolTable.internRuntimeHeader`). */
	static function internRuntimeHeader(lower:HlLower, kind:HlRuntimeHeader):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internRuntimeHeader(kind);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordRuntimeHeader(kind, index);
			return index;
		}
		var index = lower.symbols.internRuntimeHeader(kind);
		if (lower.recordedKeys != null)
			lower.record(RuntimeHeader(kind, index));
		return index;
	}

	/**
	 * Whether a field stored as `layout` is narrower than a register of `type`, so a read extends it and a write truncates
	 * it; a field of the register's width only names its value kind, and its register reads and writes it as it is.
	 */
	static function narrowerThanRegister(type:IrType, layout:Null<compiler.ir.Ir.IrScalarStorage>):Bool
		return layout != null && layout.size < (type.match(I64) ? 8 : 4);

	static function internNativeStorage(lower:HlLower, type:IrType,
			layout:Null<compiler.ir.Ir.IrScalarStorage>):Null<Int> {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internNarrowStorage(type, layout);
			var reqLog = lower.requestLog;
			if (reqLog != null && layout != null)
				reqLog.recordNativeStorage(type, layout, index);
			return index;
		}
		var index = lower.symbols.internNarrowStorage(type, layout);
		if (lower.recordedKeys != null && layout != null)
			lower.record(NativeStorage(type, layout, index));
		return index;
	}

	static function internGlobalSlot(lower:HlLower, name:String, type:IrType):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internGlobal(name, type);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordGlobalSlot(name, type, index);
			return index;
		}
		var index = lower.symbols.internGlobal(name, type);
		if (lower.recordedKeys != null)
			lower.record(GlobalSlot(name, type, index));
		return index;
	}

	static function requireGlobal(lower:HlLower, name:String):Int {
		var index = lower.symbols.requireGlobalIndex(name), reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordGlobalByName(name, index);
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordGlobalByName(name, index, keys, lower.recordedAnswers);
		return index;
	}

	static function internStringLiteral(lower:HlLower, value:String):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internStringConstant(value);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordStringLiteral(value, index);
			return index;
		}
		var index = lower.symbols.internStringConstant(value), keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordStringLiteral(value, index, keys, lower.recordedAnswers);
		return index;
	}

	static function internEnumValue(lower:HlLower, enumName:String, constructor:Int):Int {
		var local = lower.overlay;
		if (local != null) {
			var index = local.internEnumConstant(enumName, constructor);
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordEnumValue(enumName, constructor, index);
			return index;
		}
		var index = lower.symbols.internEnumConstant(enumName, constructor), keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordEnumValue(enumName, constructor, index, keys, lower.recordedAnswers);
		return index;
	}
}
