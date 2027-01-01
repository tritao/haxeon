package cli.diagnostics;

import compiler.core.InternalError;
import compiler.core.JsonValues;
import platform.HostFiles;
import runtime.NumberText;
import std.json.JsonValue;
import std.regex.Regex;
import std.text.StringBuilder;

/** An allocation census as the runtime writes it (`std.memory.Collector.writeCensus`). */
typedef CensusFile = {
	/** The bytes allocated between two stack samples. */
	var every:Float;

	var types:Array<{type:String, count:Float, bytes:Float}>;
	var stacks:Array<{frames:Array<String>, samples:Float, bytes:Float}>;
}

/**
 * `haxeon heap allocations FILE [--top N]`: where a program allocates, read from an allocation census. A HashLink program writes
 * one with `std.memory.Collector.startCensus`/`stopCensus`/`writeCensus`; the compiler with HAXEON_COMPILER_ALLOC_CENSUS=FILE, a UI app with
 * the host's `--capture-allocations` (`allocations.json`).
 *
 * The census counts every allocation by type, exactly, and samples the call stack once per `every` allocated bytes. A site is
 * the innermost frame of the program's own code: not the standard library, the runtime or a generated helper, which are the
 * allocator and the container that did the work. A site's bytes are its samples times `every`.
 */
class AllocationReport {
	public static final USAGE = "Usage: haxeon heap allocations FILE [--top N]";

	/** Frames of the library and the runtime, which allocate on behalf of the program's own code. */
	static final LIBRARY_PREFIXES = ["std.", "hl.", "haxe.", "sys.", "Std.", "StringTools.", "Lambda.", "?", "__"];

	/** The compiler's phases, by a class on the stack, outermost first: a census of the compiler is also summed by phase. */
	static final COMPILER_PHASES = [
		{frame: "SemanticAssembly", phase: "semantic"}, {
			frame: "ProgramTyper",
			phase: "typing"
		},
		{frame: "BodyTyper", phase: "typing"}, {frame: "Typer.", phase: "typing"},
		{frame: "IrGenerator", phase: "ir-generation"}, {frame: "IrInliner", phase: "ir-passes"},
		{frame: "IrProgramAssembler", phase: "ir-assembly"}, {frame: "IrVerifier", phase: "ir-verify"},
		{frame: "HlLower", phase: "lowering"}, {frame: "HlModuleAssembler", phase: "hl-assembly"},
		{frame: "BackendAssembly", phase: "backend"}, {frame: "HlWriter", phase: "encode"},
		{frame: "FrontendCompilation", phase: "frontend-other"}
	];

	public static function run(arguments:Array<String>):Int {
		var path:Null<String> = null, top = 15;
		while (arguments.length > 0) {
			var argument = arguments.shift();
			if (argument == null)
				continue;
			switch argument {
				case "--top":
					var raw = arguments.shift();
					var value = raw == null ? null : NumberText.parseIntPrefix(raw);
					if (value == null || value <= 0)
						throw new InternalError("--top requires a positive count");
					top = value;
				case _ if (argument.startsWith("-")):
					throw new InternalError('Unknown heap allocations option "$argument"');
				case _ if (path == null):
					path = argument;
				case _:
					throw new InternalError(USAGE);
			}
		}
		if (path == null)
			throw new InternalError(USAGE);
		if (!HostFiles.exists(path))
			throw new InternalError('No allocation census at $path');
		var census = read(JsonValues.parse(HostFiles.readText(path)));
		print(report(census, top));
		return 0;
	}

	/** The census `value`, a census file's JSON, holds. */
	static function read(value:JsonValue):CensusFile
		return {
			every: number(value, "every"),
			types: [
				for (type in JsonValues.items(value.field("types")))
					{type: text(type, "type"), count: number(type, "count"), bytes: number(type, "bytes")}
			],
			stacks: [
				for (stack in JsonValues.items(value.field("stacks")))
					{
						frames: JsonValues.stringItems(stack.field("frames")),
						samples: number(stack, "samples"),
						bytes: number(stack, "bytes")
					}
			]
		};

	static function number(value:JsonValue, field:String):Float {
		var found = value.field(field), number = found == null ? null : found.asNumber();
		if (number == null)
			throw new InternalError('Allocation census field "$field" must be a number');
		return number;
	}

	static function text(value:JsonValue, field:String):String {
		var found = value.field(field), text = found == null ? null : found.asText();
		if (text == null)
			throw new InternalError('Allocation census field "$field" must be a string');
		return text;
	}

	/** The report on `census`, the census's JSON, with the `top` entries of each ranking. */
	public static function report(census:CensusFile, top:Int):String {
		var every = census.every,
			types = census.types,
			stacks = census.stacks,
			totalBytes = 0.0,
			totalCount = 0.0;
		for (type in types) {
			totalBytes += type.bytes;
			totalCount += type.count;
		}
		var sites:Map<String, {samples:Float, bytes:Float, phases:Map<String, Float>}> = [],
			byPhase:Map<String, Float> = [],
			sampled = 0.0;
		for (stack in stacks) {
			var frames = stack.frames,
				bytes = stack.bytes,
				phase = phaseOf(frames),
				site = siteOf(frames),
				entry = sites.get(site);
			if (entry == null)
				sites.set(site, entry = {samples: 0, bytes: 0, phases: []});
			entry.samples += stack.samples;
			entry.bytes += bytes;
			entry.phases.set(phase, (entry.phases.get(phase) ?? 0) + bytes);
			byPhase.set(phase, (byPhase.get(phase) ?? 0) + bytes);
			sampled += bytes;
		}
		if (sampled == 0)
			sampled = 1;
		var siteRows = [for (site => entry in sites) {site: site, entry: entry}],
			compiler = [for (phase in byPhase.keys()) phase].filter(phase -> phase != "other").length > 0,
			out = new StringBuilder();
		out.append('total: ${grouped(totalCount)} allocations, ${fixed(totalBytes / (1 << 30), 2)} GiB; '
			+ 'stack sample every ${grouped(every)} bytes; ${stacks.length} distinct stacks\n');

		out.append("\n== top sites by sampled bytes (share of the sampled bytes) ==\n");
		siteRows.sort((a, b) -> std.Comparison.compare(b.entry.bytes, a.entry.bytes));
		for (row in siteRows.slice(0, top))
			out.append('${percent(row.entry.bytes, sampled)}  ${mebibytes(row.entry.bytes)} MiB  '
				+ '${grouped(row.entry.samples).padStart(9, " ")} samples  ${phaseColumn(row.entry.phases, compiler)}'
				+ '${shortName(row.site)}\n');

		out.append("\n== top sites by samples (stacks are sampled by bytes: the same ranking by hits) ==\n");
		siteRows.sort((a, b) -> std.Comparison.compare(b.entry.samples, a.entry.samples));
		for (row in siteRows.slice(0, top))
			out.append('${grouped(row.entry.samples).padStart(9, " ")}  ${phaseColumn(row.entry.phases, compiler)}'
				+ '${shortName(row.site)}\n');

		out.append("\n== exact counts by type ==\n");
		var byCount = types.copy();
		byCount.sort((a, b) -> std.Comparison.compare(b.count, a.count));
		for (type in byCount.slice(0, top))
			out.append('${percent(type.count, totalCount)}  ${grouped(type.count).padStart(13, " ")}  '
				+ '${mebibytes(type.bytes)} MiB  ${type.type}\n');

		out.append("\n== exact bytes by type ==\n");
		var byBytes = types.copy();
		byBytes.sort((a, b) -> std.Comparison.compare(b.bytes, a.bytes));
		for (type in byBytes.slice(0, top))
			out.append('${percent(type.bytes, totalBytes)}  ${mebibytes(type.bytes)} MiB  '
				+ '${grouped(type.count).padStart(13, " ")}  ${type.type}\n');

		if (compiler) {
			out.append("\n== sampled bytes by compiler phase ==\n");
			var phases = [for (phase => bytes in byPhase) {phase: phase, bytes: bytes}];
			phases.sort((a, b) -> std.Comparison.compare(b.bytes, a.bytes));
			for (row in phases)
				out.append('${percent(row.bytes, sampled)}  ${row.phase}\n');
		}
		return out.toString();
	}

	/** The site of a stack: its innermost frame of the program's own code, else its innermost frame. */
	static function siteOf(frames:Array<String>):String {
		for (frame in frames) {
			var name = Regex.compile("^(\\$[^:]*:)+").unwrap().replace(frame, "");
			if (!LIBRARY_PREFIXES.any(prefix -> name.startsWith(prefix))
				&& !name.contains("(<generated>"))
				return frame;
		}
		return frames.length > 0 ? frames[0] : "?";
	}

	/** The compiler phase of a stack, from its outermost frame inward; "other" outside the compiler's phases. */
	static function phaseOf(frames:Array<String>):String {
		var index = frames.length;
		while (index-- > 0)
			for (entry in COMPILER_PHASES)
				if (frames[index].contains(entry.frame))
					return entry.phase;
		return "other";
	}

	/** The phase a site's bytes come from most, as a column, in a compiler census. */
	static function phaseColumn(phases:Map<String, Float>, compiler:Bool):String {
		if (!compiler)
			return "";
		var best = "other", most = -1.0;
		for (phase => bytes in phases)
			if (bytes > most) {
				best = phase;
				most = bytes;
			}
		return best.padEnd(15, " ");
	}

	static function shortName(frame:String):String
		return Regex.compile("^compiler\\.").unwrap().replace(frame, "");

	static function percent(part:Float, whole:Float):String
		return fixed(100 * part / whole, 1).padStart(5, " ") + "%";

	static function mebibytes(bytes:Float):String
		return fixed(bytes / (1 << 20), 1).padStart(9, " ");

	/** `value` with `digits` decimals, rounded half away from zero. */
	static function fixed(value:Float, digits:Int):String {
		var scale = Math.pow(10, digits),
			scaled = Math.fround(Math.abs(value) * scale),
			whole = Math.ffloor(scaled / scale),
			fraction = '${(scaled - whole * scale).toInt()}';
		return (value < 0 && scaled > 0 ? "-" : "") + grouped(whole, "") + "." + fraction.padStart(digits, "0");
	}

	/** `value`, a whole number, with `separator` between each group of three digits. */
	static function grouped(value:Float, separator = ","):String {
		var groups = [], rest = Math.ffloor(Math.abs(value));
		while (rest >= 1000) {
			groups.unshift('${(rest % 1000).toInt()}'.padStart(3, "0"));
			rest = Math.ffloor(rest / 1000);
		}
		groups.unshift('${rest.toInt()}');
		return (value < 0 ? "-" : "") + groups.join(separator);
	}
}
