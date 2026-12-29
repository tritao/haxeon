package cli.diagnostics;

import compiler.core.Paths;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlModuleReader;
import compiler.backend.hl.HlModuleReader.HlModule;
import compiler.backend.hl.HlModuleReader.HlModuleFunction;
import compiler.backend.hl.HlOpcodeSchema;
import compiler.backend.hl.HlStaticLink;
import compiler.backend.hl.HlWriter;
import compiler.core.UsageError;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon hl-stat MODULE [--ops [N]] [--top N] [--dump NAME [--index I]] [--around OPCODE] [--sections] [--link OUT]`: what a
 * HashLink module is made of, read with HlModuleReader. It answers "why is this module big or slow to load" for anyone
 * shipping a HashLink program: HashLink compiles every instruction when it loads a module, so instruction counts are
 * start-up time. Two modules side by side (say one stock Haxe wrote and one this compiler wrote) answer most "why is this one
 * bigger" questions. A module of sections (HLB 9) reads as the loader links it.
 *
 *   (no option)          the bytes of each part of the module, and its function, instruction and register counts
 *   --ops [N]            the N most frequent opcodes (30)
 *   --top N              the N largest functions, with instruction and register counts
 *   --dump NAME          one function's instructions, NAME as --top prints it; --index I picks one of several
 *   --around OPCODE      the opcodes before and after OPCODE (OSwitch or Switch), by count
 *   --sections           the debug sections and their sizes
 *   --link OUT           write the HLB 11 module the loader links a module of sections (HLB 9) into (HlStaticLink), which
 *                        `code_link --compare` checks against the VM's own link
 */
class ModuleStatCommand {
	/** The usage line, shared with `haxeon help hl-stat` (CliHelp). */
	public static final USAGE =
		"Usage: haxeon hl-stat MODULE [--ops [N]] [--top N] [--dump NAME [--index I]] [--around OPCODE] [--sections] [--link OUT]";

	/** The entry `haxeon hl-stat` builds in a checkout whose compiler's program is not current (`Cli.runCompilerRole`). */
	static function main():Void
		Sys.exit(run(Sys.args()));

	/** Prints what `arguments` ask for about one module; a usage error for an unknown option or a missing value. */
	public static function run(arguments:Array<String>):Int {
		var path:Null<String> = null,
			ops:Null<Int> = null,
			top:Null<Int> = null,
			dump:Null<String> = null,
			index:Null<Int> = null,
			around:Null<String> = null,
			sections = false,
			link:Null<String> = null;
		function value(option:String):String {
			if (arguments.length == 0 || StringTools.startsWith(arguments[0], "-"))
				throw new UsageError('$option requires a value');
			var next = arguments.shift();
			if (next == null)
				throw new UsageError('$option requires a value');
			return next;
		}
		function count(option:String):Int {
			var text = value(option), parsed = Std.parseInt(text);
			if (parsed == null || parsed <= 0 || Std.string(parsed) != text)
				throw new UsageError('$option requires a positive count, not "$text"');
			return parsed;
		}
		while (arguments.length > 0) {
			var argument = arguments.shift();
			if (argument == null)
				break;
			switch argument {
				case "--ops":
					var parsed = arguments.length == 0 ? null : Std.parseInt(arguments[0]);
					ops = 30;
					if (parsed != null && Std.string(parsed) == arguments[0])
						ops = count(argument);
				case "--top": top = count(argument);
				case "--dump": dump = value(argument);
				case "--index":
					var text = value(argument);
					index = Std.parseInt(text);
					if (index == null || index < 0 || Std.string(index) != text)
						throw new UsageError('--index requires a function index, not "$text"');
				case "--around": around = value(argument);
				case "--sections": sections = true;
				case "--link": link = value(argument);
				case _ if (StringTools.startsWith(argument, "-")):
					throw new UsageError('Unknown hl-stat option "$argument"\n$USAGE');
				case _ if (path == null): path = argument;
				case _: throw new UsageError('hl-stat reads one module; "$argument" is a second\n$USAGE');
			}
		}
		if (path == null)
			throw new UsageError(USAGE);
		if (index != null && dump == null)
			throw new UsageError("--index picks one of the functions --dump names; give --dump NAME");
		if (!FileSystem.exists(path) || FileSystem.isDirectory(path))
			throw new UsageError('Module not found: $path');
		var bytes = File.getBytes(path);
		if (link != null) {
			if (!HlStaticLink.isSectioned(bytes)) {
				Sys.stderr().writeString('haxeon hl-stat: $path is not a module of sections (HLB 9)\n');
				return 1;
			}
			File.saveBytes(link, HlStaticLink.link(bytes));
			return 0;
		}
		var module = HlModuleReader.read(bytes), names = functionNames(module);
		var instructions = 0, registers = 0;
		for (fn in module.functions) {
			instructions += fn.instructions.length;
			registers += fn.registers.length;
		}
		var size = 0;
		for (part in module.sizes)
			size += part.bytes;
		Sys.println('${Paths.withoutDirectory(path)}: HLB ${module.version}, ${size + 4} bytes, '
			+ '${module.functions.length} functions, $instructions instructions, $registers registers');
		for (part in module.sizes)
			Sys.println('  ${pad(part.name, 40)} ${leftPad(part.bytes, 10)}');
		if (ops != null) {
			var counts:Map<Int, Int> = [];
			for (fn in module.functions)
				for (instruction in fn.instructions)
					counts.set(instruction.opcode, (counts.get(instruction.opcode) ?? 0) + 1);
			var ranked = [for (opcode => n in counts) {
				opcode: opcode, n: n
			}];
			ranked.sort((a, b) -> b.n - a.n);
			for (entry in ranked.slice(0, ops))
				Sys.println('  ${pad(opcodeName(entry.opcode), 18)} ${leftPad(entry.n, 9)}');
		}
		if (top != null) {
			var sorted = module.functions.copy();
			sorted.sort((a, b) -> b.bytes - a.bytes);
			for (fn in sorted.slice(0, top))
				Sys.println('  ${leftPad(fn.bytes, 8)} bytes ${leftPad(fn.instructions.length, 6)} instructions '
					+ '${leftPad(fn.registers.length, 5)} registers  ${name(names, fn)}');
		}
		if (dump != null) {
			var found = false;
			for (fn in module.functions)
				if (name(names, fn) == dump && (index == null || fn.functionIndex == index)) {
					found = true;
					Sys.println('function $dump (index ${fn.functionIndex}): ${fn.registers.length} registers, '
						+ '${fn.instructions.length} instructions');
					for (at in 0...fn.instructions.length) {
						var instruction = fn.instructions[at];
						Sys.println('  ${leftPad(at, 5)} ${pad(opcodeName(instruction.opcode).removePrefix("O"), 14)} ${instruction.operands}');
					}
				}
			if (!found) {
				Sys.stderr().writeString('haxeon hl-stat: no function named $dump'
					+ (index == null ? '' : ' with index $index') + ' (--top lists names)\n');
				return 1;
			}
		}
		if (around != null) {
			var wanted = StringTools.startsWith(around, "O") ? around : "O" + around,
				before:Map<Int, Int> = [],
				after:Map<Int, Int> = [];
			for (fn in module.functions)
				for (at in 0...fn.instructions.length)
					if (opcodeName(fn.instructions[at].opcode) == wanted) {
						if (at > 0)
							before.set(fn.instructions[at - 1].opcode,
								(before.get(fn.instructions[at - 1].opcode) ?? 0) + 1);
						if (at + 1 < fn.instructions.length)
							after.set(fn.instructions[at + 1].opcode,
								(after.get(fn.instructions[at + 1].opcode) ?? 0) + 1);
					}
			Sys.println('  before $wanted: ${ranking(before)}');
			Sys.println('  after  $wanted: ${ranking(after)}');
		}
		if (sections)
			for (section in module.sections)
				Sys.println('  ${pad(sectionName(section.kind), 22)} version ${section.version}, flags ${section.flags}: '
					+ '${section.payload.length} bytes'
					+ (section.stored != section.payload.length ? ', ${section.stored} stored' : ''));
		return 0;
	}

	/**
	 * Each function's name: from the function identity section where the module has one (the names the VM's traces use),
	 * else `Owner.member` from class prototypes and from bindings (static methods), whose field index counts the fields of
	 * every base class first.
	 */
	static function functionNames(module:HlModule):Map<Int, String> {
		var names:Map<Int, String> = [];
		for (section in module.sections)
			if (section.kind == HlWriter.FUNCTION_IDENTITIES)
				for (identity in HlModuleReader.functionIdentities(section.payload))
					names.set(identity.functionIndex, identity.qualifiedName);
		function allFields(type:Int):Array<String>
			return switch module.types[type] {
				case Object(_, base, _, fields, _, _, _, _): (base >= 0 ? allFields(base) : []).concat([
					for (field in fields) module.strings[field.name]
				]);
				case Structure(_, _, fields, _, _, _): [for (field in fields) module.strings[field.name]];
				default: [];
			};
		for (type in 0...module.types.length)
			switch module.types[type] {
				case Object(name, _, _, _, methods, bindings, _, _), Structure(name, _, _, methods, bindings, _):
					var owner = StringTools.replace(module.strings[name], "$", ""), fields = allFields(type);
					for (method in methods)
						if (!names.exists(method.functionIndex))
							names.set(method.functionIndex, owner + "." + module.strings[method.name]);
					var at = 0;
					while (at + 1 < bindings.length) {
						if (!names.exists(bindings[at + 1]))
							names.set(bindings[at + 1],
								owner + "." + (bindings[at] < fields.length ? fields[bindings[at]] : "<binding>"));
						at += 2;
					}
				default:
			}
		return names;
	}

	static function name(names:Map<Int, String>, fn:HlModuleFunction):String
		return names.get(fn.functionIndex) ?? '<function ${fn.functionIndex}>';

	static function opcodeName(opcode:Int):String
		return HlOpcodeSchema.name(opcode) ?? 'O#$opcode';

	static function sectionName(kind:Int):String
		return switch kind {
			case HlWriter.FUNCTION_IDENTITIES: "function identities";
			case HlWriter.OPCODE_SOURCE_SPANS: "opcode source spans";
			case HlWriter.SOURCE_SNAPSHOTS: "source snapshots";
			default: 'kind $kind';
		};

	static function ranking(counts:Map<Int, Int>):String {
		var ranked = [for (opcode => n in counts) {
			opcode: opcode, n: n
		}];
		ranked.sort((a, b) -> b.n - a.n);
		return [for (entry in ranked.slice(0, 12)) opcodeName(entry.opcode).removePrefix("O") + " " + entry.n]
			.join(", ");
	}

	static function pad(text:String, width:Int):String
		return StringTools.rpad(text, " ", width);

	static function leftPad(value:Int, width:Int):String
		return StringTools.lpad(Std.string(value), " ", width);
}
