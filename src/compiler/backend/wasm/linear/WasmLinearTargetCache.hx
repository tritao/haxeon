package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmFunctionMemo;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.ir.Ir;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeIds;
import compiler.ir.IrVerifier;
import compiler.query.StoredBackendUnits;
import runtime.ValueText;
import std.text.StringBuilder;

/**
 * What a session's last Linear32 build made of each function, for the next warm build: the renumbered function, its copies on
 * the scalar ABI, and its flattened and scalar-replaced forms. Unchanged functions reach the backend as
 * the same objects, so each is rewritten once (`WasmFunctionMemo`).
 */
class WasmLinearTargetCache {
	/** The cache of the session whose unit cache is `owner`: one session's is held at a time. */
	@:processWide("caches one session's per-function rewrites keyed by its StoredBackendUnits owner")
	static var held:Null<WasmLinearTargetCache> = null;

	final owner:StoredBackendUnits;
	final renumbered = new WasmFunctionMemo();

	public final abiBodies = new WasmFunctionMemo();
	public final abiDirectClones = new WasmFunctionMemo();
	public final abiMethodClones = new WasmFunctionMemo();
	public final replaced = new WasmFunctionMemo();
	public final flattened = new WasmFunctionMemo();
	public final checkedReplaced = new WasmFunctionMemo();
	public final checkedFlattened = new WasmFunctionMemo();
	public final scalarReplaced = new WasmFunctionMemo();
	public final verifiedFlattened = new WasmFunctionMemo();

	function new(owner:StoredBackendUnits) {
		this.owner = owner;
	}

	/** The cache for a build of the session that owns `units`; null for a build of no session, which keeps nothing. */
	public static function of(units:Null<StoredBackendUnits>):Null<WasmLinearTargetCache> {
		if (units == null)
			return null;
		var cache = held;
		if (cache == null || cache.owner != units)
			held = cache = new WasmLinearTargetCache(units);
		return cache;
	}

	/**
	 * Every function with a body renumbered in the order its values first appear (`IrBodyBuilder.renumbered`): the Wasm passes
	 * order locals, root slots and the values they add by id, so their output then follows the code alone. With `cache`, an
	 * unchanged function stays the object the last build made, which the later caches go by.
	 */
	public static function canonicalValues(program:IrProgram, cache:Null<WasmLinearTargetCache>,
			checking:Bool):IrProgram {
		var result = program.copy(), builder:Null<IrBodyBuilder> = null;
		// Renumbering reads the function alone.
		if (cache != null)
			cache.renumbered.begin("values", checking);
		for (index in 0...result.functions.length) {
			var fn = result.functions[index], known = cache == null ? null : cache.renumbered.find(fn);
			if (known == null) {
				var body = fn.body;
				if (body == null)
					continue;
				if (builder == null)
					builder = new IrBodyBuilder();
				known = IrFunction.ofBody(IrBodyBuilder.renumbered(body, builder).freeze(false));
				if (cache != null)
					cache.renumbered.keep(fn, known);
			}
			result.functions[index] = known;
		}
		return result;
	}

	/**
	 * `IrVerifier.verify` of the flattened program the target only builds to check it, reading the bodies of the functions the
	 * last build did not verify under the same `key` (`declarations`).
	 */
	public function verifyFlattened(program:IrProgram, key:String, checking:Bool):Void {
		verifiedFlattened.begin(key, checking);
		var changed:Map<String, Bool> = [];
		for (fn in program.functions)
			if (verifiedFlattened.find(fn) == null)
				changed.set(fn.name, true);
		IrVerifier.verifyFunctions(program, changed);
		for (fn in program.functions)
			if (changed.exists(fn.name))
				verifiedFlattened.keep(fn, fn);
	}

	/**
	 * Everything `program` declares and every function's signature: what a rewrite of one function reads of the others. Types are
	 * written by their process-wide ids, so the text holds within one session.
	 */
	public static function declarations(program:IrProgram):String {
		var out = new StringBuilder();
		for (object in program.objects) {
			writeName(out, "O", object.name);
			writeName(out, ":", object.base ?? "");
			writeName(out, ":", object.boxedValue ?? "");
			writeName(out, ":", object.inlineEnum ?? "");
			writeName(out, ":", object.optionalComponents ?? "");
			out.append(object.isValue ? "v" : "r");
			for (name in object.interfaces)
				writeName(out, ",", name);
			if (object.nullableResult != null)
				writeType(out, object.nullableResult);
			if (object.nativeLayout != null)
				out.append(ValueText.of(object.nativeLayout));
			for (field in object.fields) {
				writeName(out, ";", field.name);
				out.append(field.nonNull == true ? "!" : "?");
				writeType(out, field.type);
				if (field.nativeLayout != null)
					out.append(ValueText.of(field.nativeLayout));
			}
			for (method in object.methods) {
				writeName(out, ";", method.name);
				writeName(out, "=", method.functionName.name);
			}
		}
		for (entry in program.interfaces) {
			writeName(out, "I", entry.name);
			for (name in entry.bases)
				writeName(out, ",", name);
			for (method in entry.methods) {
				writeName(out, ";", method.name);
				for (type in method.arguments)
					writeType(out, type);
				writeType(out, method.result);
			}
		}
		for (entry in program.enums) {
			writeName(out, "E", entry.name);
			writeName(out, ":", entry.inlineStorage ?? "");
			writeName(out, ":", entry.declaration ?? "");
			out.append(entry.isRecursive == true ? "r" : "f");
			for (enumCase in entry.cases) {
				writeName(out, ";", enumCase.name);
				for (type in enumCase.params)
					writeType(out, type);
			}
		}
		for (native in program.natives) {
			writeName(out, "N", native.name);
			writeName(out, "=", native.library);
			writeName(out, ".", native.symbol);
			for (type in native.arguments)
				writeType(out, type);
			writeType(out, native.result);
		}
		for (native in program.cNatives)
			out.append(ValueText.of(native));
		for (field in program.staticFields) {
			writeName(out, "S", field.name);
			writeType(out, field.type);
		}
		for (fn in program.functions) {
			writeName(out, "F", fn.name);
			// The kinds most functions have take no allocation to write.
			switch fn.kind {
				case Ordinary:
				case SourceLambda:
					out.append("^");
				default:
					out.append(ValueText.of(fn.kind));
			}
			out.append('${(fn.retention : Int)}');
			for (argument in fn.arguments) {
				writeName(out, ";", argument.name);
				writeType(out, argument.type);
			}
			writeType(out, fn.result);
		}
		return out.toString();
	}

	static function writeName(out:StringBuilder, separator:String, name:String):Void {
		out.append(separator);
		out.append(name);
	}

	/** What `WasmScalarAbi` planned of the whole program, which decides how each function's calls and signature are rewritten. */
	public static function plan(abi:WasmScalarAbi):String {
		var out = new StringBuilder();
		for (id => signature in abi.signatures) {
			writeName(out, "S", id.name());
			out.append(signature.mutatesReceiver ? "m" : "-");
			out.append(signature.throwsReceiver ? "t" : "-");
			out.append('${signature.receiverId}');
			for (type in signature.arguments)
				writeType(out, type);
			writeType(out, signature.result);
		}
		for (id in abi.scalarClosures.keys())
			writeName(out, "C", id.name());
		for (id => virtual in abi.scalarVirtuals) {
			writeName(out, "V", id.name());
			for (target in virtual.targets) {
				writeName(out, ";", target.typeName);
				writeName(out, "=", target.clone);
			}
		}
		abi.writeMethodPlan(out);
		return out.toString();
	}

	static function writeType(out:StringBuilder, type:IrType):Void {
		out.append(",");
		out.append('${IrTypeIds.id(type)}');
	}
}
