package compiler.backend.wasm;

import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrFunction.IrDebugBinding;
import compiler.ir.model.IrOperands;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.SourceProvenance.Located;
import compiler.ir.passes.inlining.IrInliner;

/**
 * Rewrites a program so that no type mentions `Nullable`: each becomes `Dyn`, its current boxed representation. The Wasm
 * backends and C header emitter still receive the erased program. Shared IR retains nullable struct payload types so a
 * future inline-storage lowering can use them before erasure. Unaffected functions keep their identity for caches.
 */
class IrNullableErasure {
	public static function run(program:IrProgram):IrProgram {
		if (!mentionsNullable(program))
			return program;
		var result = new IrProgram(program.entryPoint).keepFacts(program);
		result.natives = [for (native in program.natives) eraseNative(native)];
		result.cNatives = [for (native in program.cNatives) eraseCNative(native)];
		result.functions = [for (fn in program.functions) eraseFunction(fn)];
		// Payload-width semantics have already been lowered before a nullable field becomes an opaque Dynamic slot.
		result.objects = [for (object in program.objects)
			{
				name: object.name,
				isValue: object.isValue,
				nativeLayout: object.nativeLayout,
				base: object.base,
				interfaces: object.interfaces,
				fields: [for (field in object.fields)
					{
						name: field.name, type: IrTypeTools.erase(field.type), nativeLayout: field.nativeLayout,
						scalarStorage: field.scalarStorage,
						nullableScalarStorage: null
					}],
				methods: object.methods
			}];
		result.interfaces = [for (entry in program.interfaces)
			{
				name: entry.name,
				bases: entry.bases,
				methods: [for (method in entry.methods)
					{
						name: method.name,
						arguments: [for (argument in method.arguments) IrTypeTools.erase(argument)],
						result: IrTypeTools.erase(method.result)
					}]
			}];
		result.enums = [for (entry in program.enums)
			{
				name: entry.name,
				isRecursive: entry.isRecursive,
				inlineStorage: entry.inlineStorage,
				cases: [for (enumCase in entry.cases)
					{
						name: enumCase.name, params: [for (type in enumCase.params) IrTypeTools.erase(type)]
					}]
			}];
		result.staticFields = [for (field in program.staticFields)
			{
				name: field.name, type: IrTypeTools.erase(field.type)
			}];
		return result;
	}

	/** Whether any type anywhere in the program is or contains a nullable primitive. */
	public static function mentionsNullable(program:IrProgram):Bool {
		for (fn in program.functions)
			if (functionMentionsNullable(fn))
				return true;
		for (object in program.objects)
			for (field in object.fields)
				if (IrTypeTools.containsNullable(field.type))
					return true;
		for (native in program.natives) {
			if (IrTypeTools.containsNullable(native.result))
				return true;
			for (argument in native.arguments)
				if (IrTypeTools.containsNullable(argument))
					return true;
		}
		for (native in program.cNatives) {
			if (IrTypeTools.containsNullable(native.result))
				return true;
			for (argument in native.arguments)
				if (IrTypeTools.containsNullable(argument))
					return true;
		}
		for (entry in program.interfaces) {
			for (method in entry.methods) {
				if (IrTypeTools.containsNullable(method.result))
					return true;
				for (argument in method.arguments)
					if (IrTypeTools.containsNullable(argument))
						return true;
			}
		}
		for (entry in program.enums)
			for (enumCase in entry.cases)
				for (type in enumCase.params)
					if (IrTypeTools.containsNullable(type))
						return true;
		for (field in program.staticFields)
			if (IrTypeTools.containsNullable(field.type))
				return true;
		return false;
	}

	public static function functionMentionsNullable(fn:IrFunction):Bool {
		if (IrTypeTools.containsNullable(fn.result))
			return true;
		for (argument in fn.arguments)
			if (IrTypeTools.containsNullable(argument.type))
				return true;
		var found = false;
		for (block in fn.blocks)
			for (located in block.instructions) {
				switch located.value {
					case TypeValue(_, type):
						if (IrTypeTools.containsNullable(type))
							found = true;
					default:
				}
				var output = IrOperands.output(located.value);
				if (output != null && IrTypeTools.containsNullable(output.type))
					found = true;
				for (input in IrOperands.inputs(located.value))
					if (IrTypeTools.containsNullable(input.type))
						found = true;
				if (found)
					return true;
			}
		return found;
	}

	public static function eraseFunction(fn:IrFunction):IrFunction {
		if (!functionMentionsNullable(fn))
			return fn;
		var values:Map<Int, IrValue> = [];
		function use(value:IrValue):IrValue {
			var known = values.get(value.id);
			if (known != null)
				return known;
			var replacement = IrTypeTools.containsNullable(value.type) ? new IrValue(value.id, value.name,
				IrTypeTools.erase(value.type)) : value;
			values.set(value.id, replacement);
			return replacement;
		}
		var arguments = [for (argument in fn.arguments) use(argument)];
		var blocks:Array<IrBlock> = [];
		for (block in fn.blocks) {
			var copy = new IrBlock(block.id);
			for (located in block.instructions) {
				var instruction = IrInliner.remap(located.value, use, id -> id);
				switch instruction {
					case TypeValue(output, type) if (IrTypeTools.containsNullable(type)):
						instruction = TypeValue(output, IrTypeTools.erase(type));
					default:
				}
				copy.instructions.push(new Located(instruction, located.provenance));
			}
			var terminator = block.terminator;
			if (terminator != null)
				copy.terminator = new Located(switch terminator.value {
					case Unreachable: Unreachable;
					case Return(value): Return(use(value));
					case Throw(value): Throw(use(value));
					case Rethrow(value): Rethrow(use(value));
					case Jump(target): Jump(target);
					case Branch(condition, whenTrue, whenFalse): Branch(use(condition), whenTrue, whenFalse);
					case Switch(switchValue, switchTargets, switchOtherwise): Switch(use(switchValue),
						switchTargets.copy(), switchOtherwise);
				}, terminator.provenance);
			blocks.push(copy);
		}
		var bindings:Array<IrDebugBinding> = [for (binding in fn.debugBindings)
			{
				identity: binding.identity,
				name: binding.name,
				value: use(binding.value),
				anchor: binding.anchor,
				scopeStart: binding.scopeStart,
				scopeEnd: binding.scopeEnd
			}];
		return fn.withBlocks(blocks, bindings, arguments, IrTypeTools.erase(fn.result));
	}

	static function eraseNative(native:IrNative):IrNative
		return {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			arguments: [for (argument in native.arguments) IrTypeTools.erase(argument)],
			result: IrTypeTools.erase(native.result),
			generatedFunctionDependencies: native.generatedFunctionDependencies
		};

	static function eraseCNative(native:IrCNative):IrCNative
		return {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			signature: native.signature,
			pointerOwnership: native.pointerOwnership,
			pointerRelease: native.pointerRelease,
			pointerLength: native.pointerLength,
			pointerNullable: native.pointerNullable,
			pointerSize: native.pointerSize,
			fixedResult: native.fixedResult,
			arguments: [for (argument in native.arguments) IrTypeTools.erase(argument)],
			argumentModes: native.argumentModes,
			result: IrTypeTools.erase(native.result),
			blocking: native.blocking
		};
}
