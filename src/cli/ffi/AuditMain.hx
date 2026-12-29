package cli.ffi;

import compiler.core.InternalError;
import compiler.ffi.clang.CDeclarationFilter;
import compiler.ffi.hxi.HxiAudit;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiValidator;
import haxe.Json;
import sys.FileSystem;
import sys.io.File;

/** Cross-target C ABI auditor: `haxeon ffi audit`. */
class AuditMain {
	static function main():Void
		Sys.exit(run(Sys.args()));

	public static function run(arguments:Array<String>):Int {
		var targets:Array<String> = [],
			includes:Array<String> = [],
			defines:Array<String> = [],
			paths:Array<String> = [],
			format = "text",
			profile:Null<String> = null,
			output:Null<String> = null,
			library:Null<String> = null,
			interfaceName:Null<String> = null,
			sourceLabel:Null<String> = null,
			inputsSha256:Null<String> = null,
			dependencies:Array<String> = [],
			excludedHeaders:Array<String> = [],
			excludedDeclarations:Array<String> = [],
			keptDeclarations:Array<String> = [],
			dependencyPaths:Array<String> = [];
		for (argument in arguments)
			if (StringTools.startsWith(argument, "--target="))
				targets.push(argument.removePrefix("--target="));
			else if (StringTools.startsWith(argument, "--include="))
				includes.push(argument.removePrefix("--include="));
			else if (StringTools.startsWith(argument, "--define="))
				defines.push(argument.removePrefix("--define="));
			else if (StringTools.startsWith(argument, "--format="))
				format = argument.removePrefix("--format=");
			else if (StringTools.startsWith(argument, "--profile="))
				profile = argument.removePrefix("--profile=");
			else if (StringTools.startsWith(argument, "--output="))
				output = argument.removePrefix("--output=");
			else if (StringTools.startsWith(argument, "--library="))
				library = argument.removePrefix("--library=");
			else if (StringTools.startsWith(argument, "--interface="))
				interfaceName = argument.removePrefix("--interface=");
			else if (StringTools.startsWith(argument, "--depends="))
				dependencies.push(argument.removePrefix("--depends="));
			else if (StringTools.startsWith(argument, "--dependency-hxi="))
				dependencyPaths.push(argument.removePrefix("--dependency-hxi="));
			else if (StringTools.startsWith(argument, "--source-label="))
				sourceLabel = argument.removePrefix("--source-label=");
			else if (StringTools.startsWith(argument, "--exclude-header="))
				excludedHeaders.push(argument.removePrefix("--exclude-header="));
			else if (StringTools.startsWith(argument, "--exclude-declaration="))
				excludedDeclarations.push(argument.removePrefix("--exclude-declaration="));
			else if (StringTools.startsWith(argument, "--keep-declaration="))
				keptDeclarations.push(argument.removePrefix("--keep-declaration="));
			else if (StringTools.startsWith(argument, "--inputs-sha256="))
				inputsSha256 = argument.removePrefix("--inputs-sha256=");
			else if (StringTools.startsWith(argument, "--"))
				throw new InternalError('Unknown FFI audit option "$argument"');
			else
				paths.push(argument);
		if (paths.length != 1 || targets.length < 2 || (format != "text" && format != "json"))
			throw new InternalError(cli.CliHelp.FFI_AUDIT_USAGE);
		if (inputsSha256 != null && inputsSha256.isEmpty())
			throw new InternalError('Option "--inputs-sha256=" requires a non-empty digest');
		var dependencyInterfaces:Array<HxiInterface> = [];
		// A portable dependency is checked on each profile the audit covers.
		var profiles = profile == null ? ["portable-abi64"] : profile == HxiInterface.PORTABLE ? [
			"portable-abi32",
			"portable-abi64"
		] : [profile];
		for (path in dependencyPaths) {
			var model = HxiParser.parse(path, File.getContent(path));
			for (each in profiles)
				HxiValidator.validateComposition(model.resolve(each),
					[for (dependency in dependencyInterfaces) dependency.resolve(each)]);
			dependencyInterfaces.push(model);
		}
		var dependencyDeclarations:Map<String, HxiDeclaration> = [];
		for (dependency in dependencyInterfaces)
			for (declaration in dependency.declarations)
				dependencyDeclarations.set(HxiAudit.declarationName(declaration), declaration);
		var filter = new CDeclarationFilter(excludedDeclarations, keptDeclarations, dependencyDeclarations);
		var report = HxiAudit.audit(paths[0], targets, includes, profile, library, interfaceName, dependencies,
			excludedHeaders, dependencyInterfaces, defines, filter);
		if (format == "json")
			Sys.println(Json.stringify(report, null, "  "));
		else {
			Sys.println('${report.identical ? "PASS" : "FAIL"}: ${report.header} across ${report.targets.join(", ")}');
			for (issue in report.issues)
				Sys.println('  ${issue.target} [${issue.kind}]: ${issue.message}');
		}
		if (!report.identical)
			return 1;
		if (output != null) {
			var temporary = output + ".tmp." + Std.int(Sys.time() * 1000000);
			File.saveContent(temporary,
				HxiAudit.canonical(paths[0], targets[0], includes, library, interfaceName, sourceLabel, excludedHeaders,
				dependencies, profile == null ? "portable-abi64" : profile, defines, inputsSha256, filter));
			FileSystem.rename(temporary, output);
			Sys.println('wrote canonical ABI -> $output');
		}
		return 0;
	}
}
