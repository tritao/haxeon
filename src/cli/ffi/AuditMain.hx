package cli.ffi;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.ResponseFile;
import compiler.ffi.clang.CDeclarationFilter;
import compiler.ffi.hxi.HxiAudit;
import compiler.ffi.hxi.HxiAudit.HxiAuditReport;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiValidator;
import platform.HostFiles;
import std.process.Environment;
import std.time.Clock;

/** Cross-target C ABI auditor: `haxeon ffi audit`. */
class AuditMain {
	static function main():Void
		Environment.exit(run(Environment.arguments()));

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
		for (argument in ResponseFile.expand(arguments))
			if (argument.startsWith("--target="))
				targets.push(argument.removePrefix("--target="));
			else if (argument.startsWith("--include="))
				includes.push(argument.removePrefix("--include="));
			else if (argument.startsWith("--define="))
				defines.push(argument.removePrefix("--define="));
			else if (argument.startsWith("--format="))
				format = argument.removePrefix("--format=");
			else if (argument.startsWith("--profile="))
				profile = argument.removePrefix("--profile=");
			else if (argument.startsWith("--output="))
				output = argument.removePrefix("--output=");
			else if (argument.startsWith("--library="))
				library = argument.removePrefix("--library=");
			else if (argument.startsWith("--interface="))
				interfaceName = argument.removePrefix("--interface=");
			else if (argument.startsWith("--depends="))
				dependencies.push(argument.removePrefix("--depends="));
			else if (argument.startsWith("--dependency-hxi="))
				dependencyPaths.push(argument.removePrefix("--dependency-hxi="));
			else if (argument.startsWith("--source-label="))
				sourceLabel = argument.removePrefix("--source-label=");
			else if (argument.startsWith("--exclude-header="))
				excludedHeaders.push(argument.removePrefix("--exclude-header="));
			else if (argument.startsWith("--exclude-declaration="))
				excludedDeclarations.push(argument.removePrefix("--exclude-declaration="));
			else if (argument.startsWith("--keep-declaration="))
				keptDeclarations.push(argument.removePrefix("--keep-declaration="));
			else if (argument.startsWith("--inputs-sha256="))
				inputsSha256 = argument.removePrefix("--inputs-sha256=");
			else if (argument.startsWith("--"))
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
			var model = HxiParser.parse(path, HostFiles.readText(path));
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
			println(reportJson(report));
		else {
			println('${report.identical ? "PASS" : "FAIL"}: ${report.header} across ${report.targets.join(", ")}');
			for (issue in report.issues)
				println('  ${issue.target} [${issue.kind}]: ${issue.message}');
		}
		if (!report.identical)
			return 1;
		if (output != null) {
			var temporary = output + ".tmp." + (Clock.unixTime() * 1000000).toInt();
			HostFiles.writeText(temporary,
				HxiAudit.canonical(paths[0], targets[0], includes, library, interfaceName, sourceLabel, excludedHeaders,
				dependencies, profile == null ? "portable-abi64" : profile, defines, inputsSha256, filter));
			HostFiles.rename(temporary, output);
			println('wrote canonical ABI -> $output');
		}
		return 0;
	}

	/** `report` as indented JSON, its fields in name order. */
	static function reportJson(report:HxiAuditReport):String {
		var out = JsonText.writer("  ").beginObject();
		out.name("header").string(report.header);
		out.name("identical").bool(report.identical);
		out.name("issues").beginArray();
		for (issue in report.issues) {
			out.beginObject();
			out.name("kind").string(issue.kind);
			out.name("message").string(issue.message);
			out.name("target").string(issue.target);
			out.endObject();
		}
		out.endArray();
		out.name("targets").strings(report.targets);
		return out.endObject().toString();
	}
}
