import LspModels.OutputLine;
import LspModels.OutputLineKind;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.text.Numbers;

/** The page copies the message before returning to the guest. */
function send(message:String):Void {
	#if wasm
	PlaygroundHost.playground_send(std.bytes.Bytes.ofString(message));
	#end
}

/** The JSON the playground and its page exchange: what it asks the page for, and what it reads from the answers. */
struct RunOutcome {
	public final ok:Bool;
	/** Whether the program is a UI one, now running in the preview. */
	public final preview:Bool;
	/** Empty when the compile produced none. */
	public final ir:String;
	public final status:String;
	public final lines:Array<OutputLine>;
	public final wasmBytes:Int;
	public final wasmGzipBytes:Int;
}

/** One inbound message, or null for anything that is not a JSON object. */
function parse(raw:String):Null<JsonObject>
	return switch Json.parse(raw) {
		case Ok(v): v.asObject();
		case Err(_): null;
	};

/** A compile of `files` from `entry`: `type` is `run`, or `warm` for the IR alone. */
function compileMessage(type:String, entry:String, nullSafety:String, warningsAsErrors:Bool, files:JsonValue,
		auto:Bool = false, runSeq:Int = 0):JsonValue
	return message(type, [
		JsonField("entry", Text(entry)),
		JsonField("nullSafety", Text(nullSafety)),
		JsonField("warningsAsErrors", Bool(warningsAsErrors)),
		JsonField("auto", Bool(auto)),
		JsonField("runSeq", Integer(runSeq)),
		JsonField("files", files)
	]);

function configMessage(nullSafety:String, warningsAsErrors:Bool, files:JsonValue):JsonValue
	return message("setConfig", [
		JsonField("nullSafety", Text(nullSafety)),
		JsonField("warningsAsErrors", Bool(warningsAsErrors)),
		JsonField("files", files)
	]);

function syncFilesMessage(files:JsonValue):JsonValue
	return message("syncFiles", [JsonField("files", files)]);

function openFullMessage(sampleId:String, files:JsonValue):JsonValue
	return message("openFull", [JsonField("sampleId", Text(sampleId)), JsonField("files", files)]);

function copyCodeMessage(text:String, label:String = "code"):JsonValue
	return message("copyCode", [JsonField("text", Text(text)), JsonField("label", Text(label))]);

function downloadWasmMessage(filename:String):JsonValue
	return message("downloadWasm", [JsonField("filename", Text(filename))]);

function formatByteSize(bytes:Int):String {
	if (bytes <= 0)
		return "0 B";
	if (bytes < 1024)
		return '$bytes B';
	final kib = bytes / 1024.0;
	if (kib < 1024.0) {
		final label = kib >= 100.0 ? '${Math.round(kib)}' : Numbers.fixed(kib, 1);
		return '$label KiB';
	}
	final mib = kib / 1024.0;
	return '${Numbers.fixed(mib, 1)} MiB';
}

function readFileMessage(uri:String, line:Int, character:Int):JsonValue
	return message("readFile", [
		JsonField("uri", Text(uri)),
		JsonField("line", Integer(line)),
		JsonField("character", Integer(character))
	]);

/** Reads a `runResult`: its status line and the lines of the Output panel. */
function runOutcome(msg:JsonObject):RunOutcome {
	final ok = msg.bool("ok") ?? false;
	final compileMs = msg.int("compileMs") ?? 0;
	final runMs = msg.int("runMs") ?? 0;
	final lines:Array<OutputLine> = [];
	var status = "Compile / run failed";
	if (ok) {
		status = 'Ran in ${runMs} ms (compiled in ${compileMs} ms)';
		final stdout = msg.array("stdout");
		if (stdout != null) {
			for (item in stdout)
				lines.push(OutputLine(Stdout, item.asText() ?? ""));
		}
		final stderr = msg.array("stderr");
		if (stderr != null) {
			for (item in stderr)
				lines.push(OutputLine(Stderr, item.asText() ?? ""));
		}
		if (lines.length == 0)
			lines.push(OutputLine(System, "(program exited with no output)"));
		lines.push(OutputLine(System, '--- compiled wasm32 in ${compileMs} ms, executed in ${runMs} ms ---'));
	} else {
		final diags = msg.array("diagnostics");
		if (diags != null && diags.length > 0) {
			for (item in diags) {
				final d = item.asObject();
				if (d == null)
					continue;
				final file = d.string("file") ?? "Main.hx";
				final line = d.int("line") ?? 1;
				final col = d.int("column") ?? 1;
				final code = d.string("code") ?? "";
				final text = d.string("message") ?? "";
				lines.push(OutputLine(Stderr, '$file:$line:$col: $code: $text'));
			}
		} else {
			lines.push(OutputLine(Stderr, msg.string("error") ?? "Compilation failed"));
		}
	}
	return RunOutcome(ok, ok && (msg.bool("preview") ?? false), msg.string("ir") ?? "", status, lines,
		msg.int("wasmBytes") ?? 0, msg.int("wasmGzipBytes") ?? 0);
}

function message(type:String, fields:Array<JsonField>):JsonValue {
	fields.unshift(JsonField("type", Text(type)));
	return Object(JsonObject.of(fields));
}
