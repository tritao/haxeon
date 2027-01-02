package editor.lsp;

import compiler.CodegenCompiler;
import compiler.CompilerBase;
import compiler.NullSafetyRule;
import compiler.NullSafetyRule.NullSafetyMode;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmLinearBackend.Wasm32OnlyBackendRegistry;
import compiler.compilation.WasmArtifact;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiskFiles;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.SourceAnchor;
import compiler.core.StdlibNames;
import compiler.core.WasmHostFfi;
import compiler.ffi.hxi.HxiInterfaceOrder;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBody;
import compiler.ir.IrText;
import compiler.service.LanguageService;
import std.bytes.Bytes;
import std.json.JsonValue;

/**
 * WebAssembly entry point for running the Haxeon LSP and Wasm compiler inside a browser Web Worker.
 *
 * All `@:expose` functions exchange data through scalar C-ABI calls (`Int`) against module-owned
 * input/output `Bytes` buffers, so the same host bridge works on both `wasm32` and `wasm-gc`.
 */
class WebLspMain {
	static var inputBytes:Bytes = Bytes.alloc(0);
	static var outputBytes:Bytes = Bytes.alloc(0);
	static var stdlibPath:String = "/stdlib";
	static var protocol:Null<LspProtocol> = null;
	static var runnerCompiler:Null<CodegenCompiler> = null;
	static var runnerTarget:String = "";
	static var runnerFilesKey:String = "";
	static var lastIrText:String = "";
	static var uiSdk:Null<UiSdk> = null;

	static function main():Void {}

	/** Allocates the input transfer buffer to `length` bytes. */
	@:expose public static function inputBegin(length:Int):Void {
		if (length < 0)
			length = 0;
		inputBytes = Bytes.alloc(length);
	}

	/** Writes one little-endian 32-bit word into the input buffer at `offset`. */
	@:expose public static function inputWriteInt32(offset:Int, value:Int):Void {
		inputBytes.setInt32(offset, value);
	}

	/** Writes one byte into the input buffer at `offset`. */
	@:expose public static function inputWriteByte(offset:Int, value:Int):Void {
		inputBytes.set(offset, value & 0xff);
	}

	/** Byte length of the latest output buffer. */
	@:expose public static function outputLength():Int {
		return outputBytes.length;
	}

	/** Reads one little-endian 32-bit word from the output buffer at `offset`. */
	@:expose public static function outputReadInt32(offset:Int):Int {
		return outputBytes.getInt32(offset);
	}

	/** Reads one unsigned byte from the output buffer at `offset`. */
	@:expose public static function outputReadByte(offset:Int):Int {
		return outputBytes.get(offset);
	}

	/**
	 * Unpacks a binary file archive from `inputBytes` into the in-memory filesystem:
	 * `[count:u32, (pathLen:u32, pathUtf8, dataLen:u32, dataBytes)*]`.
	 * Returns the number of files written, or `-1` on error (error text in output).
	 */
	@:expose public static function loadArchive():Int {
		try {
			var pos = 0;
			if (inputBytes.length < 4) {
				setOutputText("Archive too short");
				return -1;
			}
			var count = inputBytes.getInt32(pos);
			pos += 4;
			for (_ in 0...count) {
				if (pos + 4 > inputBytes.length) {
					setOutputText("Truncated archive path length");
					return -1;
				}
				var pathLen = inputBytes.getInt32(pos);
				pos += 4;
				if (pos + pathLen + 4 > inputBytes.length) {
					setOutputText("Truncated archive path");
					return -1;
				}
				var path = inputBytes.getString(pos, pathLen);
				pos += pathLen;
				var dataLen = inputBytes.getInt32(pos);
				pos += 4;
				if (pos + dataLen > inputBytes.length) {
					setOutputText('Truncated archive data for $path');
					return -1;
				}
				ensureDirectory(Paths.directory(path));
				DiskFiles.writeBytes(path, inputBytes.sub(pos, dataLen));
				pos += dataLen;
			}
			outputBytes = Bytes.alloc(0);
			return count;
		} catch (error:Exception) {
			setOutputText('$error');
			return -1;
		}
	}

	/**
	 * Reads the UI SDK's `config.json` (path UTF-8 in `inputBytes`) once `loadArchive` has unpacked it: from the next
	 * `init`, the language server answers with its packages, and `compileWasm` compiles a `"ui": true` program against
	 * them. Returns `0`, or `-1` on error.
	 */
	@:expose public static function enableUi():Int {
		try {
			uiSdk = UiSdk.load(inputBytes.toString());
			runnerCompiler = null;
			outputBytes = Bytes.alloc(0);
			return 0;
		} catch (error:Exception) {
			setOutputText('$error');
			return -1;
		}
	}

	/**
	 * Writes one file into the in-memory filesystem from `inputBytes`:
	 * `[pathLen:u32, pathUtf8, contentBytes...]`.
	 */
	@:expose public static function writeFile():Int {
		try {
			if (inputBytes.length < 4) {
				setOutputText("writeFile buffer too short");
				return -1;
			}
			var pathLen = inputBytes.getInt32(0);
			if (4 + pathLen > inputBytes.length) {
				setOutputText("writeFile path truncated");
				return -1;
			}
			var path = inputBytes.getString(4, pathLen);
			var data = inputBytes.sub(4 + pathLen, inputBytes.length - (4 + pathLen));
			ensureDirectory(Paths.directory(path));
			DiskFiles.writeBytes(path, data);
			outputBytes = Bytes.alloc(0);
			return 0;
		} catch (error:Exception) {
			setOutputText('$error');
			return -1;
		}
	}

	/**
	 * Reads one file from the in-memory filesystem (path UTF-8 in `inputBytes`, restricted to
	 * `stdlibPath` or `/workspace/`). Writes its bytes into `outputBytes` and returns `0`, or `-1`.
	 */
	@:expose public static function readFile():Int {
		try {
			var path = Paths.normalize(inputBytes.toString());
			var allowed = path.startsWith(stdlibPath + "/")
				|| path.startsWith("/workspace/")
				|| path.startsWith("/ui-sdk/");
			if (!allowed) {
				setOutputText('Path not accessible: $path');
				return -1;
			}
			if (!DiskFiles.exists(path) || DiskFiles.isDirectory(path)) {
				setOutputText('File not found: $path');
				return -1;
			}
			outputBytes = DiskFiles.readBytes(path);
			return 0;
		} catch (error:Exception) {
			setOutputText('$error');
			return -1;
		}
	}

	/**
	 * Deletes one file from the in-memory filesystem (path UTF-8 in `inputBytes`).
	 * Returns `0` on success (or if already absent), `-1` on error.
	 */
	@:expose public static function removeFile():Int {
		try {
			var path = inputBytes.toString();
			if (!path.isEmpty() && DiskFiles.exists(path) && !DiskFiles.isDirectory(path))
				DiskFiles.deleteFile(path);
			runnerCompiler = null;
			runnerFilesKey = "";
			outputBytes = Bytes.alloc(0);
			return 0;
		} catch (error:Exception) {
			setOutputText('$error');
			return -1;
		}
	}

	/**
	 * Writes the formatted user-module IR from the most recent successful `compileWasm` call
	 * into `outputBytes` and returns its byte length.
	 */
	@:expose public static function lastIr():Int {
		setOutputText(lastIrText);
		return outputBytes.length;
	}

	/**
	 * Initializes the LSP session using the stdlib path in `inputBytes` (default `"/stdlib"`).
	 * Returns `0` on success, `-1` on error.
	 */
	@:expose public static function init():Int {
		try {
			var requested = inputBytes.length > 0 ? inputBytes.toString() : "/stdlib";
			if (!requested.isEmpty())
				stdlibPath = requested;
			runnerCompiler = null;
			runnerTarget = "";
			runnerFilesKey = "";
			lastIrText = "";
			protocol = createProtocol();
			outputBytes = Bytes.alloc(0);
			return 0;
		} catch (error:Exception) {
			setOutputText('$error');
			return -1;
		}
	}

	/**
	 * Handles one JSON-RPC LSP message from `inputBytes` and writes a JSON array of response
	 * JSON strings to `outputBytes`. Returns the number of responses, or `-1` on fatal error.
	 */
	@:expose public static function handleLsp():Int {
		try {
			var active = protocol;
			if (active == null) {
				active = createProtocol();
				protocol = active;
			}
			var request = inputBytes.toString();
			var responses = active.handle(request);
			setOutputText(JsonText.writer().strings(responses).toString());
			return responses.length;
		} catch (error:Exception) {
			setOutputText('$error');
			return -1;
		}
	}

	/**
	 * Compiles a playground program to WebAssembly (`wasm32` by default) from JSON in `inputBytes`:
	 * `{ "entry": "Main", "target": "wasm32", "files": [{ "path": "Main.hx", "text": "..." }] }`. With `"ui": true` (after
	 * `enableUi`) the program is a browser app: it runs beside the UI's native host, sharing its memory.
	 *
	 * Return codes:
	 * - `0`: success; `outputBytes` holds the compiled `.wasm` binary.
	 * - `1`: compile error; `outputBytes` holds UTF-8 JSON `{ "diagnostics": [...] }`.
	 * - `2`: unexpected error; `outputBytes` holds UTF-8 error text.
	 */
	@:expose public static function compileWasm():Int {
		try {
			var spec = JsonValues.parse(inputBytes.toString());
			var entryRaw = specText(spec, "entry");
			var targetRaw = specText(spec, "target");
			var nsRaw = specText(spec, "nullSafety");
			var werrorRaw = specFlag(spec, "warningsAsErrors");
			var entry:String = entryRaw ?? "Main";
			var targetName:String = targetRaw ?? "wasm32";
			var werror:Bool = werrorRaw;
			var nsMode = NullSafetyMode.parse(nsRaw ?? "strict") ?? Strict;
			var rawFiles = JsonValues.present(spec.field("files")),
				files = rawFiles == null ? null : JsonValues.items(rawFiles);
			var uiRaw = specFlag(spec, "ui");
			var ui = uiRaw ? uiSdk : null;
			if (uiRaw && ui == null) {
				setOutputText("The UI SDK is not loaded");
				return 2;
			}
			var target:BackendTarget = targetName == "wasm-gc" ? WasmGc : Wasm32;
			if (target == WasmGc) {
				setOutputText("Target wasm-gc is disabled in this web LSP build");
				return 2;
			}

			var filePaths:Array<String> = [];
			var userPathMap:Map<String, Bool> = [];
			if (files != null) {
				for (item in files) {
					var path = specText(item, "path");
					if (path != null) {
						filePaths.push(path);
						userPathMap.set(path, true);
						userPathMap.set(Paths.normalize(path), true);
					}
				}
			}
			filePaths.sort((a, b) -> a < b ? -1 : (a > b ? 1 : 0));
			var filesKey = (ui == null ? "" : "ui|") + filePaths.join("|");

			var compiler = runnerCompiler;
			if (compiler == null || runnerTarget != targetName || runnerFilesKey != filesKey) {
				var defines = BackendTargets.defines(targetName);
				// The stored base holds no UI package, so a UI program's compiler starts from the sources.
				var stored = ui == null ? compiler.service.BuildCacheLoader.load(stdlibPath, defines, null, "off",
					"/unit-cache") : null;
				if (stored != null) {
					try {
						compiler = new CodegenCompiler(stdlibPath, Wasm32OnlyBackendRegistry.instance, null, null,
							stored);
					} catch (_:compiler.query.QueryStore.StoreUnreadable) {
						compiler = new CodegenCompiler(stdlibPath, Wasm32OnlyBackendRegistry.instance);
					}
				} else {
					compiler = new CodegenCompiler(stdlibPath, Wasm32OnlyBackendRegistry.instance);
				}
				compiler.developmentMetadata = false;
				compiler.configure(targetName, targetName, defines);
				configureWasmHostFfi(compiler, target, ui);
				if (ui != null) {
					for (entry in ui.packages)
						compiler.addSourceRoot(entry.root, true);
					compiler.options = compiler.options.withSourcePackages(ui.packages)
						.withEscapingClosures(["/workspace/src"]);
				}
				runnerCompiler = compiler;
				runnerTarget = targetName;
				runnerFilesKey = filesKey;
			}
			var nsRules = nsMode == Strict ? [] : [new NullSafetyRule("", nsMode, true)];
			compiler.options = compiler.options.withNullSafety(nsRules).withWarningsAsErrors(werror);
			var exports = ui == null ? [] : [
				"haxeon.platform.app.BrowserHost.tick",
				"haxeon.platform.app.BrowserHost.wakeDelay",
				"haxeon.platform.app.BrowserHost.frameCount"
			];
			compiler.setExportedFunctions(exports);
			// A preview's wait is its compile: inlining triples a cold one in the browser.
			if (ui != null)
				compiler.options = compiler.options.withInlining(false);
			compiler.backendOptions = {
				target: target,
				debugNames: true,
				developmentMetadata: false,
				wasmHostStacks: false,
				standardLibrary: stdlibPath,
				importMemory: ui != null,
				memoryContract: ui?.memoryContract,
				exports: exports
			};
			if (files != null) {
				for (item in files) {
					var path = specText(item, "path");
					var text = specText(item, "text");
					if (path != null && text != null)
						compiler.update(path, text, null, ui == null ? null : '/workspace/src/$path');
				}
			}
			var result = compiler.compile(entry, null, false);
			if (werror) {
				var warns = compiler.warnings(result.moduleNames)
					.filter(warning -> isUserPath(warning.span.file.path, userPathMap));
				if (warns.length > 0)
					throw new CompileError(warns[0], warns.slice(1));
			}
			lastIrText = formatUserIr(result.ir, userPathMap);
			outputBytes = WasmArtifact.of(result.artifact).bytes;
			return 0;
		} catch (error:CompileError) {
			var out = JsonText.writer().beginObject().name("diagnostics").beginArray();
			for (d in error.diagnostics) {
				var lineCol = d.span.file.lineColumnAt(d.span.start);
				out.beginObject().name("file").string(d.span.file.path).name("line").int(lineCol.line).name("column")
					.int(lineCol.column).name("code").string('${d.code}').name("severity")
					.string(d.severity == Warning ? "warning" : "error").name("message").string(d.message).endObject();
			}
			setOutputText(out.endArray().endObject().toString());
			return 1;
		} catch (error:Exception) {
			setOutputText('$error');
			return 2;
		}
	}

	/** The string in field `name` of `spec`, null when left out; anything else there fails the compile. */
	static function specText(spec:JsonValue, name:String):Null<String> {
		var value = JsonValues.present(spec.field(name));
		if (value == null)
			return null;
		var text = value.asText();
		if (text == null)
			throw new Exception(JsonValues.mismatch(value, "String"));
		return text;
	}

	/** Whether field `name` of `spec` is on: `true` or a number but zero. Anything else but `false` there fails the compile. */
	static function specFlag(spec:JsonValue, name:String):Bool {
		var value = JsonValues.present(spec.field(name));
		return switch value {
			case null: false;
			case Bool(flag): flag;
			case Integer(whole): whole != 0;
			case Number(number): number != 0;
			case _: throw new Exception(JsonValues.mismatch(value, "bool"));
		}
	}

	static function bodySourcePath(body:IrBody):Null<String> {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var pos = body.position(row);
				if (pos.located()) {
					var path = SourceAnchor.at(pos.anchor()).path;
					if (!path.isEmpty())
						return path;
				}
				row = body.nextRow(row);
			}
		}
		return null;
	}

	static function isUserPath(path:Null<String>, userPaths:Map<String, Bool>):Bool {
		if (path == null || path.isEmpty())
			return false;
		if (userPaths.exists(path) || userPaths.exists(Paths.normalize(path)))
			return true;
		var norm = Paths.normalize(path);
		if (norm.startsWith("/ui-sdk/"))
			return false;
		return !norm.startsWith(stdlibPath + "/") && norm != stdlibPath
			&& !norm.startsWith("<");
	}

	static function formatUserIr(program:IrProgram, userPaths:Map<String, Bool>):String {
		var userBodies:Array<IrBody> = [];
		var userFnNames:Map<String, Bool> = [];
		var userOwnerPrefixes:Map<String, Bool> = [];
		for (fn in program.functions) {
			var keepKind = switch fn.kind {
				case Ordinary | SourceLambda: true;
				default: false;
			};
			if (!keepKind || fn.name.contains("$"))
				continue;
			var srcPath = bodySourcePath(fn.body);
			if (!isUserPath(srcPath, userPaths))
				continue;
			userBodies.push(fn.body);
			userFnNames.set(fn.name, true);
			var dot = fn.name.findLast(".");
			if (dot != null)
				userOwnerPrefixes.set(fn.name.slice(fn.name.startIndex(), dot), true);
		}
		var userObjects:Array<IrObject> = [];
		for (obj in program.objects) {
			if (obj.name.contains("$"))
				continue;
			var isUser = userOwnerPrefixes.exists(obj.name);
			if (!isUser) {
				for (m in obj.methods) {
					if (userFnNames.exists(m.functionName.name)) {
						isUser = true;
						break;
					}
				}
			}
			if (!isUser && obj.isValue && !obj.name.contains("."))
				isUser = true;
			if (isUser)
				userObjects.push(obj);
		}
		if (userObjects.length == 0 && userBodies.length == 0)
			return "; (no user IR functions emitted)\n";
		var text = "; Optimized Haxeon SSA IR (user types & functions)\n\n"
			+ IrText.printModule(userObjects, userBodies);
		if (text.byteLength() > 24000) {
			var cut = text.startIndex(), end = text.endIndex(), count = 0;
			while (count < 24000 && cut.isBefore(end)) {
				cut = text.indexAfter(cut);
				count++;
			}
			text = text.slice(text.startIndex(), cut) + "\n; ... truncated ...\n";
		}
		return text;
	}

	static function createProtocol():LspProtocol {
		var created = new LspProtocol(stdlibPath,
			() -> new LanguageService(stdlibPath, null, true, "off", "/unit-cache"), false);
		var ui = uiSdk;
		if (ui != null)
			created.project.providedConfigurations.push(ui.configuration());
		return created;
	}

	static function configureWasmHostFfi(compiler:CompilerBase, target:BackendTarget, ui:Null<UiSdk>):Void {
		var interfaces:Array<{path:String, text:String}> = [];
		var projections:Array<{path:String, text:String}> = [];
		if (ui != null) {
			for (source in ui.interfaces)
				interfaces.push(source);
			for (source in ui.projections)
				projections.push(source);
		}
		var hostHxi = Paths.join([stdlibPath, "runtime/wasm/HaxeonHost.hxi"]);
		var hostMap = Paths.join([stdlibPath, "runtime/wasm/HaxeonHost.hxmap"]);
		if (DiskFiles.exists(hostHxi))
			interfaces.push({path: hostHxi, text: DiskFiles.readText(hostHxi)});
		if (DiskFiles.exists(hostMap))
			projections.push({path: hostMap, text: DiskFiles.readText(hostMap)});
		for (file in WasmHostFfi.hostInterfaceFiles()) {
			var full = Paths.join([stdlibPath, "runtime/wasm/" + file]);
			if (!DiskFiles.exists(full))
				continue;
			if (file.endsWith(".hxi"))
				interfaces.push({path: full, text: DiskFiles.readText(full)});
			else
				projections.push({path: full, text: DiskFiles.readText(full)});
		}
		for (source in projections)
			compiler.addFfiProjection(source.path, source.text);
		for (source in HxiInterfaceOrder.dependenciesFirst(interfaces))
			compiler.addFfiInterface(source.path, source.text);
		compiler.addHostModule(StdlibNames.WASM_UNCAUGHT);
		if (target == Wasm32)
			compiler.addHostModule(StdlibNames.WASM_HOST_ERROR);
	}

	static function setOutputText(text:String):Void {
		outputBytes = Bytes.ofString(text);
	}

	static function ensureDirectory(dir:String):Void {
		if (dir == null || dir.isEmpty() || dir == "/")
			return;
		var normalized = Paths.normalize(dir);
		if (DiskFiles.exists(normalized))
			return;
		var parent = Paths.directory(normalized);
		if (parent != normalized && !parent.isEmpty())
			ensureDirectory(parent);
		if (!DiskFiles.exists(normalized))
			DiskFiles.createDirectory(normalized);
	}
}
