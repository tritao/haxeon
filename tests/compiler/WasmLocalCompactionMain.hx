import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmOptimizer;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;

/**
 * Local compaction preserves live values, keeps trapping computations, and keeps a value on the stack only across
 * instructions that leave the stack as they found it.
 */
class WasmLocalCompactionMain {
	/** Compacts `body`, whose only callee (function 0, `main`) takes and returns one i32. */
	static function compactBody(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int)
		return WasmOptimizer.compactLocals(body, locals, parameters,
			_ -> ({parameters: [I32], results: [I32]}:WasmFunctionType));

	static function main():Void {
		var locals:Array<WasmLocal> = [{type: I32}, {type: I32}, {type: I32}],
			body:Array<WasmInstruction> = [
				I32Const(5), LocalSet(1), LocalGet(1), LocalGet(0), I32Add, LocalSet(3),
				I32Const(123), LocalSet(2), LocalGet(3), LocalGet(3), I32Add, Return
			],
			trapBody:Array<WasmInstruction> = [I32Const(0), I32Const(0), I32DivS, LocalSet(2), I32Const(42), Return],
			compact = compactBody(body, locals, 1),
			compactTrap = compactBody(trapBody, locals, 0),
			module = new WasmModule("local-compaction");
		if (compact.locals.length != 1 || compactTrap.locals.length != 0)
			throw "Unused local slots were not removed";
		// The unread division can still trap, so it stays, its result dropped.
		if (!Lambda.exists(compactTrap.body, instruction -> instruction.match(I32DivS)))
			throw "A trapping computation was removed";
		var mainType:WasmFunctionType = {parameters: [I32], results: [I32]},
			trapType:WasmFunctionType = {parameters: [], results: [I32]},
			pairType:WasmFunctionType = {parameters: [I32, I32], results: [I32]},
			exceptionBody:Array<WasmInstruction> = [
				I32Const(17), LocalSet(0), Try(null), I32Const(9), Throw(0), Catch(0), LocalSet(1),
				LocalGet(0), LocalGet(1), I32Add, Return, End, I32Const(-1), Return
			],
			pairBody:Array<WasmInstruction> = [
				I32Const(4), LocalSet(2), LocalGet(2), LocalGet(0), I32Add, LocalSet(4),
				I32Const(100), LocalSet(3), LocalGet(4), LocalGet(1), I32Sub, Return
			],
			referenceLocals:Array<WasmLocal> = [
				{
					type: Ref({nullable: true, heap: Any})
				},
				{type: I32}
			],
			referenceBody:Array<WasmInstruction> = [
				I32Const(9),
				LocalSet(1),
				RefNull(Any),
				LocalSet(0),
				LocalGet(0),
				RefIsNull,
				Return
			],
			exception = compactBody(exceptionBody, locals, 0),
			pair = compactBody(pairBody, locals, 2),
			reference = compactBody(referenceBody, referenceLocals, 0),
			// Local 2 is written once and read once with a stack-balanced call and add between: it stays on the stack.
			// Local 3's read comes while a value pushed after its write is still on the stack, so it stays a local.
			acrossBody:Array<WasmInstruction> = [
				LocalGet(0), I32Const(3), I32Mul, LocalSet(2),
				LocalGet(0), Call(0), LocalGet(0), I32Add, LocalSet(1),
				LocalGet(2), LocalGet(1), I32Sub, LocalSet(3),
				LocalGet(1), LocalGet(3), I32Add, Return
			],
			across = compactBody(acrossBody, locals, 1),
			// Local 1 is read with another value above it, so its constant product moves down to the read. Local 2 reads
			// the parameter, which is written before local 2's read, so it stays.
			sinkBody:Array<WasmInstruction> = [
				I32Const(6), I32Const(7), I32Mul, LocalSet(1),
				LocalGet(0), I32Const(7), I32Add, LocalSet(2),
				LocalGet(0), I32Const(100), I32Add, LocalSet(0),
				LocalGet(0), LocalGet(1), I32Sub, LocalGet(2), I32Add, Return
			],
			sink = compactBody(sinkBody, locals, 1);
		if (sink.locals.length != 1)
			throw 'Expected one computation sunk to its read and one kept: ${sink.body}';
		// Coalescing: locals 1 and 2 are read twice each, so they stay locals, but 1 is dead once 2 is written.
		var sharedBody:Array<WasmInstruction> = [
			LocalGet(0), I32Const(1), I32Add, LocalSet(1),
			LocalGet(1), LocalGet(1), I32Mul, LocalSet(2),
			LocalGet(2), LocalGet(2), I32Add, Return
		],
			shared = compactBody(sharedBody, locals, 1),
			// Local 1 is read early in every pass of the loop and written only before it, so only the back edge keeps it live
			// where local 4 is written. Local 3, the accumulator, starts at its zero.
			loopBody:Array<WasmInstruction> = [
				LocalGet(0), LocalSet(2),
				LocalGet(0), I32Const(7), I32Add, LocalSet(1),
				Loop(null),
				LocalGet(3), LocalGet(1), I32Add, LocalSet(3),
				LocalGet(3), LocalGet(1), I32Add, LocalSet(3),
				LocalGet(2), I32Const(3), I32Mul, LocalSet(4),
				LocalGet(3), LocalGet(4), I32Add, LocalSet(3),
				LocalGet(3), LocalGet(4), I32Add, LocalSet(3),
				LocalGet(2), I32Const(1), I32Sub, LocalSet(2),
				LocalGet(2), BrIf(0),
				End,
				LocalGet(3), Return
			],
			loop = compactBody(loopBody, locals.concat([{type: I32}]), 1),
			// Local 1 is read only by the handler, so it is live across the try body, where local 2 is written.
			handlerBody:Array<WasmInstruction> = [
				LocalGet(0), I32Const(10), I32Add, LocalSet(1),
				Try(null),
				LocalGet(0), I32Const(3), I32Mul, LocalSet(2),
				LocalGet(2), LocalGet(2), I32Add, Drop,
				LocalGet(2), Throw(0),
				Catch(0),
				LocalGet(1), I32Add, LocalGet(1), I32Add, Return,
				End,
				I32Const(-1), Return
			],
			handler = compactBody(handlerBody, locals, 1);
		if (shared.locals.length != 1)
			throw 'Locals never live at once did not share a slot: ${shared.body}';
		if (loop.locals.length != 4 || handler.locals.length != 2)
			throw 'Locals live at once shared a slot: ${loop.body} ${handler.body}';
		if (across.locals.length != 2)
			throw 'Expected one local forwarded and one kept: ${across.body}';
		module.addFunction(new WasmFunction("main", mainType, compact.locals, compact.body));
		module.addFunction(new WasmFunction("trap", trapType, compactTrap.locals, compactTrap.body));
		module.exceptionTagType = module.typeIndex({parameters: [I32], results: []});
		module.addFunction(new WasmFunction("exception", trapType, exception.locals, exception.body));
		module.addFunction(new WasmFunction("pair", pairType, pair.locals, pair.body));
		module.addFunction(new WasmFunction("reference", trapType, reference.locals, reference.body));
		module.exports.push({name: "main", functionIndex: 0});
		module.exports.push({name: "trap", functionIndex: 1});
		module.exports.push({name: "exception", functionIndex: 2});
		module.exports.push({name: "pair", functionIndex: 3});
		module.addFunction(new WasmFunction("across", mainType, across.locals, across.body));
		module.exports.push({name: "reference", functionIndex: 4});
		module.exports.push({name: "across", functionIndex: 5});
		module.addFunction(new WasmFunction("sink", mainType, sink.locals, sink.body));
		module.exports.push({name: "sink", functionIndex: 6});
		module.addFunction(new WasmFunction("shared", mainType, shared.locals, shared.body));
		module.addFunction(new WasmFunction("loop", mainType, loop.locals, loop.body));
		module.addFunction(new WasmFunction("handler", mainType, handler.locals, handler.body));
		module.exports.push({name: "shared", functionIndex: 7});
		module.exports.push({name: "loop", functionIndex: 8});
		module.exports.push({name: "handler", functionIndex: 9});
		var root = Sys.getEnv("TMPDIR");
		if (root == null || root == "")
			throw "TMPDIR is required";
		var temp = new sys.io.Process("mktemp", ["-d", root + "/wasm-gc-locals.XXXXXX"]),
			dir = StringTools.trim(temp.stdout.readAll().toString()),
			status = temp.exitCode();
		temp.close();
		if (status != 0 || dir == "")
			throw "Cannot create Wasm local test directory";
		var path = dir + "/module.wasm";
		try {
			sys.io.File.saveBytes(path, WasmEncoder.encode(module));
			var js =
				'let e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;for(let x of [-7,0,4])if(e.main(x)!==(x+5)*2)throw Error("local value changed");if(e.exception()!==26||e.pair(20,3)!==21||e.reference()!==1)throw Error("local changed across exception, parameters or reference");for(let x of [-2,0,5])if(e.across(x)!==x*3)throw Error("value kept on the stack changed: "+e.across(x));for(let x of [-3,0,9])if(e.sink(x)!==2*x+65)throw Error("sunk value changed: "+e.sink(x));for(let x of [1,3,5])if(e.shared(x)!==2*(x+1)*(x+1)||e.loop(x)!==2*(x+7)*x+3*x*(x+1)||e.handler(x)!==5*x+20)throw Error("coalesced locals changed a value: "+[e.shared(x),e.loop(x),e.handler(x)]);let trapped=false;try{e.trap()}catch(e){if(e instanceof WebAssembly.RuntimeError)trapped=true;else throw e}if(!trapped)throw Error("trap removed")';
			if (Sys.command("node", ["-e", js, path]) != 0)
				throw "Compacted Wasm changed behavior";
		} catch (error:Dynamic) {
			if (sys.FileSystem.exists(path))
				sys.FileSystem.deleteFile(path);
			sys.FileSystem.deleteDirectory(dir);
			throw error;
		}
		sys.FileSystem.deleteFile(path);
		sys.FileSystem.deleteDirectory(dir);
		Sys.println("PASS: Wasm local compaction preserves values and traps");
	}
}
