package compiler.backend;

import compiler.backend.BackendTarget;

/**
 * The one reading of a target name (`--target=`, the `target` define). Everything after the boundary that parses it holds the
 * `BackendTarget` and switches on it; nothing downstream compares target strings.
 */
@:nullSafety(Strict)
class BackendTargets {
	/** The target a name selects, or null for a name that is not a backend target. */
	public static function parse(name:Null<String>):Null<BackendTarget>
		return switch name {
			case "hl": HashLink;
			case "hlc": HashLinkC;
			case "wasm32": Wasm32;
			case "wasm64": Wasm64;
			case "wasmgc" | "wasm-gc": WasmGc;
			default: null;
		};

	/** The names a compile can be asked for, for a message that lists them (`wasm64` parses but is not implemented). */
	public static function names():Array<String>
		return ["hl", "wasm32", "wasm-gc"];

	public static function isWasm(target:BackendTarget):Bool
		return switch target {
			case HashLink | HashLinkC: false;
			case Wasm32 | Wasm64 | WasmGc: true;
		};

	/** Whether the target runs on the HashLink runtime, with its types, layouts and natives: the JIT's or C's. */
	public static function isHashLink(target:BackendTarget):Bool
		return switch target {
			case HashLink | HashLinkC: true;
			case Wasm32 | Wasm64 | WasmGc: false;
		};

	/** The defines a compile for the target named `target` sets: `haxeon`, `target=NAME`, and the names Haxe code tests for it. */
	public static function defines(target:String):Array<String> {
		var result = ["haxeon", "target=" + target], backend = parse(target);
		switch backend {
			case Wasm32:
				result.push("wasm");
				result.push("wasm32");
			case Wasm64:
				result.push("wasm");
				result.push("wasm64");
			case WasmGc:
				result.push("wasm");
				result.push("wasmgc");
			case HashLink | HashLinkC:
				// Haxe defines `hlc` when it compiles HashLink to C.
				if (backend == HashLinkC)
					result.push("hlc");
				// Standard Haxe's names for a system target with threads, which HashLink's
				// sys.thread provides: code guarding shared state with `#if target.threaded`
				// must not compile its locks away here.
				result.push("hl");
				result.push("sys");
				result.push("target.sys");
				result.push("target.threaded");
			default:
		}
		return result;
	}
}
