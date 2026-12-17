package compiler.ffi;

import compiler.core.InternalError;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiValidator;
import sys.io.File;

/**
 * `haxeon ffi check`: validates HXI interfaces and reports each function outside the direct-call rule
 * (`HxiValidator.directCallBreaches`). The rule is a report: the status is 0 whatever it finds.
 */
@:nullSafety(Strict)
class FfiCheckMain {
	static function main():Void
		Sys.exit(run(Sys.args()));

	public static function run(arguments:Array<String>):Int {
		var paths:Array<String> = [], profile = "portable-abi64";
		for (argument in arguments)
			if (StringTools.startsWith(argument, "--profile="))
				profile = argument.substring(10);
			else if (StringTools.startsWith(argument, "--"))
				throw new InternalError('Unknown FFI check option "$argument"');
			else
				paths.push(argument);
		if (paths.length == 0)
			throw new InternalError(cli.CliHelp.FFI_CHECK_USAGE);
		var models:Map<String, HxiInterface> = [], order:Array<HxiInterface> = [];
		for (path in paths) {
			var model = HxiParser.parse(path, File.getContent(path)).resolve(profile);
			if (models.exists(model.name))
				throw new InternalError('FFI interface "${model.name}" is given twice');
			models.set(model.name, model);
			order.push(model);
		}
		var breaches = 0, functions:Map<String, Bool> = [];
		for (model in order) {
			var dependencies:Array<HxiInterface> = [];
			for (name in model.dependencies) {
				var dependency = models.get(name);
				if (dependency == null)
					throw new InternalError('FFI interface "${model.name}" depends on "$name"; give its file too');
				dependencies.push(dependency);
			}
			HxiValidator.validateComposition(model, dependencies);
			var visible = [for (dependency in dependencies) for (declaration in dependency.declarations) declaration];
			for (breach in HxiValidator.directCallBreaches(model, visible)) {
				Sys.println('${breach.span.file.path}:${breach.span.file.lineAt(breach.span.start)}: ${breach.functionName} ${breach.reason}');
				functions.set(model.name + "." + breach.functionName, true);
				breaches++;
			}
		}
		var count = Lambda.count(functions);
		Sys.println('$count function${count == 1 ? "" : "s"} outside the direct-call rule ($breaches value${breaches == 1 ? "" : "s"})');
		return 0;
	}
}
